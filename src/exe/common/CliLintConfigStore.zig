const CliLintConfigStore = @This();

pub const LintConfigId = u32;

/// General-purpose allocator backing `configs_arena` and the backing storage for
/// `configs` and `config_by_dir_abs_path`. Parsed config contents and map keys
/// live in `configs_arena`.
gpa: std.mem.Allocator,

/// Single arena owning all indexed `zlinter.zon` configs and their directory path keys.
/// Resetting this arena reclaims indexed config memory while keeping `base_rule_configs` intact.
configs_arena: std.heap.ArenaAllocator,

/// Borrowed/externally owned base rule configs (must outlive the store), used as
/// fallback when no directory `zlinter.zon` overrides a rule.
base_rule_configs: []const *anyopaque,

/// Indexed by `LintConfigId`, contents allocated from `configs_arena`.
configs: std.ArrayList(LintConfig),

/// Index of dir absolute path (allocated from `configs_arena`) to resolved config id (if any).
config_by_dir_abs_path: std.StringHashMapUnmanaged(?LintConfigId),
rules: []const LintRule,

const vtable: zlinter.session.LintConfigStore.VTable = .{
    .index = index,
    .lookup = lookup,
    .reset = reset,
};

pub fn store(self: *CliLintConfigStore) zlinter.session.LintConfigStore {
    return .{
        .ptr = self,
        .vtable = &vtable,
    };
}

pub fn init(
    gpa: std.mem.Allocator,
    base_rule_configs: []const *anyopaque,
    rules: []const LintRule,
) CliLintConfigStore {
    return .{
        .gpa = gpa,
        .configs_arena = .init(gpa),
        .base_rule_configs = base_rule_configs,
        .configs = .empty,
        .config_by_dir_abs_path = .empty,
        .rules = rules,
    };
}

pub fn deinit(self: *CliLintConfigStore) void {
    self.configs_arena.deinit();
    self.configs.deinit(self.gpa);
    self.config_by_dir_abs_path.deinit(self.gpa);
    self.* = undefined;
}

pub fn index(
    ptr: *anyopaque,
    io: std.Io,
    dir_abs_path: []const u8,
    cwd: std.Io.Dir,
) error{InvalidLintConfig}!void {
    const self: *CliLintConfigStore = @ptrCast(@alignCast(ptr));

    std.debug.assert(std.Io.Dir.path.isAbsolute(dir_abs_path));

    const normalized_slice = std.mem.trimEnd(
        u8,
        dir_abs_path,
        std.Io.Dir.path.sep_str,
    );
    if (normalized_slice.len == 0) return;

    const configs_arena = self.configs_arena.allocator();

    // We only make a copy for key indexing if we need to index part of the
    // path, in which case we make a copy of it and base all slice keys
    // off it in memory stored in `configs_arena`.
    var maybe_normalized_copy: ?[]const u8 = null;

    for (normalized_slice, 0..) |c, i| {
        if (!std.Io.Dir.path.isSep(c)) continue;

        if (self.needsIndexing(normalized_slice[0..i])) {
            if (maybe_normalized_copy == null)
                maybe_normalized_copy = configs_arena.dupe(u8, normalized_slice) catch @panic("OOM");
            try self.insertIntoIndex(
                io,
                maybe_normalized_copy.?[0..i],
                cwd,
            );
        }
    }
    if (self.needsIndexing(normalized_slice[0..])) {
        if (maybe_normalized_copy == null)
            maybe_normalized_copy = configs_arena.dupe(u8, normalized_slice) catch @panic("OOM");
        try self.insertIntoIndex(
            io,
            maybe_normalized_copy.?[0..],
            cwd,
        );
    }
}

/// Returns true if `insertIntoIndex` needs to be called for a path.
fn needsIndexing(
    self: *const CliLintConfigStore,
    dir_abs_sub_path: []const u8,
) bool {
    return dir_abs_sub_path.len > 0 and
        !self.config_by_dir_abs_path.contains(dir_abs_sub_path);
}

/// Inserts a path into the index, should check `needsIndexing` before
/// calling this.
fn insertIntoIndex(
    self: *CliLintConfigStore,
    io: std.Io,
    dir_abs_sub_path: []const u8,
    cwd: std.Io.Dir,
) error{InvalidLintConfig}!void {
    std.debug.assert(self.needsIndexing(dir_abs_sub_path));

    std.log.info("Index zlinter config: '{s}'", .{dir_abs_sub_path});
    if (try LintConfig.tryLoad(
        io,
        self.configs_arena.allocator(),
        cwd,
        dir_abs_sub_path,
        self.rules,
    )) |config| {
        const config_id: LintConfigId = @intCast(self.configs.items.len);
        self.configs.append(self.gpa, config) catch @panic("OOM");
        self
            .config_by_dir_abs_path
            .putNoClobber(
            self.gpa,
            dir_abs_sub_path,
            config_id,
        ) catch @panic("OOM");
    } else {
        self
            .config_by_dir_abs_path
            .putNoClobber(
            self.gpa,
            dir_abs_sub_path,
            null,
        ) catch @panic("OOM");
    }
}

pub fn lookup(
    ptr: *const anyopaque,
    dir_abs_path: []const u8,
    rule_idx: RuleIndex,
) *anyopaque {
    const self: *const CliLintConfigStore = @ptrCast(@alignCast(ptr));

    std.debug.assert(std.Io.Dir.path.isAbsolute(dir_abs_path));
    std.debug.assert(dir_abs_path.len > 0);

    const normalized = std.mem.trimEnd(
        u8,
        dir_abs_path,
        std.Io.Dir.path.sep_str,
    );
    std.debug.assert(normalized.len > 0);

    if (self.configByDir(normalized)) |config| {
        const lint_config = self.configs.items[config];
        if (lint_config.rule_configs_on.isSet(@backingInt(rule_idx)))
            return lint_config.rule_configs[@backingInt(rule_idx)];
    }

    var rhs = normalized.len;
    while (rhs > 0) : (rhs -= 1)
        if (std.Io.Dir.path.isSep(normalized[rhs - 1])) {
            const parent_dir = normalized[0 .. rhs - 1];
            if (self.configByDir(parent_dir)) |config| {
                const lint_config = self.configs.items[config];
                if (lint_config.rule_configs_on.isSet(@backingInt(rule_idx)))
                    return lint_config.rule_configs[@backingInt(rule_idx)];
            }
        };
    std.log.info("No zlinter.zon for {s}", .{dir_abs_path});
    return self.base_rule_configs[@backingInt(rule_idx)];
}

pub fn reset(ptr: *anyopaque) void {
    const self: *CliLintConfigStore = @ptrCast(@alignCast(ptr));

    self.configs.clearRetainingCapacity();
    self.config_by_dir_abs_path.clearRetainingCapacity();
    _ = self.configs_arena.reset(.retain_capacity);
}

fn configByDir(self: *const CliLintConfigStore, dir_abs_path: []const u8) ?LintConfigId {
    return self.config_by_dir_abs_path.get(dir_abs_path) orelse null;
}

const LintConfig = struct {
    const max_config_size_bytes = 10 * 1024;

    rule_configs: []const *anyopaque,
    rule_configs_on: std.bit_set.Dynamic,

    /// What users write in nested directories to overwrite specific rule configs.
    const Zon = struct {
        rules: RulesConfig,
    };

    pub fn tryLoad(
        io: std.Io,
        arena: std.mem.Allocator,
        cwd: std.Io.Dir,
        dir_abs_path: []const u8,
        rules: []const LintRule,
    ) error{InvalidLintConfig}!?LintConfig {
        var fba_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var fba_path: std.heap.FixedBufferAllocator = .init(&fba_path_buffer);

        const lint_config_abs_path = std.Io.Dir.path.resolve(
            fba_path.allocator(),
            &.{ dir_abs_path, "zlinter.zon" },
        ) catch unreachable;

        std.log.info("Looking for: '{s}'", .{lint_config_abs_path});

        var fba_config_buffer: [max_config_size_bytes]u8 = undefined;
        var fba_config: std.heap.FixedBufferAllocator = .init(&fba_config_buffer);

        const source = cwd.readFileAllocOptions(
            io,
            lint_config_abs_path,
            fba_config.allocator(),
            .limited(max_config_size_bytes),
            .of(u8),
            0,
        ) catch |e| switch (e) {
            error.FileNotFound => {
                return null;
            },
            else => {
                // TODO: There must be a better way of expecting stderr in tests
                if (!builtin.is_test)
                    std.log.err(
                        "Could not read lint config '{s}' due to: {t}",
                        .{ lint_config_abs_path, e },
                    );
                return error.InvalidLintConfig;
            },
        };

        @setEvalBranchQuota(5000);
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const zon = arena.create(Zon) catch @panic("OOM");
        zon.* = std.zon.parse.fromSlice(
            Zon,
            .{
                .gpa = arena,
                .arena = arena,
                .source = source,
                .diagnostics = &diagnostics,
            },
        ) catch |e| {
            if (e == error.OutOfMemory) @panic("OOM");
            // TODO: There must be a better way of expecting stderr in tests
            if (!builtin.is_test) {
                std.log.err(
                    "Failed to parse lint config: '{s}' due to {t}",
                    .{ lint_config_abs_path, e },
                );
                diagnostics.log(lint_config_abs_path);
            }
            return error.InvalidLintConfig;
        };

        var rule_configs = arena.alloc(
            *anyopaque,
            rules.len,
        ) catch @panic("OOM");

        var self: LintConfig = .{
            .rule_configs = undefined,
            .rule_configs_on = std.bit_set.Dynamic.initEmpty(
                arena,
                rules.len,
            ) catch @panic("OOM"),
        };

        const field_names = comptime std.meta.fieldNames(RulesConfig);
        inline for (field_names) |name|
            if (@field(zon.rules, name)) |*v| {
                const i = std.meta.fieldIndex(RulesConfig, name).?;
                rule_configs[i] = @ptrCast(@alignCast(v));
                self.rule_configs_on.set(i);
            };

        self.rule_configs = rule_configs;
        return self;
    }
};

test "CliLintConfigStore.index errors on malformed zlinter.zon" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(std.testing.io, "nested");
    try zlinter.testing.writeFile(
        tmp_dir.dir,
        "nested/zlinter.zon",
        ".{ .rules = .{ .no_unused = ",
    );

    var dir_abs_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_abs_path = dir_abs_path_buffer[0..try tmp_dir.dir.realPathFile(
        std.testing.io,
        "nested",
        &dir_abs_path_buffer,
    )];

    var cli_store = CliLintConfigStore.init(
        std.testing.allocator,
        lint_builtin.rule_configs[0..],
        lint_builtin.rules[0..],
    );
    defer cli_store.deinit();
    var config_store = cli_store.store();
    try std.testing.expectError(
        error.InvalidLintConfig,
        config_store.index(
            std.testing.io,
            dir_abs_path,
            std.Io.Dir.cwd(),
        ),
    );
}

test "CliLintConfigStore.index errors when zlinter.zon is not readable as a file" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(
        std.testing.io,
        "nested/zlinter.zon",
    );

    var dir_abs_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_abs_path = dir_abs_path_buffer[0..try tmp_dir.dir.realPathFile(
        std.testing.io,
        "nested",
        &dir_abs_path_buffer,
    )];

    var cli_store = CliLintConfigStore.init(
        std.testing.allocator,
        lint_builtin.rule_configs[0..],
        lint_builtin.rules[0..],
    );
    defer cli_store.deinit();
    var config_store = cli_store.store();

    try std.testing.expectError(
        error.InvalidLintConfig,
        config_store.index(
            std.testing.io,
            dir_abs_path,
            std.Io.Dir.cwd(),
        ),
    );
}

test "CliLintConfigStore.reset clears indexed configs and restores base fallback" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.createDirPath(std.testing.io, "nested");
    try zlinter.testing.writeFile(
        tmp_dir.dir,
        "nested/zlinter.zon",
        \\.{
        \\    .rules = .{
        \\        .no_inferred_error_unions = .{
        \\            .severity = .warning,
        \\            .allow_private = false,
        \\            .allow_anyerror = false,
        \\        },
        \\    },
        \\}
        ,
    );

    var dir_abs_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_abs_path = dir_abs_path_buffer[0..try tmp_dir.dir.realPathFile(
        std.testing.io,
        "nested",
        &dir_abs_path_buffer,
    )];

    var cli_store = CliLintConfigStore.init(
        std.testing.allocator,
        lint_builtin.rule_configs[0..],
        lint_builtin.rules[0..],
    );
    defer cli_store.deinit();
    var config_store = cli_store.store();

    const rule_idx: RuleIndex = @fromBackingInt(@intCast(std.meta.fieldIndex(RulesConfig, "no_inferred_error_unions").?));
    const base_rule_config = lint_builtin.rule_configs[@backingInt(rule_idx)];
    try std.testing.expectEqual(base_rule_config, config_store.lookup(dir_abs_path, rule_idx));

    // First index + reset cycle
    try config_store.index(
        std.testing.io,
        dir_abs_path,
        std.Io.Dir.cwd(),
    );
    // `tmpDir` lives under `.zig-cache`, so the repo's own `zlinter.zon` may also
    // be indexed as an ancestor alongside `nested/zlinter.zon`.
    const loaded_config_count = cli_store.configs.items.len;
    try std.testing.expect(loaded_config_count >= 1);
    try std.testing.expect((cli_store.config_by_dir_abs_path.get(dir_abs_path) orelse null) != null);
    try std.testing.expect(config_store.lookup(dir_abs_path, rule_idx) != base_rule_config);

    config_store.reset();
    try std.testing.expectEqual(@as(usize, 0), cli_store.configs.items.len);
    try std.testing.expectEqual(@as(usize, 0), cli_store.config_by_dir_abs_path.count());
    try std.testing.expectEqual(base_rule_config, config_store.lookup(dir_abs_path, rule_idx));

    // Repeated reset with no new configs loaded should be a safe no-op
    config_store.reset();
    try std.testing.expectEqual(@as(usize, 0), cli_store.configs.items.len);
    try std.testing.expectEqual(@as(usize, 0), cli_store.config_by_dir_abs_path.count());

    // Second index + reset cycle
    try config_store.index(
        std.testing.io,
        dir_abs_path,
        std.Io.Dir.cwd(),
    );
    try std.testing.expectEqual(loaded_config_count, cli_store.configs.items.len);
    try std.testing.expect((cli_store.config_by_dir_abs_path.get(dir_abs_path) orelse null) != null);
    try std.testing.expect(config_store.lookup(dir_abs_path, rule_idx) != base_rule_config);

    config_store.reset();
    try std.testing.expectEqual(@as(usize, 0), cli_store.configs.items.len);
    try std.testing.expectEqual(@as(usize, 0), cli_store.config_by_dir_abs_path.count());
    try std.testing.expectEqual(base_rule_config, config_store.lookup(dir_abs_path, rule_idx));
}

test {
    std.testing.refAllDecls(@This());
}

const builtin = @import("builtin");
const lint_builtin = @import("lint_builtin");
const std = @import("std");
const zlinter = @import("zlinter");
const LintRule = zlinter.rules.LintRule;

const RulesConfig = lint_builtin.RulesConfig;
const RuleIndex = zlinter.rules.RuleIndex;

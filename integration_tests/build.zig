const input_zig_suffix = ".input.zig";
const input_zon_suffix = ".zon";
const config_zon_name = "zlinter.zon";

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io = b.graph.io;

    const test_focus_on_rule = b.option([]const u8, "test_focus_on_rule", "Only run tests for this rule");
    const test_step = b.step("test", "Run integration tests");
    const cli_test_step = b.step("cli-test", "Run CLI integration tests");
    test_step.dependOn(cli_test_step);

    const test_cases_path = "cli/test_cases";
    b.dependOnDirectoryContents(b.path(test_cases_path));
    var test_cases_dir = try std.Io.Dir.cwd().openDir(
        io,
        test_cases_path,
        .{ .iterate = true },
    );
    defer test_cases_dir.close(io);

    var walker = try test_cases_dir.walk(b.allocator);
    defer walker.deinit(io);

    createCompiledUnits(b, target, optimize);

    const test_runner_module = b.createModule(.{
        .root_source_file = b.path("cli/src/test_runner.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_runner_exe = b.addExecutable(.{
        .name = "cli_integration_tests",
        .root_module = test_runner_module,
    });

    const common_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("cli/src/common.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cli_test_step.dependOn(&b.addRunArtifact(common_tests).step);

    var run_integration_test_steps: std.ArrayList(*std.Build.Step) = .empty;
    defer run_integration_test_steps.deinit(b.allocator);

    files: while (try walker.next(io)) |item| {
        if (item.kind == .directory) {
            b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ test_cases_path, item.path })));
            continue :files;
        }
        if (item.kind != .file) continue :files;

        const is_zon_input = std.mem.endsWith(
            u8,
            item.path,
            input_zon_suffix,
        ) and !std.mem.eql(u8, item.basename, config_zon_name) and
            !std.mem.endsWith(u8, item.path, ".lint_expected.stdout.zon");

        const input_suffix = if (is_zon_input)
            input_zon_suffix
        else if (std.mem.endsWith(
            u8,
            item.path,
            input_zig_suffix,
        ))
            input_zig_suffix
        else
            continue :files;

        const parent_dir = std.Io.Dir.path.dirname(item.path).?;

        // Format: <rule_name>/<test_name>/<test_name>.input.zig
        //     or: <rule_name>/<test_name>/<file>.zon
        const rule_name = item.path[0 .. std.mem.findScalar(u8, item.path, std.Io.Dir.path.sep) orelse {
            std.log.err("Test case file skipped as its invalid: {s}", .{item.path});
            continue :files;
        }];
        if (test_focus_on_rule) |r|
            if (!std.mem.eql(u8, rule_name, r)) {
                std.log.warn("Skipping {s}", .{rule_name});
                continue :files;
            };

        const test_name = if (is_zon_input)
            std.Io.Dir.path.basename(parent_dir)
        else
            item.basename[0..(item.basename.len - input_suffix.len)];

        const run_integration_test = b.addRunArtifact(test_runner_exe);
        run_integration_test.addArg(b.graph.zig_exe);
        run_integration_test.addArg(rule_name);
        run_integration_test.addArg(test_name);
        run_integration_test.addFileArg(b.path(
            std.Io.Dir.path.resolve(
                b.allocator,
                &.{ test_cases_path, item.path },
            ) catch unreachable,
        ));

        var filename_buffer: [std.Io.Dir.max_name_bytes]u8 = undefined;
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var path_fba: std.heap.FixedBufferAllocator = .init(&path_buffer);
        inline for (&.{
            ".lint_expected.stdout",
            ".fix_expected.stdout",
            ".fix_expected.zig",
            ".lint_expected.stdout.json",
            ".lint_expected.stdout.zon",
        }) |suffix| {
            const filename = std.mem.print(
                &filename_buffer,
                "{s}{s}",
                .{ test_name, suffix },
            ) catch unreachable;

            const input_path = std.Io.Dir.path.resolve(
                path_fba.allocator(),
                &.{ test_cases_path, parent_dir, filename },
            ) catch unreachable;

            addFileArgIfExists(
                b,
                run_integration_test,
                input_path,
            );
        }
        try run_integration_test_steps.append(b.allocator, &run_integration_test.step);
    }

    for (run_integration_test_steps.items) |run_integration_test_step|
        cli_test_step.dependOn(run_integration_test_step);

    // zig build lint -
    const lint_cmd = b.step("lint", "Lint source code.");
    lint_cmd.dependOn(step: {
        const zlinter_dependency = b.dependency("zlinter", .{ .optimize = .safe });
        var builder = zlinter.builder(b, zlinter_dependency);
        const no_dogs_custom_rule = b.dependency("no_dogs_custom_rule", .{});
        inline for (@typeInfo(zlinter.BuiltinLintRule).@"enum".field_values) |field_value|
            builder.addRule(.{ .builtin = @fromBackingInt(@intCast(field_value)) }, .{});
        builder.setCompileUnits(&.{.all});
        builder.addCustomRule("no_cats", b.path("cli/src/no_cats.zig"), .{});
        builder.addCustomRule("no_dogs", no_dogs_custom_rule.path("rules/no_dogs.zig"), .{});
        break :step builder.build();
    });
}

fn addFileArgIfExists(b: *std.Build, step: *std.Build.Step.Run, raw_path: []const u8) void {
    const path = b.path(raw_path);
    const exists = if (std.Io.Dir.cwd().access(b.graph.io, raw_path, .{})) true else |e| e != error.FileNotFound;
    if (exists)
        step.addFileArg(path);
}

/// Creates compiled units that the linter should be capable of discovering
/// and walking for tests that care about the cross module coverage.
fn createCompiledUnits(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    const sub_module_a = b.createModule(.{
        .root_source_file = b.path("cli/sub_module_a_src/root.zig"),
    });

    const sub_module_b = b.createModule(.{
        .root_source_file = b.path("cli/sub_module_b_src/root.zig"),
    });

    const fake_install_cmd = b.step(
        "install-tests-with-sub-modules",
        "Fake step to install tests that depend on fake modules.",
    );

    // Any test that wants to import "sub_module" should add itself here. It'll
    // create two compiled units that use sub module a and sub module b as imports
    // for "sub_module", allowing tests to cover multiple implementations and
    // dependency graphs of compiled units.
    for ([_][]const u8{
        "cli/test_cases/declaration_naming/sub_module_resolution/sub_module_resolution.input.zig",
        "cli/test_cases/field_naming/sub_module_resolution/sub_module_resolution.input.zig",
        "cli/test_cases/function_naming/sub_module_resolution/sub_module_resolution.input.zig",
        "cli/test_cases/no_deprecated/sub_module_resolution/sub_module_resolution.input.zig",
        "cli/test_cases/require_exhaustive_enum_switch/ambiguous_enum_candidates/ambiguous_enum_candidates.input.zig",
    }) |rel_path| {
        const path = b.path(rel_path);

        const name: []u8 = b.allocator.dupe(u8, rel_path) catch unreachable;
        std.mem.replaceScalar(u8, name, '/', '-');

        const step_a =
            b.addInstallArtifact(
                b.addLibrary(.{
                    .name = name,
                    .root_module = b.createModule(.{
                        .root_source_file = path,
                        .target = target,
                        .optimize = optimize,
                        .imports = &.{
                            .{
                                .name = "sub_module",
                                .module = sub_module_a,
                            },
                        },
                    }),
                }),
                .{},
            );

        fake_install_cmd.dependOn(&step_a.step);

        const step_b =
            b.addInstallArtifact(
                b.addLibrary(.{
                    .name = "fake_library_b",
                    .root_module = b.createModule(.{
                        .root_source_file = path,
                        .target = target,
                        .optimize = optimize,
                        .imports = &.{
                            .{
                                .name = "sub_module",
                                .module = sub_module_b,
                            },
                        },
                    }),
                }),
                .{},
            );
        fake_install_cmd.dependOn(&step_b.step);
    }
}

const std = @import("std");
const zlinter = @import("zlinter");

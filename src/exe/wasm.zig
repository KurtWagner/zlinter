const WasmState = struct {
    result: ?[]const u8 = null,

    fn parse(
        self: *WasmState,
        gpa: std.mem.Allocator,
        source: [:0]const u8,
    ) error{ OutOfMemory, WriteFailed }![]const u8 {
        self.freeResult(gpa);

        const json = try zlinter.explorer.parseToJsonStringAlloc(source, gpa);
        self.result = json;
        return json;
    }

    fn resultPtr(self: *const WasmState) ?[*]const u8 {
        return if (self.result) |slice| slice.ptr else null;
    }

    fn freeResult(self: *WasmState, gpa: std.mem.Allocator) void {
        if (self.result) |slice| {
            gpa.free(slice);
            self.result = null;
        }
    }
};

fn allocBuffer(gpa: std.mem.Allocator, len: u32) ?[*]u8 {
    if (len == 0) return null;
    const slice = gpa.allocSentinel(u8, len, 0) catch return null;
    return slice.ptr;
}

fn freeBuffer(gpa: std.mem.Allocator, ptr: ?[*]u8, len: u32) void {
    if (len == 0) return;
    const buffer_ptr = ptr orelse return;
    gpa.free(buffer_ptr[0..len :0]);
}

// zlinter-disable-next-line no_global_vars - single-threaded WASM module state
var state: WasmState = .{};

/// Allocates a null-terminated buffer of `len` payload bytes in WASM linear
/// memory for host-to-guest input. Returns null (0) if `len == 0` or
/// allocation fails.
fn wasmAlloc(len: u32) callconv(.c) ?[*]u8 {
    return allocBuffer(std.heap.wasm_allocator, len);
}

/// Frees a buffer previously allocated with the exported `alloc` (`wasmAlloc`).
fn wasmFree(ptr: ?[*]u8, len: u32) callconv(.c) void {
    freeBuffer(std.heap.wasm_allocator, ptr, len);
}

/// Parses `input_len` bytes of Zig source from `input_ptr` (allocated via
/// `alloc` so byte `input_ptr[input_len]` is NUL) into a module-owned AST JSON
/// string and returns its byte length, or 0 on error (e.g. out of memory).
/// Read the output from `resultPtr()[0..len]` and release it with `freeResult()`.
fn wasmParse(input_ptr: ?[*]const u8, input_len: u32) callconv(.c) u32 {
    const source: [:0]const u8 = if (input_len == 0)
        ""
    else blk: {
        const ptr = input_ptr orelse return 0;
        break :blk ptr[0..input_len :0];
    };

    const json = state.parse(std.heap.wasm_allocator, source) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return 0,
    };
    return std.math.cast(u32, json.len) orelse {
        state.freeResult(std.heap.wasm_allocator);
        return 0;
    };
}

/// Returns a pointer to the most recent `parse` JSON output, or null (0).
/// The returned pointer is invalidated by `freeResult()` or the next `parse()` call.
fn wasmResultPtr() callconv(.c) ?[*]const u8 {
    return state.resultPtr();
}

/// Frees the JSON output buffer held from the most recent `parse` call.
fn wasmFreeResult() callconv(.c) void {
    state.freeResult(std.heap.wasm_allocator);
}

comptime {
    if (builtin.cpu.arch.isWasm()) {
        @export(&wasmAlloc, .{ .name = "alloc" });
        @export(&wasmFree, .{ .name = "free" });
        @export(&wasmParse, .{ .name = "parse" });
        @export(&wasmResultPtr, .{ .name = "resultPtr" });
        @export(&wasmFreeResult, .{ .name = "freeResult" });
    }
}

const builtin = @import("builtin");
const std = @import("std");
const zlinter = @import("zlinter");

test "WasmState parses source into separate owned JSON buffer without overflowing input" {
    const gpa = std.testing.allocator;
    var wasm_state: WasmState = .{};
    defer wasm_state.freeResult(gpa);

    const source = "pub fn main() void {\n    const x: u32 = 42;\n    _ = x;\n}\n";
    const input_len: u32 = @intCast(source.len);
    const input_ptr = allocBuffer(gpa, input_len).?;
    defer freeBuffer(gpa, input_ptr, input_len);
    @memcpy(input_ptr[0..input_len], source);

    const json = try wasm_state.parse(gpa, input_ptr[0..input_len :0]);
    // AST JSON is much larger than the source; input buffer must remain untouched.
    try std.testing.expect(json.len > input_len);
    try std.testing.expectEqualStrings(source, input_ptr[0..input_len]);

    const out_ptr = wasm_state.resultPtr().?;
    try std.testing.expectEqual(json.ptr, out_ptr);
    try std.testing.expect(out_ptr != @as([*]const u8, input_ptr));

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        out_ptr[0..json.len],
        .{},
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expect(parsed.value.object.get("tokens") != null);
    try std.testing.expect(parsed.value.object.get("body") != null);

    wasm_state.freeResult(gpa);
    try std.testing.expectEqual(null, wasm_state.resultPtr());
}

test "WasmState handles empty input and repeated parse calls without leaking" {
    const gpa = std.testing.allocator;
    var wasm_state: WasmState = .{};
    defer wasm_state.freeResult(gpa);

    try std.testing.expectEqual(null, allocBuffer(gpa, 0));
    freeBuffer(gpa, null, 0);

    const empty_json = try wasm_state.parse(gpa, "");
    try std.testing.expect(empty_json.len > 0);
    const empty_ptr = wasm_state.resultPtr().?;
    const empty_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        empty_ptr[0..empty_json.len],
        .{},
    );
    defer empty_parsed.deinit();

    // Calling parse again without freeResult must free the prior result cleanly.
    const second_source: [:0]const u8 = "const a = 1;\n";
    const second_json = try wasm_state.parse(gpa, second_source);
    try std.testing.expect(second_json.len > second_source.len);
    try std.testing.expect(wasm_state.resultPtr() != null);
}

test "WasmState.parse propagates OutOfMemory on allocation failure" {
    const gpa = std.testing.allocator;
    var wasm_state: WasmState = .{};
    defer wasm_state.freeResult(gpa);

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        wasm_state.parse(failing.allocator(), "const a = 1;\n"),
    );
    try std.testing.expectEqual(null, wasm_state.resultPtr());
}

test {
    std.testing.refAllDecls(@This());
}

//! Renders the website explorer HTML template at build time.

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3)
        std.process.fatal("Expected template input path and output file path arguments", .{});

    const template_path = args[1];
    const output_path = args[2];

    var input_file = std.Io.Dir.cwd().openFile(io, template_path, .{}) catch |err| {
        std.process.fatal("Unable to open template '{s}': {s}", .{ template_path, @errorName(err) });
    };
    defer input_file.close(io);

    var output_file = std.Io.Dir.cwd().createFile(io, output_path, .{}) catch |err| {
        std.process.fatal("Unable to create output '{s}': {s}", .{ output_path, @errorName(err) });
    };
    defer output_file.close(io);

    var read_buffer: [1024]u8 = undefined;
    var file_reader = input_file.reader(io, &read_buffer);

    var write_buffer: [1024]u8 = undefined;
    var file_writer = output_file.writer(io, &write_buffer);

    var template_name: std.Io.Writer.Allocating = .init(gpa);
    defer template_name.deinit();

    const timestamp = std.Io.Clock.real.now(io);
    const build_timestamp = try init.arena.allocator().print(
        "{d}",
        .{@divTrunc(timestamp.nanoseconds, std.time.ns_per_ms)},
    );

    while (true)
        if (file_reader.interface.streamDelimiter(&file_writer.interface, '{')) |_| {
            file_reader.interface.toss(1);

            if (file_reader.interface.streamDelimiter(&template_name.writer, '}')) |_| {
                defer template_name.clearRetainingCapacity();

                if (std.mem.eql(u8, template_name.written(), "zig_version"))
                    try file_writer.interface.writeAll(builtin.zig_version_string)
                else if (std.mem.eql(u8, template_name.written(), "build_timestamp"))
                    try file_writer.interface.writeAll(build_timestamp)
                else
                    std.process.fatal("Unable to handle template: {s}", .{template_name.written()});
                file_reader.interface.toss(1);
            } else |_| std.process.fatal("Invalid template: Unable to find closing }}", .{});
        } else |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };

    try file_writer.interface.flush();
    return std.process.cleanExit(io);
}

const builtin = @import("builtin");
const std = @import("std");

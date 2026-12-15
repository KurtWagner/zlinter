const Resource = struct {
    pub fn init(allocator: std.mem.Allocator) !Resource {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *Resource) void {
        _ = self;
    }
};

pub fn tryInitCapacity(allocator: std.mem.Allocator) !void {
    var list = try std.ArrayList(u8).initCapacity(allocator, 10);
    _ = &list;
}

pub fn tryEnumLiteralInitCapacity(allocator: std.mem.Allocator) !void {
    var list: std.ArrayList(u8) = try .initCapacity(allocator, 10);
    _ = &list;
}

pub fn catchInitCapacity(allocator: std.mem.Allocator) !void {
    var list = std.ArrayList(u8).initCapacity(allocator, 10) catch |err| return err;
    _ = &list;
}

pub fn groupedTryInit(allocator: std.mem.Allocator) !void {
    var resource = (try Resource.init(allocator));
    _ = &resource;
}

pub fn tryWithErrdefer(allocator: std.mem.Allocator) !void {
    var list = try std.ArrayList(u8).initCapacity(allocator, 10);
    errdefer list.deinit(allocator);
}

pub fn tryWithArena(arena: std.mem.Allocator) !void {
    var list = try std.ArrayList(u8).initCapacity(arena, 10);
    _ = &list;
}

pub fn catchWithErrdefer(allocator: std.mem.Allocator) !void {
    var resource = Resource.init(allocator) catch return error.OutOfMemory;
    errdefer resource.deinit();
}

const std = @import("std");

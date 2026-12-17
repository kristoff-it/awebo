const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Voice = @This();

pub fn deinit(v: Voice, gpa: Allocator) void {
    _ = v;
    _ = gpa;
}

pub fn format(v: Voice, w: *Io.Writer) !void {
    try w.print("Voice(id: {} name: '{s}')", .{ v.id, v.name });
}

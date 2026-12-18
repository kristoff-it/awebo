const MessageWindow = @This();

pub const window_size: u32 = std.math.maxInt(WindowSize) + 1;
pub const WindowSize = u6;

buffer: [window_size]Message = undefined,
tail: WindowSize = 0,
len: @TypeOf(window_size) = 0,

indexes: struct {
    id: std.AutoHashMapUnmanaged(proto.message.Id, usize) = .empty,
} = .{},

pub fn reset(mw: *MessageWindow, gpa: std.mem.Allocator) void {
    mw.deinit(gpa);
    mw.* = .{};
}

pub fn deinit(mw: *MessageWindow, gpa: std.mem.Allocator) void {
    for (mw.slices()) |s| for (s) |msg| msg.deinit(gpa);
    mw.indexes.id.deinit(gpa);
}

pub fn pushOld(mw: *MessageWindow, gpa: Allocator, msg: Message) !void {
    if (mw.latest()) |l| assert(l.id.uid().compare(.gt, msg.id.uid()));
    const gop = try mw.indexes.id.getOrPut(gpa, msg.id);
    if (!gop.found_existing) {
        mw.tail -%= 1;

        if (mw.len == window_size) {
            assert(mw.indexes.id.remove(mw.buffer[mw.tail].id));
            mw.buffer[mw.tail].deinit(gpa);
        } else mw.len += 1;

        mw.buffer[mw.tail] = msg;
        gop.value_ptr.* = mw.tail;
    }
}

pub fn pushNew(mw: *MessageWindow, gpa: std.mem.Allocator, msg: Message) !void {
    if (mw.latest()) |l| assert(l.id.uid().compare(.lt, msg.id.uid()));
    const gop = try mw.indexes.id.getOrPut(gpa, msg.id);
    log.debug("buffer {} == {}", .{ msg.id, gop.found_existing });
    if (!gop.found_existing) {
        gop.value_ptr.* = mw.doPushNew(gpa, msg);
    }
}

/// Asserts that mw.len < window_size.
/// Used when initially loading messages from the database newest-to-oldest.
pub fn backfill(mw: *MessageWindow, gpa: Allocator, msg: Message) !void {
    assert(mw.len < window_size);

    const idx = mw.tail -% 1;
    mw.buffer[idx] = msg;
    mw.len += 1;
    mw.tail = idx;

    const gop = try mw.indexes.id.getOrPut(gpa, msg.id);
    assert(!gop.found_existing);
    gop.value_ptr.* = idx;
}

fn doPushNew(mw: *MessageWindow, gpa: Allocator, msg: Message) usize {
    const new_head = if (mw.len == window_size) blk: {
        const new_head = mw.tail;
        assert(mw.indexes.id.remove(mw.buffer[new_head].id));
        mw.buffer[new_head].deinit(gpa);
        mw.tail +%= 1;
        break :blk new_head;
    } else blk: {
        const tail_w: u32 = mw.tail;
        const head: WindowSize = @intCast(@mod(tail_w + mw.len, window_size));
        mw.len += 1;
        break :blk head;
    };
    mw.buffer[new_head] = msg;
    return new_head;
}

pub fn latest(mw: *const MessageWindow) ?*const Message {
    if (mw.len == 0) return null;
    const head: WindowSize = @intCast(mw.len - 1);
    const idx: WindowSize = mw.tail +% head;
    return &mw.buffer[idx];
}

pub fn oldest(mw: *MessageWindow) ?*Message {
    if (mw.len == 0) return null;
    return &mw.buffer[mw.tail];
}

/// First slice starts at mw.tail, second slice ends at newest message
pub fn slices(mw: *const MessageWindow) [2][]const Message {
    const len_wraps = window_size - mw.tail < mw.len;

    if (len_wraps) {
        const tail_w: u32 = mw.tail;
        const end: WindowSize = @intCast(@mod(tail_w + mw.len, window_size));
        return .{ mw.buffer[mw.tail..], mw.buffer[0..end] };
    } else {
        return .{ mw.buffer[mw.tail..][0..mw.len], &.{} };
    }
}

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.message_window);
const Allocator = std.mem.Allocator;

const Message = @import("../Message.zig");
const proto = @import("../../proto.zig");

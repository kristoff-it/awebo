const PacketQueue = @This();

const capacity = 64;

comptime {
    assert(std.math.isPowerOfTwo(capacity));
}
const PacketIndex = @Int(.unsigned, std.math.log2(capacity));
const PacketsLen = @Int(.unsigned, std.math.log2(capacity) + 1);

pub const empty: PacketQueue = .{
    .packets = @splat(.{
        .num_chunks = undefined,
        .last_chunk_len = undefined,
        .buf = &.{},
    }),
    .state = .init(.{ .next = 0, .len = 0 }),
    .reader = .{
        .head = 0,
        .wip_len = 0,
        .finishing_len = 0,
        .next_chunk = 1,
    },
    .writer = .{
        .wip = null,
    },
};

packets: [capacity]Packet align(std.atomic.cache_line),

state: std.atomic.Value(packed struct(u32) {
    /// Next index to *write* to.
    next: PacketIndex,
    /// Number of packets currently written, the last of which is at `next -% 1`.
    len: PacketsLen,

    unused: @Int(.unsigned, 32 - @bitSizeOf(PacketIndex) - @bitSizeOf(PacketsLen)) = 0,
}) align(std.atomic.cache_line),

reader: struct {
    head: PacketIndex,
    wip_len: PacketsLen,
    finishing_len: PacketsLen,
    next_chunk: u16,
} align(std.atomic.cache_line),

writer: struct {
    wip: ?PacketIndex,
} align(std.atomic.cache_line),

pub fn deinit(pq: *PacketQueue, gpa: Allocator) void {
    for (&pq.packets) |*p| gpa.free(p.buf);
}

pub fn reset(pq: *PacketQueue) void {
    pq.state = .init(.{ .next = 0, .len = 0 });
    pq.reader = .{
        .head = 0,
        .wip_len = 0,
        .finishing_len = 0,
        .next_chunk = 1,
    };
    pq.writer = .{
        .wip = null,
    };
}

pub fn prepareBuffers(pq: *PacketQueue, gpa: Allocator, packet_capacity: usize) Allocator.Error!void {
    for (&pq.packets) |*p| {
        if (p.buf.len < packet_capacity) {
            p.buf = try gpa.realloc(p.buf, packet_capacity);
        }
    }
}

pub const BeginWriteOptions = struct {
    num_chunks: u16,
    last_chunk_len: u16,
};
pub fn beginWrite(pq: *PacketQueue, gpa: Allocator, opts: BeginWriteOptions) Allocator.Error!?[]u8 {
    return pq.beginWriteInner(gpa, opts);
}
pub fn beginWriteAssumeCapacity(pq: *PacketQueue, opts: BeginWriteOptions) ?[]u8 {
    return pq.beginWriteInner(null, opts) catch |err| switch (err) {
        error.OutOfMemory => unreachable, // `maybe_gpa` is `null`
    };
}
fn beginWriteInner(
    pq: *PacketQueue,
    maybe_gpa: ?Allocator,
    opts: BeginWriteOptions,
) Allocator.Error!?[]u8 {
    assert(pq.writer.wip == null);
    assert(opts.num_chunks > 0);
    assert(opts.last_chunk_len > 0);
    assert(opts.last_chunk_len <= Packet.full_chunk_len);
    const state = pq.state.load(.acquire);
    if (state.len == capacity) {
        return null;
    } else {
        const pi = state.next;
        const p = &pq.packets[pi];
        p.* = .{
            .num_chunks = opts.num_chunks,
            .last_chunk_len = opts.last_chunk_len,
            .buf = p.buf,
        };
        const total_len = @as(usize, opts.num_chunks - 1) * Packet.full_chunk_len + opts.last_chunk_len;
        if (p.buf.len < total_len) {
            const gpa = maybe_gpa.?; // missing call to `prepareBuffers`
            p.buf = try gpa.realloc(p.buf, total_len);
        }
        pq.writer.wip = pi;
        return p.buf[0..total_len];
    }
}
pub fn commitWrite(pq: *PacketQueue) void {
    const pi = pq.writer.wip.?;
    pq.writer.wip = null;
    const add_len: PacketsLen = switch (pi) {
        // If `pi` is going to wrap back to 0, then it will increment `len` with it (since `len`
        // occupies the bits directly above `next`).
        capacity - 1 => 0,
        else => 1,
    };
    const prev_state = pq.state.fetchAdd(.{
        .next = 1,
        .len = add_len,
    }, .release);
    assert(prev_state.next == pi);
}

pub fn beginReadMainChunk(pq: *PacketQueue) ?[]const u8 {
    const prev_state = pq.state.load(.acquire);
    assert(pq.reader.head == prev_state.next -% @as(PacketIndex, @truncate(prev_state.len)));

    if (prev_state.len == pq.reader.wip_len) return null;
    assert(prev_state.len > pq.reader.wip_len);

    const new_wip_offset: PacketIndex = @intCast(pq.reader.wip_len);
    const new_wip = &pq.packets[pq.reader.head +% new_wip_offset];

    if (pq.reader.wip_len == pq.reader.finishing_len and new_wip.num_chunks == 1) {
        // This would be the next "incomplete" packet and it only contains the initial chunk, so
        // mark it as finished ASAP to free up space in the buffer.
        pq.reader.finishing_len += 1;
    }
    pq.reader.wip_len += 1;

    return new_wip.chunk(0);
}
pub fn beginReadAdditionalChunk(pq: *PacketQueue) ?[]const u8 {
    if (pq.reader.finishing_len == pq.reader.wip_len) {
        return null;
    }

    assert(pq.reader.finishing_len < pq.reader.wip_len);
    const wip_offset: PacketIndex = @intCast(pq.reader.finishing_len);
    const wip = &pq.packets[pq.reader.head +% wip_offset];
    const chunk_index = pq.reader.next_chunk;

    if (pq.reader.next_chunk + 1 < wip.num_chunks) {
        // There are more chunks in this packet.
        pq.reader.next_chunk += 1;
    } else {
        // We've read all chunks in this packet; mark it as finished and move on to the next one.
        pq.reader.finishing_len += 1;
        pq.reader.next_chunk = 1;
        // There could be some packets after this which only contained one chunk and are therefore
        // already finished; detect those and mark them as such.
        while (pq.reader.finishing_len < pq.reader.wip_len) {
            const other_wip_offset: PacketIndex = @intCast(pq.reader.finishing_len);
            const other_wip = &pq.packets[pq.reader.head +% other_wip_offset];
            if (other_wip.num_chunks == 1) {
                pq.reader.finishing_len += 1;
            } else {
                break;
            }
        }
    }

    return wip.chunk(chunk_index);
}
pub fn commitAllReads(pq: *PacketQueue) void {
    if (pq.reader.finishing_len == 0) return;
    const prev_state = pq.state.fetchSub(.{
        .next = 0,
        .len = pq.reader.finishing_len,
    }, .release);
    assert(prev_state.len >= pq.reader.wip_len);
    assert(pq.reader.head == prev_state.next -% @as(PacketIndex, @truncate(prev_state.len)));
    pq.reader.head +%= @truncate(pq.reader.finishing_len);
    pq.reader.wip_len -= pq.reader.finishing_len;
    pq.reader.finishing_len = 0;
}

const Packet = struct {
    num_chunks: u16,
    last_chunk_len: u16,
    buf: []u8,

    const full_chunk_len = 1280;

    fn chunk(p: *const Packet, index: u16) []u8 {
        assert(index < p.num_chunks);
        const len: u16 = switch (index == p.num_chunks - 1) {
            true => p.last_chunk_len,
            false => full_chunk_len,
        };
        const start = @as(usize, index) * full_chunk_len;
        return p.buf[start..][0..len];
    }
};

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

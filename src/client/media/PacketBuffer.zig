const PacketBuffer = @This();

const packets_len = 64;
const max_chunk_len = awebo.protocol.media.Video.data_per_chunk;

const PacketIndex = @Int(.unsigned, std.math.log2(packets_len));
const PacketsLen = @Int(.unsigned, std.math.log2(packets_len) + 1);

comptime {
    assert(std.math.isPowerOfTwo(packets_len));
}

packets: [packets_len]Packet,

state: std.atomic.Value(State),

oldest_wip_seq: u32,

recent_ready_lens: [64]PacketsLen,
target_ready_len: PacketsLen,

comptime {
    // MLUGG HACK: disable zig fmt
    if (false) {
        _ = 1 orelse 2 catch 3;
    }
}

const State = packed struct(u32) {
    ready_start: PacketIndex,
    ready_len: PacketsLen,
    first_ready_locked: bool,
    notify_ready: bool,
    _: @Int(.unsigned, 32 - 2 - @bitSizeOf(PacketIndex) - @bitSizeOf(PacketsLen)) = 0,
};

pub const init: PacketBuffer = .{
    .state = .init(.{
        .ready_start = 0,
        .ready_len = 0,
        .first_ready_locked = false,
        .notify_ready = false,
    }),
    .packets = @splat(.{
        .seq = 0,
        .keyframe = false,
        .num_chunks = 0,
        .num_pending_chunks = 0,
        .last_chunk_len = 0,
        .chunk_bits = &.{},
        .buf = &.{},
    }),
    .oldest_wip_seq = 0,
    .recent_ready_lens = @splat(0),
    .target_ready_len = 1,
};

pub fn deinit(pb: *PacketBuffer, gpa: Allocator) void {
    for (&pb.packets) |*packet| {
        gpa.free(packet.chunk_bits);
        gpa.free(packet.buf);
    }
    pb.* = undefined;
}

pub const Packet = struct {
    seq: u32,
    keyframe: bool,
    num_chunks: u16,
    num_pending_chunks: u16,
    last_chunk_len: u16,
    chunk_bits: []u8,
    buf: []u8,

    pub fn slice(p: *const Packet) []const u8 {
        assert(p.seq != 0);
        assert(p.num_pending_chunks == 0);
        const len = (p.num_chunks - 1) * max_chunk_len + p.last_chunk_len;
        return p.buf[0..len];
    }

    fn insertChunk(
        p: *Packet,
        gpa: Allocator,
        seq: u32,
        keyframe: bool,
        chunk_index: u16,
        num_chunks: u16,
        data: []u8,
    ) (Allocator.Error || error{
        BadChunkHeader,
        BadChunkSize,
        DuplicateChunk,
    })!void {
        assert(seq > 0);

        if (num_chunks == 0) {
            return error.BadChunkHeader;
        }
        if (chunk_index >= num_chunks) {
            return error.BadChunkHeader;
        }

        if (p.seq == 0) {
            p.seq = seq;
            p.keyframe = keyframe;
            p.num_chunks = num_chunks;
            p.num_pending_chunks = num_chunks;
            p.last_chunk_len = 0;

            const need_chunk_bits_len = @divCeil(num_chunks, 8);
            if (p.chunk_bits.len < need_chunk_bits_len) {
                p.chunk_bits = try gpa.realloc(p.chunk_bits, need_chunk_bits_len);
            }
            @memset(p.chunk_bits[0..need_chunk_bits_len], 0);

            const need_buf_len = num_chunks * max_chunk_len;
            if (p.buf.len < need_buf_len) {
                p.buf = try gpa.realloc(p.buf, need_buf_len);
            }
            @memset(p.buf[0..need_buf_len], undefined);
        } else {
            assert(p.seq == seq);
            if (num_chunks != p.num_chunks) {
                return error.BadChunkHeader;
            }
        }

        const mask = @as(u8, 1) << @intCast(chunk_index % 8);
        if ((p.chunk_bits[chunk_index / 8] & mask) != 0) {
            return error.DuplicateChunk;
        }
        assert(p.num_pending_chunks > 0);
        p.chunk_bits[chunk_index / 8] |= mask;
        p.num_pending_chunks -= 1;

        if (chunk_index == p.num_chunks - 1) {
            if (data.len > max_chunk_len) {
                return error.BadChunkSize;
            }
            assert(p.last_chunk_len == 0);
            p.last_chunk_len = @intCast(data.len);
            @memcpy(p.buf[chunk_index * max_chunk_len..][0..data.len], data);
        } else {
            if (data.len != max_chunk_len) {
                return error.BadChunkSize;
            }
            @memcpy(p.buf[chunk_index * max_chunk_len..][0..max_chunk_len], data);
        }
    }
};

pub fn receiveChunk(
    pb: *PacketBuffer,
    io: Io,
    gpa: Allocator,
    seq: u32,
    video_header: awebo.protocol.media.Video,
    video_data: []u8,
) (Allocator.Error || error{AlreadyReported})!void {
    if (seq < pb.oldest_wip_seq) {
        // Old packet, ignore it.
        return;
    }
    if (false) log.debug(
        "recv seq {d} chunk {d}/{d}",
        .{seq, video_header.chunk_id,video_header.total_chunks},
    );

    const wip_start: PacketIndex, const wip_len: PacketsLen = wip: {
        var prev_state = pb.state.load(.acquire);
        while (true) {
            {
                const wip_len = @as(PacketsLen, packets_len) - prev_state.ready_len;
                if (seq - pb.oldest_wip_seq < wip_len) break :wip .{
                    @truncate(prev_state.ready_start +% prev_state.ready_len),
                    wip_len,
                };
            }

            // MLUGG TODO: the problem could be many things (e.g. earlier packet was missing chunks)
            // so we should detect the actual case we're in and try to be smart
            //
            // We're receiving packets faster than they're being processed! Drop all packets which
            // are currently ready and start all wip packets over from this seq.
            if (pb.state.cmpxchgWeak(prev_state, .{
                .ready_start = prev_state.ready_start,
                .ready_len = @intFromBool(prev_state.first_ready_locked),
                .first_ready_locked = prev_state.first_ready_locked,
                .notify_ready = prev_state.notify_ready,
            }, .acquire, .monotonic)) |new_state| {
                prev_state = new_state;
                continue;
            }

            const wip_start = prev_state.ready_start +% @intFromBool(prev_state.first_ready_locked);
            const wip_len = @as(PacketsLen, packets_len) - @intFromBool(prev_state.first_ready_locked);

            log.warn(
                "reader thread running behind (got seq {d} while oldest_wip_seq is {d}); dropping all buffered packets",
                .{seq, pb.oldest_wip_seq},
            );

            pb.oldest_wip_seq = seq;
            for (0..wip_len) |offset_usize| {
                const offset: PacketIndex = @intCast(offset_usize);
                pb.packets[wip_start +% offset].seq = 0;
            }

            break :wip .{ wip_start, wip_len };
        }
    };

    const wip_packet_offset: PacketIndex = @intCast(seq - pb.oldest_wip_seq);

    const wip_packet = &pb.packets[wip_start +% wip_packet_offset];
    wip_packet.insertChunk(
        gpa,
        seq,
        video_header.keyframe,
        video_header.chunk_id,
        video_header.total_chunks,
        video_data,
    ) catch |err| switch (err) {
        error.BadChunkHeader,
        error.BadChunkSize,
        error.DuplicateChunk,
        => |e| {
            log.err("network error: {t}", .{e});
            return error.AlreadyReported;
        },
        else => |e| return e,
    };

    if (false) {
        log.debug("insert chunk into packet index '{d}'; seq={d}, pending={d}, pending+index={d}", .{
            wip_start+%wip_packet_offset,
            wip_packet.seq,
            wip_packet.num_pending_chunks,
            wip_packet.num_pending_chunks+video_header.chunk_id,
        });
    }

    {
        var new_ready: PacketsLen = 0;
        while (new_ready < wip_len) {
            const next_index: PacketIndex = @truncate(wip_start +% new_ready);
            if (pb.packets[next_index].seq == 0) break;
            if (pb.packets[next_index].num_pending_chunks > 0) break;
            new_ready += 1;
        }

        if (new_ready > 0) {
            var prev_state = pb.state.load(.acquire);
            while (pb.state.cmpxchgWeak(prev_state, .{
                .ready_start = prev_state.ready_start,
                .ready_len = prev_state.ready_len + new_ready,
                .first_ready_locked = prev_state.first_ready_locked,
                .notify_ready = false,
            }, .release, .monotonic)) |new_state| {
                prev_state = new_state;
            }
            log.debug("completed {d} new packets (total ready: {d})", .{new_ready,prev_state.ready_len+new_ready});
            if (prev_state.notify_ready) {
                io.futexWake(State, &pb.state.raw, 1);
            }
            pb.oldest_wip_seq += new_ready;
        }
    }
}

pub const Correction = enum {
    read_slower,
    none,
    read_faster,
};
pub fn acquirePacket(pb: *PacketBuffer, io: Io) Io.Cancelable!struct { *Packet, Correction } {
    var prev_state = pb.state.load(.monotonic);

    @memmove(
        pb.recent_ready_lens[1..],
        pb.recent_ready_lens[0..pb.recent_ready_lens.len - 1],
    );
    pb.recent_ready_lens[0] = prev_state.ready_len;

    while (true) {
        assert(!prev_state.first_ready_locked);
        // If the reader has been starved of packets, wait for the first 2 or 3 to be ready, so that we
        // can handle some jitter.
        if (prev_state.notify_ready) {
            try io.futexWait(State, &pb.state.raw, prev_state);
            prev_state = pb.state.load(.monotonic);
        } else if (prev_state.ready_len == 0) {
            if (pb.state.cmpxchgWeak(prev_state, .{
                .ready_start = prev_state.ready_start,
                .ready_len = prev_state.ready_len,
                .first_ready_locked = false,
                .notify_ready = true,
            }, .monotonic, .monotonic)) |new_state| {
                prev_state = new_state;
            } else {
                prev_state.notify_ready = true;
                log.warn("no packets buffered, waiting", .{});
            }
        } else {
            if (pb.state.cmpxchgWeak(prev_state, .{
                .ready_start = prev_state.ready_start,
                .ready_len = prev_state.ready_len,
                .first_ready_locked = true,
                .notify_ready = false,
            }, .acquire, .monotonic)) |new_state| {
                prev_state = new_state;
            } else {
                break;
            }
        }
    }
    const packet = &pb.packets[prev_state.ready_start];
    assert(packet.seq != 0);

    const avg_delta: f32, const cur_delta: f32 = deltas: {
        var avg_ready_len: f32 = 0.0;
        for (pb.recent_ready_lens) |ready_len| avg_ready_len += ready_len;
        avg_ready_len /= pb.recent_ready_lens.len;

        var stddev: f32 = 0.0;
        for (pb.recent_ready_lens) |ready_len| {
            stddev += std.math.pow(f32, avg_ready_len - @as(f32, ready_len), 2.0);
        }
        stddev *= @as(f32, 1.0) / (pb.recent_ready_lens.len - 1);
        stddev = @sqrt(stddev);

        // ~95% of packets will fall within two standard deviations, so that seems like a good
        // estimate (clamped to a reasonable range). To avoid constantly changing our target and
        // therefore introducing jitter in the reader, we'll only apply this target if it differs
        // from the existing one by a non-trivial amount.
        const candidate: PacketsLen = @ceil(std.math.clamp(2 * stddev, 1, @divExact(packets_len, 2)));
        if (candidate < pb.target_ready_len - 1 or
            candidate > pb.target_ready_len or
            (candidate == 1 and pb.target_ready_len > 1))
        {
            pb.target_ready_len = candidate;
            log.debug("new target_ready_len is {d}", .{pb.target_ready_len});
        }

        log.debug("avg_ready_len={d:.2}; stddev={d:.2}; target_ready_len={d}", .{
            avg_ready_len, stddev, pb.target_ready_len,
        });

        break :deltas .{
            avg_ready_len - @as(f32, pb.target_ready_len),
            @as(f32, pb.recent_ready_lens[0]) - @as(f32, pb.target_ready_len),
        };
    };
    const correction: Correction = c: {
        if (avg_delta < -0.5 and cur_delta < -0.5) break :c .read_slower;
        if (avg_delta > 0.5 and cur_delta > 0.5) break :c .read_faster;
        break :c .none;
    };
    log.debug("packet seq={d}{s}; {d} ready packets (target {d}); suggesting correction '{t}'", .{
        packet.seq, if (packet.keyframe) " (keyframe)" else "", prev_state.ready_len, pb.target_ready_len, correction,
    });

    return .{ packet, correction };
}
pub fn releasePacket(pb: *PacketBuffer, packet: *Packet) void {
    packet.seq = 0;
    var prev_state = pb.state.load(.monotonic);
    while (true) {
        assert(packet == &pb.packets[prev_state.ready_start]);
        assert(prev_state.first_ready_locked);
        assert(!prev_state.notify_ready);
        prev_state = pb.state.cmpxchgWeak(prev_state, .{
            .ready_start = prev_state.ready_start +% 1,
            .ready_len = prev_state.ready_len - 1,
            .first_ready_locked = false,
            .notify_ready = false,
        }, .release, .monotonic) orelse break;
    }
}

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.packet_buffer);
const Allocator = std.mem.Allocator;
const Io = std.Io;

const awebo = @import("../../awebo.zig");

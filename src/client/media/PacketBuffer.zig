const PacketBuffer = @This();

/// This must be quite large, because it holds not only packets whose payloads we are currently
/// buffering, but also information about previous packets so that we can determine network
/// conditions. We want this to hold approximately a couple of seconds' worth of data so that our
/// averages aren't too noisy but we still respond to network condition changes in a timely manner.
const packet_buffer_len = 256;

comptime {
    assert(std.math.isPowerOfTwo(packet_buffer_len));
}
const PacketIndex = @Int(.unsigned, std.math.log2_int(u16, packet_buffer_len));

max_chunk_len: usize,
max_buffered_duration: Io.Duration,

mutex: Io.Mutex,
new_chunk: Io.Condition,

head: PacketIndex,
head_seq: u32,

last_target_update: ?Io.Timestamp,
target_buffered_duration: Io.Duration,
inter_packet_delta: Io.Duration,
/// How far a packet's buffered duration can move either side of `target_buffered_duration` before
/// we start assuming we have desynced and attempting to correct for it.
allowance: Io.Duration,

src_bitrate: u32,

packets: [packet_buffer_len]Packet,
submitted_buf: []u8,

/// Whether we are currently in `restartFromKeyframe`. Only used to avoid printing some unhelpful
/// logs in that case.
restarting: bool,

/// These stats aren't used for computing our target buffer duration or anything, they're just
/// returned by `getStats` for debugging.
last_keyframe: struct {
    seq: u32,
    submit: ?Io.Timestamp,
},

fn updateTarget(pb: *PacketBuffer, io: Io) void {
    const est_max_keyframe_chunks = 150 *| pb.src_bitrate / 1_000_000;

    var inter_packet_deltas_buf: [packet_buffer_len * 2]Io.Duration = undefined;
    var inter_packet_deltas: std.ArrayList(Io.Duration) = .initBuffer(&inter_packet_deltas_buf);

    var intra_keyframe_deltas_buf: [packet_buffer_len * 2]Io.Duration = undefined;
    var intra_keyframe_deltas: std.ArrayList(Io.Duration) = .initBuffer(&intra_keyframe_deltas_buf);

    var maybe_prev: ?*Packet = null;
    var index = pb.head +% 1; // potentially the oldest
    // First we loop over the *old* packets in `pb.packets`. Some of these have been overwritten
    // with newer packets by now, but the old ones which we still have records of contain pretty
    // accurate timing information.
    while (index != pb.head) : (index +%= 1) {
        const cur = &pb.packets[index];
        if (cur.seq == 0 or cur.seq >= pb.head_seq) continue;

        // This is an old packet!

        if (maybe_prev) |prev| {
            if (cur.seq < prev.seq) {
                // This can rarely happen when packets are missed in a specific sequence.
                continue;
            }
            const delta_ns = @max(prev.timestamps.start.durationTo(cur.timestamps.start).toNanoseconds(), 0);
            // These packets might have sequence numbers separated by more than 1 if we have started
            // to receive a future packet out of order.
            const num_packets = cur.seq - prev.seq;
            inter_packet_deltas.appendAssumeCapacity(.fromNanoseconds(delta_ns / num_packets));
        }

        const received_chunks = cur.num_chunks - cur.num_pending_chunks;
        if (cur.keyframe and received_chunks > 1) {
            const ns_for_current = @max(cur.timestamps.start.durationTo(cur.timestamps.chunk).toNanoseconds(), 0);
            const ns_for_all = ns_for_current / received_chunks * est_max_keyframe_chunks;
            intra_keyframe_deltas.appendAssumeCapacity(.fromNanoseconds(ns_for_all));
        }

        maybe_prev = cur;
    }
    // The next loop will look at the *new* packets in `pb.packets`. Since these are more likely to
    // have chunks we haven't received yet, we won't consider their intra-packet deltas.
    assert(index == pb.head);
    while (index != pb.head -% 1) : (index +%= 1) {
        const cur = &pb.packets[index];
        if (cur.seq == 0 or cur.seq < pb.head_seq) continue;

        // This is a new packet!

        if (maybe_prev) |prev| {
            if (cur.seq < prev.seq) {
                // This can rarely happen when specific packets are missed.
                continue;
            }
            const delta_ns = @max(prev.timestamps.start.durationTo(cur.timestamps.start).toNanoseconds(), 0);
            // These packets might have sequence numbers separated by more than 1 if we have started
            // to receive a future packet out of order.
            const num_packets = cur.seq - prev.seq;
            inter_packet_deltas.appendAssumeCapacity(.fromNanoseconds(delta_ns / num_packets));
        }

        const received_chunks = cur.num_chunks - cur.num_pending_chunks;
        if (cur.keyframe and received_chunks > 1) {
            const ns_for_current = @max(cur.timestamps.start.durationTo(cur.timestamps.chunk).toNanoseconds(), 0);
            const ns_for_all = ns_for_current / received_chunks * est_max_keyframe_chunks;
            intra_keyframe_deltas.appendAssumeCapacity(.fromNanoseconds(ns_for_all));
        }

        maybe_prev = cur;
    }

    // Timing information collected, now for some maths! We'll compute the mean and standard
    // deviation of the inter-packet and inter-chunk deltas. (The following floating-point
    // variables store nanosecond durations.)

    var inter_packet_delta_avg: f32 = 0.0;
    for (inter_packet_deltas.items) |delta| {
        inter_packet_delta_avg += @floatFromInt(delta.toNanoseconds());
    }
    inter_packet_delta_avg /= @floatFromInt(@max(inter_packet_deltas.items.len, 1));

    var intra_keyframe_delta_avg: f32 = 0.0;
    for (intra_keyframe_deltas.items) |delta| {
        intra_keyframe_delta_avg += @floatFromInt(delta.toNanoseconds());
    }
    intra_keyframe_delta_avg /= @floatFromInt(@max(intra_keyframe_deltas.items.len, 1));

    var inter_packet_delta_stddev: f32 = 0.0;
    for (inter_packet_deltas.items) |delta| {
        const delta_ns: f32 = @floatFromInt(delta.toNanoseconds());
        inter_packet_delta_stddev += std.math.pow(f32, inter_packet_delta_avg - delta_ns, 2.0);
    }
    inter_packet_delta_stddev /= @floatFromInt(@max(inter_packet_deltas.items.len, 2) - 1);
    inter_packet_delta_stddev = @sqrt(inter_packet_delta_stddev);

    var intra_keyframe_delta_stddev: f32 = 0.0;
    for (intra_keyframe_deltas.items) |delta| {
        const delta_ns: f32 = @floatFromInt(delta.toNanoseconds());
        intra_keyframe_delta_stddev += std.math.pow(f32, intra_keyframe_delta_avg - delta_ns, 2.0);
    }
    intra_keyframe_delta_stddev /= @floatFromInt(@max(intra_keyframe_deltas.items.len, 2) - 1);
    intra_keyframe_delta_stddev = @sqrt(intra_keyframe_delta_stddev);

    // We want to ensure that each packet is read only after we have known about it for around as
    // long as is necessary to receive all of its chunks. Assuming jitter approximately follows a
    // normal distribution, we should be able to fully receive ~98% of keyframes within two standard
    // deviations of the average keyframe duration (98% rather than 95% because keyframes received
    // *faster* than this range are also fine, it's only *slower* keyframes we miss).
    var target_buffered_ns: u95 = @round(intra_keyframe_delta_avg + 2.0 * intra_keyframe_delta_stddev);

    // There could also be jitter in when we *start* receiving each packet. Again, assuming an
    // approximately normal distribution of jitter, we can compensate for this ~98% of the time by
    // buffering the packet for two standard deviations (this time of the *inter*-packet delta).
    target_buffered_ns += @round(2.0 * inter_packet_delta_stddev);

    // We should have a bit of extra leniency to account for possibilities such as very rare packet
    // loss, a spike in encoding time for a single frame, etc. Adding an extra inter-packet delta
    // (i.e. one frame's worth of time) seems like a good tradeoff.
    target_buffered_ns += @round(inter_packet_delta_avg);

    target_buffered_ns = @intCast(@min(target_buffered_ns, pb.max_buffered_duration.toNanoseconds()));

    pb.target_buffered_duration = .fromNanoseconds(target_buffered_ns);
    pb.inter_packet_delta = .fromNanoseconds(@round(inter_packet_delta_avg));
    pb.allowance = .fromNanoseconds(@round(@max(2.0 * inter_packet_delta_stddev, inter_packet_delta_avg)));
    pb.last_target_update = .now(io, .awake);

    //log.debug("inter-packet delta: {f} (σ = {f})", .{ Io.Duration.fromNanoseconds(@round(inter_packet_delta_avg)), Io.Duration.fromNanoseconds(@round(inter_packet_delta_stddev)) });
    //log.debug("intra-keyframe delta: {f} (σ = {f})", .{ Io.Duration.fromNanoseconds(@round(intra_keyframe_delta_avg)), Io.Duration.fromNanoseconds(@round(intra_keyframe_delta_stddev)) });
    //log.debug("target buffer duration: {f} +/- {f}", .{ pb.target_buffered_duration, pb.allowance });
}

pub fn init(max_chunk_len: usize, max_buffered_duration: Io.Duration, src_bitrate: u32) PacketBuffer {
    return .{
        .max_chunk_len = max_chunk_len,
        .max_buffered_duration = max_buffered_duration,

        .mutex = .init,
        .new_chunk = .init,

        .head = 0,
        .head_seq = 0,

        .last_target_update = null,
        .target_buffered_duration = .zero,
        .inter_packet_delta = .zero,
        .allowance = .zero,

        .src_bitrate = src_bitrate,

        .packets = @splat(.{
            .seq = 0,
            .keyframe = undefined,
            .num_chunks = undefined,
            .num_pending_chunks = undefined,
            .num_late_chunks = undefined,
            .last_chunk_len = undefined,
            .chunk_bits = &.{},
            .buf = &.{},
            .timestamps = undefined,
        }),
        .submitted_buf = &.{},
        .restarting = false,
        .last_keyframe = .{
            .seq = 0,
            .submit = null,
        },
    };
}

pub fn deinit(pb: *PacketBuffer, gpa: Allocator) void {
    gpa.free(pb.submitted_buf);
    for (&pb.packets) |*p| {
        gpa.free(p.chunk_bits);
        gpa.free(p.buf);
    }
}

pub const SubmittedPacket = struct {
    /// Positive value means the caller should slightly delay requesting the next packet.
    /// Negative value means the caller should slightly speed up requesting the next packet.
    correction: Io.Duration,
    seq: u32,
    keyframe: bool,
    partial: bool,
    payload: []const u8,
};

pub fn restartFromKeyframe(pb: *PacketBuffer, io: Io) Io.Cancelable!SubmittedPacket {
    try pb.mutex.lock(io);
    defer pb.mutex.unlock(io);

    pb.last_keyframe = .{ .seq = 0, .submit = null };

    pb.restarting = true;
    defer pb.restarting = false;

    while (true) {
        if (pb.packets[pb.head].seq == 0 or
            pb.packets[pb.head].seq < pb.head_seq)
        {
            try pb.new_chunk.wait(io, &pb.mutex);
            continue;
        }

        assert(pb.packets[pb.head].seq == pb.head_seq);

        if (!pb.packets[pb.head].keyframe) {
            pb.head +%= 1;
            pb.head_seq +%= 1;
            continue;
        }

        const keyframe_seq = pb.packets[pb.head].seq;
        const keyframe_start = pb.packets[pb.head].timestamps.start;

        // Wait for the keyframe to be fully buffered (or, in the case of packet loss, to be very
        // old). This is necessary so that `updateTarget` can determine a reasonable value for
        // `pb.target_buffered_duration`.
        if (pb.packets[pb.head].num_pending_chunks > 0) {
            const keyframe_limit = keyframe_start.addDuration(pb.max_buffered_duration);
            if (pb.new_chunk.waitTimeout(
                io,
                &pb.mutex,
                .{ .deadline = keyframe_limit.withClock(.awake) },
            )) {
                continue;
            } else |err| switch (err) {
                error.Timeout => {},
                else => |e| return e,
            }
        }

        // Make sure it's still the same packet; it's possible (though unlikely) that we slept so
        // long that the buffer cycled all the way around.
        if (pb.packets[pb.head].seq != keyframe_seq) {
            log.warn("restart missed seq {d}; trying again", .{keyframe_seq});
            continue;
        }

        pb.updateTarget(io);

        // Since we're allowed to block for as long as we want, we're going to wait until the packet
        // has been buffered for our target duration. We need to compensate for the fact that this
        // packet will be processed by the caller immediately (since the caller doesn't have timing
        // information yet), so we'll be missing the usual delay between packets, so we need to also
        // add the inter-packet duration.
        const keyframe_deadline = keyframe_start.addDuration(pb.target_buffered_duration).addDuration(pb.inter_packet_delta);
        {
            pb.mutex.unlock(io);
            defer pb.mutex.lockUncancelable(io);
            try Io.Timeout.sleep(.{ .deadline = keyframe_deadline.withClock(.awake) }, io);
        }

        // Make sure it's still the same packet; it's *possible* (though unlikely) that we slept so
        // long that the buffer cycled all the way around.
        if (pb.packets[pb.head].seq != keyframe_seq) {
            log.warn("restart missed seq {d}; trying again", .{keyframe_seq});
            continue;
        }

        log.debug("restart from seq {d}, targeting buffer duration of {f}", .{ keyframe_seq, pb.target_buffered_duration });

        const packet = pb.nextPacketInner(io);
        assert(packet.seq == keyframe_seq);
        return packet;
    }
}
pub fn nextPacket(
    pb: *PacketBuffer,
    io: Io,
) (Io.Cancelable || error{NoPacket})!SubmittedPacket {
    try pb.mutex.lock(io);
    defer pb.mutex.unlock(io);

    if (pb.packets[pb.head].seq < pb.head_seq) {
        // This packet hasn't been replaced by a new one yet.
        return error.NoPacket;
    }
    return pb.nextPacketInner(io);
}
/// Assumes that `pb.mutex` is held and that `pb.packets[pb.head]` is an unsubmitted packet.
fn nextPacketInner(pb: *PacketBuffer, io: Io) SubmittedPacket {
    const p = &pb.packets[pb.head];
    assert(p.seq == pb.head_seq);
    pb.head +%= 1;
    pb.head_seq +%= 1;
    std.mem.swap([]u8, &p.buf, &pb.submitted_buf);
    const payload_len = (p.num_chunks - 1) * pb.max_chunk_len + p.last_chunk_len;
    const correction: Io.Duration = .fromNanoseconds(correction_ns: {
        const buffered_duration = p.timestamps.start.untilNow(io, .awake);
        const ns_from_ideal = buffered_duration.toNanoseconds() - pb.target_buffered_duration.toNanoseconds();
        if (ns_from_ideal > -pb.allowance.toNanoseconds() and ns_from_ideal < pb.allowance.toNanoseconds()) {
            break :correction_ns 0;
        } else {
            const inter_packet_ns = pb.inter_packet_delta.toNanoseconds();
            break :correction_ns std.math.clamp(
                @divFloor(-ns_from_ideal, 2),
                @divFloor(-inter_packet_ns, 5),
                @divFloor(inter_packet_ns, 5),
            );
        }
    });
    if (correction.toNanoseconds() != 0) {
        log.warn("out of sync; suggesting correction {f}", .{correction});
    }
    if (p.num_pending_chunks > 0) {
        log.warn("submitting partial packet seq={d} (missing {d}/{d} chunks)", .{
            p.seq, p.num_pending_chunks, p.num_chunks,
        });
    }
    if (p.keyframe) {
        pb.last_keyframe = .{ .seq = p.seq, .submit = .now(io, .awake) };
    }
    return .{
        .seq = p.seq,
        .keyframe = p.keyframe,
        .partial = p.num_pending_chunks > 0,
        .payload = pb.submitted_buf[0..payload_len],
        .correction = correction,
    };
}

pub const Packet = struct {
    /// If this is 0, all other fields are `undefined`, other than `chunk_bits` and `buf` which
    /// are valid slices (although the slice contents are unspecified).
    seq: u32,

    keyframe: bool,
    num_chunks: u16,
    num_pending_chunks: u16,
    num_late_chunks: u16,
    last_chunk_len: u16,
    chunk_bits: []u8,
    buf: []u8,
    timestamps: struct {
        /// When we saw the first chunk of this packet.
        start: Io.Timestamp,
        /// When we saw the latest chunk of this packet (includes late chunks).
        chunk: Io.Timestamp,
    },

    fn reset(p: *Packet) void {
        p.* = .{
            .seq = 0,
            .keyframe = undefined,
            .num_chunks = undefined,
            .num_pending_chunks = undefined,
            .num_late_chunks = undefined,
            .last_chunk_len = undefined,
            .chunk_bits = p.chunk_bits,
            .buf = p.buf,
            .timestamps = undefined,
        };
    }

    fn begin(p: *Packet, gpa: Allocator, opts: struct {
        now: Io.Timestamp,
        max_chunk_len: usize,
        seq: u32,
        keyframe: bool,
        num_chunks: u16,
    }) Allocator.Error!void {
        p.* = .{
            .seq = opts.seq,
            .keyframe = opts.keyframe,
            .num_chunks = opts.num_chunks,
            .num_pending_chunks = opts.num_chunks,
            .num_late_chunks = 0,
            .last_chunk_len = 0,
            .chunk_bits = p.chunk_bits,
            .buf = p.buf,
            .timestamps = .{
                .start = opts.now,
                .chunk = opts.now,
            },
        };

        const need_chunk_bits_len = @divCeil(opts.num_chunks, 8);
        if (p.chunk_bits.len < need_chunk_bits_len) {
            p.chunk_bits = try gpa.realloc(p.chunk_bits, need_chunk_bits_len);
        }
        @memset(p.chunk_bits[0..need_chunk_bits_len], 0);

        const need_buf_len = opts.num_chunks * opts.max_chunk_len;
        if (p.buf.len < need_buf_len) {
            p.buf = try gpa.realloc(p.buf, need_buf_len);
        }
        // We zero-initialize the buffer so that if the packet is submitted incomplete we don't give
        // actual `undefined` bytes to the media decoder.
        @memset(p.buf[0..need_buf_len], 0);
    }

    fn recvChunk(p: *Packet, pb: *const PacketBuffer, opts: struct {
        now: Io.Timestamp,
        chunk_index: u16,
        payload: []u8,
    }) (Allocator.Error || error{
        BadChunkIndex,
        BadChunkSize,
        DuplicateChunk,
    })!void {
        if (opts.chunk_index >= p.num_chunks) {
            return error.BadChunkIndex;
        }

        const mask = @as(u8, 1) << @intCast(opts.chunk_index % 8);
        if ((p.chunk_bits[opts.chunk_index / 8] & mask) != 0) {
            return error.DuplicateChunk;
        }
        p.timestamps.chunk = opts.now;

        p.chunk_bits[opts.chunk_index / 8] |= mask;
        p.num_pending_chunks -= 1;

        if (p.seq < pb.head_seq) {
            // Late chunk, but don't mark it as late in the stats if we're restarting, because in
            // that case we're skipping through packets as fast as possible so everything is late!
            if (!pb.restarting) p.num_late_chunks += 1;
            return;
        }

        if (opts.chunk_index == p.num_chunks - 1) {
            if (opts.payload.len > pb.max_chunk_len) {
                return error.BadChunkSize;
            }
            assert(p.last_chunk_len == 0);
            p.last_chunk_len = @intCast(opts.payload.len);
            @memcpy(p.buf[opts.chunk_index * pb.max_chunk_len ..][0..opts.payload.len], opts.payload);
        } else {
            if (opts.payload.len != pb.max_chunk_len) {
                return error.BadChunkSize;
            }
            @memcpy(p.buf[opts.chunk_index * pb.max_chunk_len ..][0..pb.max_chunk_len], opts.payload);
        }
    }
};

pub fn receiveChunk(pb: *PacketBuffer, io: Io, gpa: Allocator, opts: struct {
    seq: u32,
    keyframe: bool,
    chunks_len: u16,
    chunk_index: u16,
    payload: []u8,
}) (Allocator.Error || Io.Cancelable || error{AlreadyReported})!void {
    try pb.mutex.lock(io);
    defer pb.mutex.unlock(io);

    const now: Io.Timestamp = .now(io, .awake);

    if (pb.head_seq == 0) {
        log.debug("starting stream at seq={d}", .{opts.seq});
        pb.head_seq = opts.seq;
        pb.head = 0;
        for (&pb.packets) |*p| p.reset();
        try pb.packets[0].begin(gpa, .{
            .now = now,
            .max_chunk_len = pb.max_chunk_len,
            .seq = opts.seq,
            .keyframe = opts.keyframe,
            .num_chunks = opts.chunks_len,
        });
    } else if (opts.seq < pb.head_seq) {
        if (!pb.restarting or opts.keyframe) log.warn(
            "dropped late chunk {d}/{d} for seq {d} (head_seq={d})",
            .{ opts.chunk_index, opts.chunks_len, opts.seq, pb.head_seq },
        );
        // We might still be tracking statistics about when we received this packet.
        const distance: PacketIndex = @truncate(pb.head_seq - opts.seq);
        const old_index: PacketIndex = pb.head -% distance;
        if (pb.packets[old_index].seq != opts.seq) {
            return;
        }
    } else {
        const distance = opts.seq - pb.head_seq;
        const slot: PacketIndex = if (distance >= packet_buffer_len) slot: {
            log.warn(
                "packet buffer full (seq jump or reader too slow?); restarting from seq={d}",
                .{opts.seq},
            );
            pb.head = 0;
            pb.head_seq = opts.seq;
            for (&pb.packets) |*p| p.reset();
            break :slot 0;
        } else pb.head +% @as(PacketIndex, @truncate(distance));
        if (pb.packets[slot].seq != opts.seq) {
            try pb.packets[slot].begin(gpa, .{
                .now = now,
                .max_chunk_len = pb.max_chunk_len,
                .seq = opts.seq,
                .keyframe = opts.keyframe,
                .num_chunks = opts.chunks_len,
            });
        }
    }

    const index: PacketIndex = pb.head -%
        @as(PacketIndex, @truncate(pb.head_seq)) +%
        @as(PacketIndex, @truncate(opts.seq));

    assert(pb.packets[index].seq == opts.seq);
    if (opts.chunks_len != pb.packets[index].num_chunks) {
        log.err("conflicting chunk counts for seq {d}", .{opts.seq});
        return error.AlreadyReported;
    }
    if (opts.keyframe != pb.packets[index].keyframe) {
        log.err("conflicting keyframe flags for seq {d}", .{opts.seq});
        return error.AlreadyReported;
    }
    pb.packets[index].recvChunk(pb, .{
        .now = now,
        .chunk_index = opts.chunk_index,
        .payload = opts.payload,
    }) catch |err| switch (err) {
        error.BadChunkIndex => {
            log.err("invalid chunk {d}/{d} in seq {d}", .{
                opts.chunk_index, opts.chunks_len, opts.seq,
            });
            return error.AlreadyReported;
        },
        error.BadChunkSize => {
            log.err("invalid size {d} for chunk {d}/{d} in seq {d}", .{
                opts.payload.len, opts.chunk_index, opts.chunks_len, opts.seq,
            });
            return error.AlreadyReported;
        },
        error.DuplicateChunk => {
            log.warn("duplicate chunk {d}/{d} in seq {d}", .{
                opts.chunk_index, opts.chunks_len, opts.seq,
            });
            return;
        },
        else => |e| return e,
    };

    const need_target_update: bool = update: {
        const last_update = pb.last_target_update orelse break :update true;
        const since_last_update = last_update.durationTo(now);
        break :update since_last_update.toMilliseconds() > 1000;
    };
    if (need_target_update) {
        _ = pb.updateTarget(io);
    }

    pb.new_chunk.signal(io);
}

pub fn getStats(pb: *PacketBuffer, io: Io) Io.Cancelable!struct {
    buffer_duration: Io.Duration,
    jitter_allowance: Io.Duration,
    gop_duration: Io.Duration,
    keyframe_chunks: struct { total: u64, late: u64, lost: u64 },
    recent_chunks: struct { total: u64, late: u64, lost: u64 },
} {
    try pb.mutex.lock(io);
    defer pb.mutex.unlock(io);
    return .{
        .buffer_duration = pb.target_buffered_duration,
        .jitter_allowance = pb.allowance,
        .gop_duration = gop_duration: {
            const gop_start = pb.last_keyframe.submit orelse break :gop_duration .zero;
            break :gop_duration gop_start.untilNow(io, .awake);
        },
        .keyframe_chunks = keyframe_chunks: {
            const distance: PacketIndex = @truncate(pb.head_seq - pb.last_keyframe.seq);
            const keyframe_index: PacketIndex = pb.head -% distance;
            if (pb.last_keyframe.seq == 0 or
                pb.packets[keyframe_index].seq != pb.last_keyframe.seq)
            {
                break :keyframe_chunks .{ .total = 0, .late = 0, .lost = 0 };
            }
            const keyframe = &pb.packets[keyframe_index];
            break :keyframe_chunks .{
                .total = keyframe.num_chunks,
                .late = keyframe.num_late_chunks,
                .lost = keyframe.num_pending_chunks,
            };
        },
        .recent_chunks = chunks: {
            var total: u64 = 0;
            var late: u64 = 0;
            var lost: u64 = 0;
            for (&pb.packets) |*packet| {
                if (packet.seq == 0) continue;
                if (packet.seq > pb.head_seq) continue;
                total += packet.num_chunks;
                late += packet.num_late_chunks;
                lost += packet.num_pending_chunks;
            }
            break :chunks .{ .total = total, .late = late, .lost = lost };
        },
    };
}

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.packet_buffer);
const Allocator = std.mem.Allocator;
const Io = std.Io;

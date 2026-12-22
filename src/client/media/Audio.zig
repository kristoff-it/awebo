const Audio = @This();

const builtin = @import("builtin");
const options = @import("options");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const rnnoise = @import("Audio/rnnoise.zig");
const opus = @import("Audio/opus.zig");
const Core = @import("../Core.zig");
const RingBuffer = @import("../RingBuffer.zig").RingBuffer;
const PacketQueue = @import("PacketQueue.zig");
const MiniaudioInterface = @import("Audio/Miniaudio.zig");
const log = std.log.scoped(.audio);
const proto = @import("../../proto.zig");

/// Space for buffered packets. Must be a power of 2.
const buffer_len: usize = 32;
/// Number of packets that must be present in the buffer
/// before we start playing. Must be lower than `buffer_len`
const start_count = 5; // 5 packets @ 20ms = 100ms jitter
comptime {
    assert(std.math.isPowerOfTwo(buffer_len));
    assert(start_count < buffer_len);
}

pub const NoiseGate = enum(u8) {
    denoiser,
    threshold,

    pub fn format(ng: NoiseGate, w: *Io.Writer) !void {
        switch (ng) {
            .denoiser => try w.writeAll("Denoiser (default)"),
            .threshold => try w.writeALl("Activation Threshold (advanced)"),
        }
    }
};

pub const DeviceMuteState = enum(u32) {
    muted = 0,
    unmuted = 1,

    pub fn not(dms: DeviceMuteState) DeviceMuteState {
        return switch (dms) {
            .muted => .unmuted,
            .unmuted => .muted,
        };
    }
};

pub const CapturePermission = enum(u32) {
    unknown = 0,
    denied = 1,
    granted = 2,
    requesting = 3,
};

pub const SourceKind = enum(u32) { mono = 1, stereo = 2 };

/// Os interface
const OsInterface = if (options.dummy) DummyInterface else switch (builtin.target.os.tag) {
    // .macos => MacOsInterface,
    else => MiniaudioInterface,
};

pub const playback_rate: f64 = 48000.0;
pub const playback_channels: u32 = 2;

pub const capture_rate: f64 = 48000.0;
pub const capture_channels: u32 = 1;

/// Keyed by the device unique ID.
devices: std.StringArrayHashMapUnmanaged(Device),

capture_permission: CapturePermission,
/// Index of the selected input device in awebo.
/// Null means system default, the device might not be connected.
capture_selected: ?usize = null,
/// Index of the concrete input device used by default by the OS.
/// Null means that we haven't discovered this information yet.
capture_default: ?usize = null,
/// Volume from awebo user settings
capture_volume: f32 = 1.0,
capture_mute_state: DeviceMuteState = .unmuted,
capture_threshold: std.atomic.Value(f32) = .init(0.2),
capture_denoiser: *rnnoise.Denoiser,
capture_noise_gate: std.atomic.Value(NoiseGate) = .init(.denoiser),
capture_silence_count: u32 = 10,
capture_stream: Stream(f32, 1),
capture_encoder: *opus.Encoder,
/// 0 means we have not sent any sequence for this restart yet, thus we are muted.
capture_sequence: u32,
capture_restart: u32,
capture_packets: PacketQueue,
capture_client_id: proto.client.Id,

/// Same as input, but for the playback device
playback_selected: ?usize = null,
playback_default: ?usize = null,
playback_volume: f32 = 1.0,
playback_mute_state: DeviceMuteState = .unmuted,
playback_stream: Stream(f32, 2),
playback_decoder: *opus.Decoder,
playback_voice_processing: bool = false,

os: OsInterface,

pub const Device = struct {
    id: [:0]const u8,
    name: [:0]const u8,
    channels_in_count: u32,
    channels_out_count: u32,
    default_in: bool,
    default_out: bool,
    connected: bool,
    os: OsInterface.OsDevice,

    pub fn format(d: Device, w: *Io.Writer) !void {
        try w.print("AudioDevice(id: '{s}', name: '{s}', in: {}, out: {}, connected: {} os: {f})", .{
            d.id, d.name, d.channels_in_count, d.channels_out_count, d.connected, d.os,
        });
    }
};

/// This type is kept by Core.ActiveCall in a hashmap where
/// each entry represents a different caller.
/// Heap allocation ensures a stable pointer for the OS audio callback.
pub const Caller = struct {
    core: *Core,
    speaking_last_ns: u64,
    decoder: *opus.Decoder,
    packets: JitterBuffer,
    voice: Stream(f32, 1),
    os: OsInterface.OsCaller,

    pub fn create(gpa: Allocator, core: *Core) !*Caller {
        const caller = try gpa.create(Caller);
        log.debug("caller create = {*}", .{caller});
        caller.* = .{
            .core = core,
            .speaking_last_ns = 0,
            .decoder = try .create(),
            .packets = .init(),
            .voice = .init(.{try gpa.alloc(
                f32,
                std.math.ceilPowerOfTwoAssert(
                    usize,
                    opus.PACKET_SAMPLE_COUNT,
                ),
            )}),
            .os = undefined,
        };
        caller.os = .init(caller, &core.audio);
        return caller;
    }

    pub fn destroy(c: *Caller) void {
        log.debug("caller deinit", .{});
        c.os.deinit();
        const gpa = c.core.gpa;
        c.decoder.destroy();
        c.voice.deinit(gpa);
        gpa.destroy(c);
    }

    /// Called during normal call operation to detach a caller from the
    /// audio stream and eventually destroy it. This is necessary because
    /// the audio thread might still be accessing state of this caller and
    /// and immediate destroy would cause the audio thread to read garbage.
    ///
    /// Currently the final destroy invocation is handled by the audio thread,
    /// which is not optimal.
    ///
    /// Once the call is over, call `destroy` directly instead.
    pub fn detachAndDestroy(c: *Caller, audio: *Audio) void {
        c.os.detachAndDestroy(audio);
    }

    /// Called by the OS audio thread to get new audio data
    pub fn playbackSourceMonoFill(caller: *Caller, samples: [*]f32, frame_count: u32) callconv(.c) void {
        const voice_read = &caller.voice.channels[0];
        const available_count = voice_read.len();
        const s = samples[0..@min(frame_count, available_count)];
        voice_read.readFirstAssumeCount(s, s.len);

        var remaining = samples[s.len..frame_count];
        while (remaining.len != 0) {
            assert(voice_read.len() == 0); // invariant leveraged below
            switch (caller.packets.nextPacketBegin()) {
                .starting => {
                    @memset(remaining, 0);
                    return;
                },
                .playing => |playing| {
                    if (remaining.len >= opus.PACKET_SAMPLE_COUNT) {
                        const written = caller.decoder.decodeFloat(
                            playing.data,
                            remaining,
                            playing.fec,
                        ) catch |err| {
                            log.debug("error parsing opus data: {t}", .{err});
                            @memset(remaining, 0);
                            caller.packets.nextPacketCommit(playing);
                            return;
                        };
                        assert(written == opus.PACKET_SAMPLE_COUNT);
                        caller.packets.nextPacketCommit(playing);
                        remaining = remaining[opus.PACKET_SAMPLE_COUNT..];
                        continue;
                    } else {
                        assert(voice_read.data.len >= opus.PACKET_SAMPLE_COUNT);
                        const written = caller.decoder.decodeFloat(
                            playing.data,
                            voice_read.data,
                            playing.fec,
                        ) catch |err| {
                            log.debug("error parsing opus data: {t}", .{err});
                            @memset(remaining, 0);
                            caller.packets.nextPacketCommit(playing);
                            return;
                        };

                        caller.packets.nextPacketCommit(playing);
                        assert(written == opus.PACKET_SAMPLE_COUNT);
                        assert(written > remaining.len);
                        @memcpy(remaining, voice_read.data.ptr);
                        voice_read.write_index = opus.PACKET_SAMPLE_COUNT;
                        voice_read.read_index = remaining.len;
                        return;
                    }
                },
                .dred => |dred| {
                    // TODO: implement this :^)
                    // if (remaining.len >= opus.PACKET_SAMPLE_COUNT) {}
                    // assert(dred.info.available >= dred.distance * opus.PACKET_SAMPLE_COUNT);
                    // assert(dred.info.end < dred.distance * opus.PACKET_SAMPLE_COUNT);

                    log.debug("distance = {}", .{dred.distance_samples});
                    const written = caller.decoder.decodeDredFloat(
                        caller.packets.dred_state,
                        dred.distance_samples,
                        voice_read.data[0..opus.PACKET_SAMPLE_COUNT],
                    ) catch |err| blk: {
                        log.err("error decoding dred samples: {t}", .{err});
                        @memset(voice_read.data[0..opus.PACKET_SAMPLE_COUNT], 0);
                        break :blk opus.PACKET_SAMPLE_COUNT;
                    };

                    assert(written == opus.PACKET_SAMPLE_COUNT);
                    assert(written > remaining.len);
                    @memcpy(remaining, voice_read.data.ptr);
                    voice_read.write_index = opus.PACKET_SAMPLE_COUNT;
                    voice_read.read_index = remaining.len;
                    return;
                },
                .missing => {
                    if (remaining.len >= opus.PACKET_SAMPLE_COUNT) {
                        const written = caller.decoder.decodeMissing(remaining, false);
                        assert(written == opus.PACKET_SAMPLE_COUNT);
                        assert(written >= remaining.len);
                        remaining = remaining[opus.PACKET_SAMPLE_COUNT..];
                        continue;
                    } else {
                        const written = caller.decoder.decodeMissing(voice_read.data, false);
                        assert(written == opus.PACKET_SAMPLE_COUNT);
                        assert(written > remaining.len);
                        @memcpy(remaining, voice_read.data.ptr);
                        voice_read.write_index = opus.PACKET_SAMPLE_COUNT;
                        voice_read.read_index = remaining.len;
                        return;
                    }
                },
            }
            comptime unreachable;
        }
    }
};

/// Audio is initialized by the Core logic thread after the rest of core
/// has been initialized.
pub fn init(audio: *Audio, gpa: Allocator, capture_buf: []f32, playback_bufs: [2][]f32) void {
    assert(playback_bufs[0].len == playback_bufs[1].len);
    const capture_encoder = opus.Encoder.create() catch unreachable;
    const capture_denoiser = rnnoise.Denoiser.create() catch unreachable;
    const playback_decoder = opus.Decoder.create() catch unreachable;
    audio.* = .{
        .capture_permission = .unknown,
        .capture_encoder = capture_encoder,
        .capture_denoiser = capture_denoiser,
        .capture_stream = .init(.{capture_buf}),
        .capture_sequence = 0,
        .capture_restart = 1,
        .capture_packets = .empty,
        .capture_client_id = @fromBackingInt(0),
        .playback_stream = .init(playback_bufs),
        .playback_decoder = playback_decoder,
        .devices = .empty,
        .os = undefined,
    };
    audio.os = .init(audio);
    audio.capture_permission = audio.os.discoverCapturePermissionState();
    audio.os.discoverDevicesAndListen(audio);
    audio.capture_packets.prepareBuffers(
        gpa,
        proto.media.Voice.serializedLen(300),
    ) catch |err| switch (err) {
        error.OutOfMemory => oom(),
    };
}

pub fn deinit(audio: *Audio) void {
    if (builtin.mode != .debug) return;

    audio.os.deinit(audio);

    const core: *Core = @alignCast(@fieldParentPtr("audio", audio));
    for (audio.devices.values()) |dev| {
        core.gpa.free(dev.id);
        core.gpa.free(dev.name);
    }

    audio.devices.deinit(core.gpa);
    audio.capture_packets.deinit(core.gpa);
}

/// Should be called before committing to join a call.
/// If the return value is:
/// - unknown: the user is being shown an OS window to grant permission,
///            undo the action, the user is expected to retry once done.
/// - denied:  we can't start a call because we can't access the mic,
///            show the user a popup that tells them to grant permission.
/// - granted: proceed.
/// - requesting: the user has not yet dismissed the OS window that
///               requests to grant permission, show an appropriate
///               popup.
pub fn ensureCapturePermission(audio: *Audio) CapturePermission {
    switch (audio.capture_permission) {
        .unknown => {
            audio.capture_permission = .requesting;
            audio.os.requestCapturePermission(audio);
            return .unknown;
        },
        .denied => {
            // Let's query the OS again in case that the user has granted access manually.
            const new = audio.os.discoverCapturePermissionState();
            if (new == .granted) {
                audio.capture_permission = .granted;
            }
        },
        else => {},
    }

    return audio.capture_permission;
}

/// Returns if there was a state transition.
pub fn setCaptureMute(audio: *Audio, state: DeviceMuteState) error{Failed}!bool {
    if (audio.capture_mute_state == state) return false;
    try audio.os.setCaptureMute(state);
    audio.capture_mute_state = state;
    return true;
}

pub fn setDevices(audio: *Audio) void {
    const input = if (audio.capture_selected) |idx|
        &audio.devices.values()[idx]
    else
        null;

    const output = if (audio.playback_selected) |idx|
        &audio.devices.values()[idx]
    else
        null;
    audio.os.setDevices(input, output, audio.playback_voice_processing);
}

pub fn restart(audio: *Audio) void {
    audio.os.restart();
}

pub fn callBegin(
    audio: *Audio,
    self_client_id: proto.client.Id,
) void {
    assert(audio.capture_permission == .granted); // see ensureCapturePermission()
    log.debug("callBegin", .{});
    audio.capture_client_id = self_client_id;
    _ = audio.os.callBegin(audio);
}

pub fn callEnd(audio: *Audio) void {
    log.debug("callEnd", .{});
    audio.os.callEnd();
}

/// 'power' will be written to atomically by the audio thread
/// to report the power computation of the audio being captured
pub fn captureTestStart(audio: *Audio, power: *std.atomic.Value(f32)) void {
    assert(audio.capture_permission == .granted); // see ensureCapturePermission()
    log.debug("captureTestStart", .{});
    _ = audio.os.captureTestStart(power);
}

pub fn captureTestStop(audio: *Audio) void {
    log.debug("captureTestStop", .{});
    audio.os.captureTestStop();
}

/// Called by OS APIs to let us take audio data from the capture buffer.
pub fn capturePush(audio: *Audio, frames: [*]const f32, frame_count: u32) callconv(.c) void {
    const capture = &audio.capture_stream.channels[0];
    capture.writeSliceAssumeCapacity(frames[0..frame_count]);

    var pcm: [opus.PACKET_SAMPLE_COUNT]f32 = undefined;
    while (capture.len() >= opus.PACKET_SAMPLE_COUNT) {
        capture.readFirstAssumeCount(
            &pcm,
            opus.PACKET_SAMPLE_COUNT,
        );

        const noise_gate = audio.capture_noise_gate.load(.unordered);

        switch (noise_gate) {
            .denoiser => {
                // rnnoise wants float values to be centered around 32k,
                // so we perform the computation back and forth
                for (&pcm) |*s| {
                    s.* *= 32768;
                }
                _ = audio.capture_denoiser.processFrame(
                    pcm[0..rnnoise.FRAME_SIZE],
                    pcm[0..rnnoise.FRAME_SIZE],
                );
                _ = audio.capture_denoiser.processFrame(
                    pcm[rnnoise.FRAME_SIZE..],
                    pcm[rnnoise.FRAME_SIZE..],
                );
                for (&pcm) |*s| {
                    s.* /= 32768;
                }
            },
            .threshold => {
                const threshold = audio.capture_threshold.load(.unordered);
                const power = computePower(&pcm);

                if (power < threshold) {
                    audio.capture_silence_count += 1;
                } else {
                    audio.capture_silence_count = 0;
                }

                if (audio.capture_silence_count > 10) {
                    @memset(&pcm, 0);
                }
            },
        }

        var encoded_buf: [300]u8 = undefined;
        const encoded_len = audio.capture_encoder.encodeFloat(&pcm, &encoded_buf) catch |err| {
            log.err("opus encoder error: {t}", .{err});
            capture.read_index = 0;
            capture.write_index = 0;
        };
        if (encoded_len < 3) {
            if (audio.capture_sequence != 0) {
                audio.capture_sequence = 0;
                audio.capture_restart += 1;
            }
            continue;
        }

        {
            const packet_len = proto.media.Voice.serializedLen(encoded_len);
            const packet_buf = audio.capture_packets.beginWriteAssumeCapacity(.{
                .num_chunks = 1,
                .last_chunk_len = @intCast(packet_len),
            }) orelse {
                log.err("capture buffer is full, network thread is lagging behind!", .{});
                return;
            };
            defer audio.capture_packets.commitWrite();
            audio.capture_sequence += 1;
            proto.media.Voice.serialize(
                packet_buf,
                audio.capture_client_id,
                .voice,
                audio.capture_sequence,
                audio.capture_restart,
                encoded_buf[0..encoded_len],
            );
        }

        const core: *Core = @alignCast(@fieldParentPtr("audio", audio));
        core.outgoing_media_packet_ready.set(core.io);
    }
}

/// Called by the OS interface whenever a device is added, removed, or its
/// default status changes.  `raw_id` and `raw_name` are duped on first insert.
pub fn upsertDevice(audio: *Audio, device: *const Device) void {
    const core: *Core = @alignCast(@fieldParentPtr("audio", audio));
    var locked = Core.lockState(core);
    defer locked.unlock();

    const gop = audio.devices.getOrPut(core.gpa, device.id) catch oom();

    // log.debug("upserting {f}", .{device});

    if (!gop.found_existing) {
        const key = core.gpa.dupeSentinel(u8, device.id, 0) catch oom();
        gop.key_ptr.* = key;
        gop.value_ptr.* = device.*;

        // Dupe strings
        gop.value_ptr.id = key;
        gop.value_ptr.name = core.gpa.dupeSentinel(u8, device.name, 0) catch oom();
    } else {

        // Some audio devices can change name, for example in the case
        // of the system microphone that will gain or lose 'built-in' in
        // the name depending on wether the audio jack is connected to
        // headphones with an integrated microphone or not.
        const old_name = gop.value_ptr.name;
        const name = if (!std.mem.eql(u8, old_name, device.name)) blk: {
            core.gpa.free(old_name);
            break :blk core.gpa.dupeSentinel(u8, device.name, 0) catch oom();
        } else old_name;
        const id = gop.value_ptr.id;

        gop.value_ptr.* = device.*;

        gop.value_ptr.id = id;
        gop.value_ptr.name = name;
    }

    if (device.default_in) audio.capture_default = gop.index;
    if (device.default_out) audio.playback_default = gop.index;
}

const DummyInterface = struct {
    pub const OsCaller = struct {
        pub fn init(caller: *Caller, audio: *Audio) OsCaller {
            _ = caller;
            _ = audio;
            return .{};
        }

        pub fn deinit(dc: *OsCaller) void {
            _ = dc;
        }

        pub fn detachAndDestroy(dc: *OsCaller) void {
            _ = dc;
        }
    };

    pub fn init(_: *Audio) DummyInterface {
        return .{};
    }

    pub fn deinit(_: *DummyInterface, _: *Audio) void {}

    pub fn discoverDevicesAndListen(_: *DummyInterface, ac: *Audio) void {
        var buf: [256]u8 = undefined;
        for (0..5) |i| {
            const id = std.fmt.bufPrintSentinel(&buf, "ID DummyAudioDevice #{}", .{i}, 0) catch unreachable;
            ac.upsertDevice(&.{
                .id = id,
                .name = id[3..],
                .channels_in_count = 2,
                .channels_out_count = 2,
                .default_in = i == 0,
                .default_out = i == 0,
                .connected = i != 3,
                .os = .{},
            });
        }
    }

    pub fn discoverCapturePermissionState(_: *DummyInterface) CapturePermission {
        return .granted;
    }
    pub fn requestCapturePermission(_: *DummyInterface, _: *Audio) void {}
    pub fn setCaptureMute(_: *DummyInterface, _: DeviceMuteState) error{Failed}!void {}
    pub fn setDevices(_: *DummyInterface, _: ?*Device, _: ?*Device, _: bool) void {}
    pub fn callBegin(_: *DummyInterface, _: *Audio) void {}
    pub fn callEnd(_: *DummyInterface) void {}
    pub fn captureTestStart(_: *DummyInterface, _: *std.atomic.Value(f32)) void {}
    pub fn captureTestStop(_: *DummyInterface) void {}

    pub const OsDevice = struct {
        pub fn format(_: OsDevice, w: *Io.Writer) !void {
            try w.print("DummyDevice()", .{});
        }
    };
};

fn oom() noreturn {
    std.process.fatal("out of memory", .{});
}

fn Stream(SampleType: type, channels: u32) type {
    return struct {
        channels: [channels]RingBuffer(SampleType),

        // used to wake up the thread that writes to the network
        condition: Io.Condition = .init,
        mutex: Io.Mutex = .init,

        const Self = @This();

        pub fn init(buffers: [channels][]f32) Self {
            var self: Self = .{ .channels = undefined };
            for (0..channels) |idx| {
                self.channels[idx] = .init(buffers[idx]);
            }
            return self;
        }

        pub fn deinit(cb: *const Self, allocator: std.mem.Allocator) void {
            for (0..channels) |idx| {
                allocator.free(cb.channels[idx].data);
            }
        }

        pub fn writeBoth(cb: *Self, io: Io, data: []const f32) error{Canceled}!void {
            try cb.mutex.lock(io);
            defer {
                // cb.condition.signal(io);
                cb.mutex.unlock(io);
            }

            for (0..channels) |idx| {
                cb.channels[idx].writeSliceAssumeCapacity(data);
            }

            return;
        }
    };
}

test {
    _ = JitterBuffer;
}

/// Called by OS code to perform the power computation on samples
export fn aweboComputePower(power: *std.atomic.Value(f32), sample_buf: [*]const f32, sample_count: u32) void {
    const samples = sample_buf[0..sample_count];
    power.store(computePower(samples), .release);
}

pub fn computePower(samples: []const f32) f32 {
    var rms: f32 = 0;
    for (samples) |s| rms += s * s;
    rms /= @floatFromInt(samples.len);
    rms = std.math.sqrt(rms);
    const value = rms * 20;
    if (value > 1.0) return 1.0;
    return value;
}

const JitterBuffer = struct {
    /// Writer side
    stats: struct {
        start_time: Io.Timestamp = undefined,
        seq: u32 = 0,
        restart: u32 = 0,
    } = .{},

    /// Reader side
    state: enum {
        /// Waiting for the buffer to fill up for the first time
        /// or after a silence reset.
        starting,
        /// Playing audio normally
        playing,
        /// After we started playing, we emptied our buffer and
        /// are now waiting for the buffer to fill up again
        buffering,
    } = .starting,
    current_restart: u32 = 0,
    expected_next_seq: u32 = 0,
    last_buffer_len: u32 = start_count,
    max_deficit: u32 = 0,
    dred_state: *opus.DredState,
    dred_decoder: *opus.DredDecoder,
    dred_last_seq: u32 = 0,

    /// Shared
    packets: PlaybackPacketRing,

    pub fn init() JitterBuffer {
        return .{
            .dred_state = opus.DredState.create() catch @panic("oom"),
            .dred_decoder = opus.DredDecoder.create() catch @panic("oom"),
            .packets = .init,
        };
    }

    /// This function is meant to be called by the network thread.
    pub fn writePacket(jb: *JitterBuffer, io: Io, restart_id: u32, seq: u32, data: []const u8) void {
        if (jb.expected_next_seq == 0) {
            jb.current_restart = restart_id;
            jb.expected_next_seq = seq;
        }

        if (restart_id != jb.stats.restart) {
            jb.stats = .{
                .start_time = Io.Clock.real.now(io),
                .restart = restart_id,
                .seq = seq,
            };
            log.debug("stats: restart", .{});

            // On restart just write the packet and never process DRED.
            // We're starting from silence and there cannot be missing data.
            jb.packets.write(restart_id, seq, data) catch {
                log.warn("dropping audio packet, audio thread is too slow!", .{});
            };
        } else {
            const delta = jb.stats.start_time.addDuration(
                .fromMilliseconds(20 * (seq)),
            ).durationTo(Io.Clock.real.now(io)).toMilliseconds();

            if (delta < 0) {
                jb.stats.start_time = jb.stats.start_time.addDuration(.fromMilliseconds(delta));
            }

            // log.debug("stats: packet jitter = {}ms ({})", .{
            //     delta,
            //     seq,
            // });

            jb.packets.write(restart_id, seq, data) catch {
                log.warn("dropping audio packet, audio thread is too slow!", .{});
            };
        }
    }

    const NextPacket = union(enum) {
        /// When starting we should play silence.
        starting,

        /// Contains a compressed opus packet.
        /// If packet loss happened, this is the subsequent packet
        /// from the same restart and it contains FEC data.
        /// Use the Opus decoder with a matching fec setting.
        playing: Playing,

        /// Packet loss happened, this is a future packet
        /// from the same restart that you should get DRED
        /// samples from.
        dred: Dred,

        /// Packet is missing and there is no future packet
        /// available for DRED, play silence through Opus.
        missing,

        const Playing = struct {
            r: usize,
            data: []const u8,
            fec: bool,
        };

        const Dred = struct {
            // Distance in samples between the (missing) current packet
            // and the future packet we're using for DRED.
            // Guaranteed to be within the DRED window.
            distance_samples: u32,
            data: []const u8,
        };
    };

    /// This function is meant to be called by the audio thread.
    pub fn nextPacketBegin(jb: *JitterBuffer) NextPacket {
        const packet_slices = jb.packets.slices();
        switch (packet_slices.len()) {
            0 => if (jb.state == .playing) {
                jb.state = .buffering;
            },
            1...start_count - 1 => {},
            else => jb.state = .playing,
        }

        switch (jb.state) {
            .starting => return .starting,
            .buffering => {
                return .missing;
            },
            .playing => {},
        }

        assert(packet_slices.len() > 0); // invariant

        // {
        //     var idx: usize = 0;
        //     for (packet_slices.array()) |slice| for (slice) |n| {
        //         idx += 1;

        //         const next_meta = jb.packets.meta[n];
        //         log.debug("[{}] = {} -> (res {} seq {})", .{ idx, n, next_meta.restart, next_meta.seq });
        //     };
        //     log.debug("--- jb.expected_next_seq: {}", .{jb.expected_next_seq});
        // }

        var idx: usize = 0;
        for (packet_slices.array()) |slice| for (slice) |n| {
            idx += 1;

            // log.debug("idx = {}", .{idx});

            const next_meta = jb.packets.meta[n];
            if (next_meta.restart < jb.current_restart) {
                continue;
            }

            if (next_meta.restart > jb.current_restart) {
                jb.state = .starting;
                jb.expected_next_seq = 1;
                jb.current_restart = next_meta.restart;
                jb.dred_last_seq = 0;

                log.debug("after restart max deficit was {}", .{jb.max_deficit});
                jb.last_buffer_len = start_count;
                jb.max_deficit = 0;
                log.debug("restart & return .missing", .{});
                return .missing;
            }

            if (next_meta.seq < jb.expected_next_seq) {
                log.debug("expected {} found {}", .{ jb.expected_next_seq, next_meta });
                continue;
            }

            {
                const current_len: u32 = @intCast(packet_slices.len() - idx);
                // log.debug("reader: current len {} ({}) ({})", .{
                //     current_len,
                //     packet_slices.len(),
                //     idx,
                // });
                if (current_len > jb.last_buffer_len) {
                    jb.max_deficit = @max(jb.max_deficit, start_count -| jb.last_buffer_len);
                    // log.debug("new max_deficit = {}", .{jb.max_deficit});
                    jb.last_buffer_len = current_len;
                } else if (current_len < jb.last_buffer_len) {
                    jb.last_buffer_len = current_len;
                } else {
                    // if current_len == jb.last_buffer_len do nothing
                }
            }

            if (next_meta.seq == jb.expected_next_seq) {
                jb.expected_next_seq += 1;
                if (idx > 1) jb.packets.commitRead(packet_slices.read_index + idx - 1);
                return .{
                    .playing = .{
                        .data = jb.packets.data[n].slice(),
                        .r = packet_slices.read_index + idx,
                        .fec = false,
                    },
                };
            }

            const data = jb.packets.data[n].slice();
            const distance_packets = next_meta.seq - jb.expected_next_seq;
            const distance_samples = distance_packets * opus.PACKET_SAMPLE_COUNT;

            if (opus.FEC and distance_packets == 1) {
                jb.expected_next_seq += 1;
                if (idx > 1) jb.packets.commitRead(packet_slices.read_index + idx - 1);
                return .{
                    .playing = .{
                        .data = jb.packets.data[n].slice(),
                        .r = undefined,
                        .fec = true,
                    },
                };
            }

            // A late packet arrived but we already committed to a future DRED packet.
            // Continue until we find it.
            if (jb.dred_last_seq > next_meta.seq) {
                continue;
            }

            // This is the first time we're looking for a DRED packet
            // so we will need to analyze it fully.
            if (jb.dred_last_seq < next_meta.seq) {
                jb.dred_last_seq = next_meta.seq;
                if (jb.dred_decoder.parse(
                    jb.dred_state,
                    jb.packets.data[n].slice(),
                    48000,
                    // distance_packets + opus.PACKET_SAMPLE_COUNT,
                    // distance_packets,
                    .eager,
                )) |info| {
                    jb.packets.dred[n] = @intCast(info.available);
                } else |err| {
                    log.err("error parsing dred: {t}", .{err});
                }
            }

            assert(jb.expected_next_seq < next_meta.seq);
            assert(jb.dred_last_seq == next_meta.seq);

            const available = jb.packets.dred[n];
            const not_enough = available < distance_samples;
            if (not_enough) {
                log.debug(
                    "packet available for dred, but it has not enough data: needed = {} had = {}",
                    .{ distance_samples, available },
                );
                jb.expected_next_seq += 1;
                jb.packets.commitRead(packet_slices.read_index + idx - 1);
                log.debug("failed dred return .missing", .{});
                return .missing;
            }

            const next: NextPacket = .{
                .dred = .{
                    .distance_samples = distance_samples,
                    .data = data,
                },
            };

            jb.expected_next_seq += 1;
            // Here we cannot commit any read because we're looking
            // arbitarily far into the future.
            log.debug("return dred needed = {} available = {}", .{ distance_samples, available });
            return next;
        };

        // We looked through the full buffer and only found old data
        // which means we're back to buffering mode.
        log.debug("buffer underflow, return missing", .{});
        jb.packets.commitRead(packet_slices.read_index + idx);
        jb.expected_next_seq += 1;
        jb.state = .buffering;
        return .missing;
    }

    pub fn nextPacketCommit(jb: *JitterBuffer, playing: NextPacket.Playing) void {
        if (playing.fec) return;
        jb.packets.commitRead(playing.r);
    }

    const PlaybackPacketRing = struct {
        /// Index indirection for faster sorting by the audio thread.
        indexes: [buffer_len]RingIndex = undefined,

        /// SoA-style Packet representation
        meta: [buffer_len]struct { restart: u32, seq: u32 } = undefined,
        data: [buffer_len]Data = undefined,
        dred: [buffer_len]i32 = @splat(-1),

        /// This data structure operates similarly to a ring buffer.
        read_index: std.atomic.Value(usize) = .init(0),
        write_index: std.atomic.Value(usize) = .init(0),

        pub const Data = struct {
            buf: [1280]u8,
            len: usize,
            pub fn slice(self: *const @This()) []const u8 {
                return self.buf[0..self.len];
            }
        };

        // pub const DredPacket = struct {
        //     state: *opus.DredState,
        //     info: opus.DredInfo = undefined,
        // };

        pub const init: PlaybackPacketRing = .{};
        pub const RingIndex = std.math.IntFittingRange(0, buffer_len);

        pub fn write(pb: *PlaybackPacketRing, restart_id: u32, seq: u32, data: []const u8) !void {
            const w = pb.write_index.load(.acquire);
            const r = pb.read_index.load(.acquire);
            if (mask2(w + buffer_len) == r) return error.Full;

            pb.meta[mask(w)] = .{ .restart = restart_id, .seq = seq };
            pb.data[mask(w)].len = data.len;
            pb.dred[mask(w)] = -1;
            const buf: [*]u8 = &pb.data[mask(w)].buf;
            assert(data.len <= pb.data[mask(w)].buf.len);
            @memcpy(buf, data);

            pb.indexes[mask(w)] = @intCast(mask(w));
            pb.write_index.store(mask2(w + 1), .release);
        }

        pub const DredWrite = struct {
            state: *opus.DredState,
            info: *opus.DredInfo,
            w: usize,
        };

        // pub fn writeDredBegin(pb: *PlaybackPacketRing) !DredWrite {
        //     const w = pb.write_index.load(.acquire);
        //     const r = pb.read_index.load(.acquire);
        //     if (mask2(w + buffer_len) == r) return error.Full;

        //     const dred = &pb.dred[mask(w)];
        //     return .{
        //         .state = dred.state,
        //         .info = &dred.info,
        //         .w = w,
        //     };
        // }

        // pub fn writeDredCommit(
        //     pb: *PlaybackPacketRing,
        //     restart: u32,
        //     seq: u32,
        //     data: []const u8,
        //     dw: DredWrite,
        // ) !void {
        //     const w = dw.w;
        //     pb.meta[mask(w)] = .{ .restart = restart, .seq = seq };
        //     pb.data[mask(w)].len = data.len;
        //     const buf: [*]u8 = &pb.data[mask(w)].buf;
        //     assert(data.len <= pb.data[mask(w)].buf.len);
        //     @memcpy(buf, data);

        //     pb.indexes[mask(w)] = @intCast(mask(w));
        //     pb.write_index.store(mask2(w + 1), .release);
        // }

        pub const Slices = struct {
            read_index: usize,
            first: []RingIndex,
            second: []RingIndex,

            pub fn len(s: *const Slices) usize {
                return s.first.len + s.second.len;
            }

            /// Convenience method for iterating over both slices more easily.
            pub fn array(s: *const Slices) [2][]RingIndex {
                return .{ s.first, s.second };
            }
        };

        /// Returns two slices that contain written data.
        /// The first slice contains older data.
        pub fn slices(pb: *PlaybackPacketRing) Slices {
            const w = pb.write_index.load(.acquire);
            const r = pb.read_index.load(.acquire);
            const l = len(w, r);

            const slice1_start = mask(r);
            const slice1_end = @min(buffer_len, slice1_start + l);

            const slice1 = pb.indexes[slice1_start..slice1_end];
            std.sort.pdq(RingIndex, slice1, pb, lessThan);

            const slice2 = pb.indexes[0 .. l - slice1.len];
            std.sort.pdq(RingIndex, slice2, pb, lessThan);

            return .{
                .read_index = r,
                .first = slice1,
                .second = slice2,
            };
        }

        pub fn commitRead(pb: *PlaybackPacketRing, new_read_index: usize) void {
            pb.read_index.store(mask2(new_read_index), .release);
        }

        fn mask(index: usize) usize {
            return index % buffer_len;
        }

        fn mask2(index: usize) usize {
            return index % (2 * buffer_len);
        }

        pub fn len(w: usize, r: usize) usize {
            const wrap_offset = 2 * buffer_len * @intFromBool(w < r);
            const adjusted_write_index = w + wrap_offset;
            return adjusted_write_index - r;
        }

        pub fn lessThan(pb: *const PlaybackPacketRing, lhs_idx: RingIndex, rhs_idx: RingIndex) bool {
            const lhs = pb.meta[lhs_idx];
            const rhs = pb.meta[rhs_idx];
            return if (lhs.restart == rhs.restart)
                lhs.seq < rhs.seq
            else
                lhs.restart < rhs.restart;
        }
    };
};

pub const CallJoinLeaveRing = struct {
    requests: [buffer_len]Request = undefined,

    /// This data structure operates similarly to a ring buffer.
    read_index: std.atomic.Value(usize) = .init(0),
    write_index: std.atomic.Value(usize) = .init(0),

    pub const Request = struct {
        caller: *Caller,
        action: enum { join, leave },
    };

    pub const empty: CallJoinLeaveRing = .{};
    pub const RingIndex = std.math.IntFittingRange(0, buffer_len);

    pub fn write(pb: *CallJoinLeaveRing, request: Request) !void {
        const w = pb.write_index.load(.acquire);
        const r = pb.read_index.load(.acquire);
        if (mask2(w + buffer_len) == r) return error.Full;
        pb.requests[mask(w)] = request;
        pb.write_index.store(mask2(w + 1), .release);
    }

    pub const DredWrite = struct {
        state: *opus.DredState,
        info: *opus.DredInfo,
        w: usize,
    };

    pub const Slices = struct {
        read_index: usize,
        first: []Request,
        second: []Request,

        pub fn len(s: *const Slices) usize {
            return s.first.len + s.second.len;
        }

        /// Convenience method for iterating over both slices more easily.
        pub fn array(s: *const Slices) [2][]Request {
            return .{ s.first, s.second };
        }
    };

    /// Returns two slices that contain written data.
    /// The first slice contains older data.
    pub fn slices(pb: *CallJoinLeaveRing) Slices {
        const w = pb.write_index.load(.acquire);
        const r = pb.read_index.load(.acquire);
        const l = len(w, r);

        const slice1_start = mask(r);
        const slice1_end = @min(buffer_len, slice1_start + l);

        const slice1 = pb.requests[slice1_start..slice1_end];
        const slice2 = pb.requests[0 .. l - slice1.len];

        return .{
            .read_index = r,
            .first = slice1,
            .second = slice2,
        };
    }

    pub fn commitRead(pb: *CallJoinLeaveRing, new_read_index: usize) void {
        pb.read_index.store(mask2(new_read_index), .release);
    }

    fn mask(index: usize) usize {
        return index % buffer_len;
    }

    fn mask2(index: usize) usize {
        return index % (2 * buffer_len);
    }

    pub fn len(w: usize, r: usize) usize {
        const wrap_offset = 2 * buffer_len * @intFromBool(w < r);
        const adjusted_write_index = w + wrap_offset;
        return adjusted_write_index - r;
    }
};

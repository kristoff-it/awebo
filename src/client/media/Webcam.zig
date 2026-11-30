const WebcamCapture = @This();

const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const awebo = @import("../../awebo.zig");
const Core = @import("../Core.zig");
const ScreenCapture = @import("Screen.zig");
const PacketRing = @import("packet_ring.zig").PacketRing;
const MacOsInterface = @import("Webcam/MacOs.zig");
const LinuxInterface = @import("Webcam/Linux.zig");
const log = std.log.scoped(.webcam_capture);

/// The unique id of the device currently selected.
/// Null means system default.
/// The device might not be connected.
selected: ?[:0]const u8 = null,

/// Keyed by the device unique ID.
devices: std.StringArrayHashMapUnmanaged(Device) = .empty,

/// While capturing, this value is atomically replaced with a new frame by
/// the OS. Should be processed by the UI to show a preview of the current
/// stream, if desireable. The application can ignore this value, in which
/// case the OS is expected to clean it up but, if used, the client is
/// expected to:
/// 1. call frameSwap() to swap the value with null
/// 2. if it got a new frame, quickly copy pixel data out and call deinit.
new_frame: std.atomic.Value(?*Frame) = .init(null),

/// True when we should be sending packets over the network.
send: std.atomic.Value(bool) = .init(false),
packets: PacketRing(ScreenCapture.Packet, 8) = .empty,
sequence: u32 = 0,

/// Os interface
os: switch (builtin.target.os.tag) {
    .macos => MacOsInterface,
    .linux => LinuxInterface,
    else => *DummyInterface,
},

pub const Frame = switch (builtin.target.os.tag) {
    .macos => MacOsInterface.MacOsFrame,
    .linux => LinuxInterface.LinuxFrame,
    else => DummyInterface.DummyFrame,
};

pub const Device = struct {
    id: [:0]const u8,
    name: [:0]const u8,
    connected: bool,
    os: OsDevice,
};

pub const OsDevice = switch (builtin.target.os.tag) {
    .macos => extern struct {},
    .linux => LinuxInterface.Webcam,
    else => void,
};

/// Must call start() next to subscribe to device update notifications.
/// WebcamCapture must be kept stored in Core as it uses fieldParentPtr to access it.
pub fn init(wc: *WebcamCapture) void {
    wc.* = .{ .os = undefined };
    wc.os.init();

    const core: *Core = @alignCast(@fieldParentPtr("webcam_capture", wc));
    for (&wc.packets.buffer) |*packet| {
        packet.data = std.ArrayList(u8).initCapacity(core.gpa, 200_000) catch @panic("oom");
    }
}

pub fn deinit(wc: *WebcamCapture) void {
    if (builtin.mode != .debug) return;

    // Must be done first to ensure objc stops messing with our data
    wc.os.deinit();

    const core: *Core = @alignCast(@fieldParentPtr("webcam_capture", wc));
    for (wc.devices.values()) |cam| {
        core.gpa.free(cam.id);
        core.gpa.free(cam.name);
    }

    for (&wc.packets.buffer) |*packet| {
        packet.data.deinit(core.gpa);
    }

    wc.devices.deinit(core.gpa);
}

pub fn discoverDevicesAndListen(wc: *WebcamCapture) void {
    wc.os.discoverDevicesAndListen() catch {
        @panic("error while discovering webcams");
    };
}

pub fn startCapture(wc: *WebcamCapture) !awebo.protocol.media.Format {
    const device = if (wc.selected) |s| wc.devices.getPtr(s) else null;
    try wc.os.startCapture(device, 1920, 1080, 30);
    return .{
        .config = .{ .fps = 30, .width = 1920, .height = 1080 },
        .codec = .h264,
    };
}

pub fn stopCapture(wc: *WebcamCapture) void {
    wc.os.stopCapture();
}

pub fn framePull(sc: *WebcamCapture) ?*Frame {
    return sc.frameSwap(null);
}

pub fn framePushC(sc: *WebcamCapture, new: ?*Frame) callconv(.c) void {
    sc.framePush(new);
}

pub fn framePush(sc: *WebcamCapture, new: ?*Frame) void {
    if (sc.frameSwap(new)) |old| old.release();
}

fn frameSwap(sc: *WebcamCapture, new: ?*Frame) ?*Frame {
    return sc.new_frame.swap(new, .acq_rel);
}

/// C-ABI compatible wrapper around 'upsertDevice' for C libraries.
/// Requires OsDevice to be C-compatible.
pub fn upsertDeviceC(
    wc: *WebcamCapture,
    raw_id: [*:0]const u8,
    raw_name: [*:0]const u8,
    connected: bool,
    os: OsDevice,
) callconv(.c) void {
    upsertDevice(wc, std.mem.span(raw_id), std.mem.span(raw_name), connected, os);
}

/// Called by OS implementations to update the device list.
/// Uses fieldParentPtr to lock *Core while modifying the data.
/// `id` and `name` will be duped when inserting the device for the first time.
pub fn upsertDevice(
    wc: *WebcamCapture,
    id: []const u8,
    name: []const u8,
    connected: bool,
    os: OsDevice,
) void {
    const core: *Core = @alignCast(@fieldParentPtr("webcam_capture", wc));
    var locked = Core.lockState(core);
    defer locked.unlock();

    const gop = wc.devices.getOrPut(core.gpa, id) catch oom();

    log.debug("upserting Webcam(id: '{s}', name: '{s}', active: {})", .{ id, name, connected });

    if (!gop.found_existing) {
        const key = core.gpa.dupeSentinel(u8, id, 0) catch oom();
        gop.key_ptr.* = key;
        gop.value_ptr.* = .{
            .id = key,
            .name = core.gpa.dupeSentinel(u8, name, 0) catch oom(),
            .connected = connected,
            .os = os,
        };
    } else {
        gop.value_ptr.connected = connected;
        gop.value_ptr.os = os;
    }
}

const DummyInterface = opaque {
    pub const DummyFrame = ScreenCapture.DummyInterface.DummyFrame;

    pub fn init() *DummyInterface {
        return undefined;
    }

    pub fn deinit(mi: *DummyInterface) void {
        _ = mi;
    }

    pub fn discoverDevicesAndListen(mi: *DummyInterface, io: Io, wc: *WebcamCapture) void {
        _ = io;
        _ = mi;
        var buf: [256]u8 = undefined;
        for (0..5) |i| {
            const id = std.fmt.bufPrintSentinel(&buf, "ID Dummy Device #{}", .{i}, 0) catch unreachable;
            wc.upsertDevice(id.ptr, id[3..].ptr, true, {});
        }
    }

    pub fn startCapture(mi: *DummyInterface, id: ?[*:0]const u8, width: i32, height: i32, fps: i32) bool {
        _ = mi;
        _ = id;
        _ = width;
        _ = height;
        _ = fps;
        return false;
    }

    pub fn stopCapture(mi: *DummyInterface) void {
        _ = mi;
    }
};

fn oom() noreturn {
    std.process.fatal("out of memory", .{});
}

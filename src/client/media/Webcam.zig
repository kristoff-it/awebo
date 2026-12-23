const WebcamCapture = @This();

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Io = std.Io;
const proto = @import("../../proto.zig");
const Core = @import("../Core.zig");
const PacketQueue = @import("PacketQueue.zig");
const MacOsInterface = @import("Webcam/MacOs.zig");
const LinuxInterface = @import("Webcam/Linux.zig");
const video = @import("video.zig");
const log = std.log.scoped(.webcam_capture);

/// The unique id of the device currently selected.
/// `null` means system default.
/// The device might not be connected.
selected: ?[:0]const u8,

/// Keyed by the device unique ID.
devices: std.StringArrayHashMapUnmanaged(Device),

vc: video.Capture,

/// Os interface
os: switch (builtin.target.os.tag) {
    .macos => @import("Webcam/MacOs.zig"),
    .linux => @import("Webcam/Linux.zig"),
    else => DummyInterface,
},

pub const Device = struct {
    id: [:0]const u8,
    name: [:0]const u8,
    connected: bool,
};

/// Must call start() next to subscribe to device update notifications.
/// WebcamCapture must be kept stored in Core as it uses fieldParentPtr to access it.
pub fn init(wc: *WebcamCapture, core: *Core) void {
    wc.* = .{
        .selected = null,
        .devices = .empty,
        .vc = .init(.camera, core),
        .os = undefined,
    };
    wc.os.init(core, wc);

    wc.vc.packets.prepareBuffers(core.gpa, 200_000) catch |err| switch (err) {
        error.OutOfMemory => @panic("oom"),
    };
}

pub fn deinit(wc: *WebcamCapture, core: *Core) void {
    const gpa = core.gpa;
    // Must be done first to ensure objc stops messing with our data
    wc.os.deinit(core);
    wc.vc.deinit(gpa);
    for (wc.devices.values()) |cam| {
        gpa.free(cam.id);
        gpa.free(cam.name);
    }
    wc.devices.deinit(gpa);
}

pub fn discoverDevicesAndListen(wc: *WebcamCapture, core: *Core) void {
    wc.os.discoverDevicesAndListen(core, wc) catch {
        @panic("error while discovering webcams");
    };
}

pub fn startCapture(
    wc: *WebcamCapture,
    core: *Core,
) (Allocator.Error || Io.ConcurrentError || error{EncoderInitFail})!struct {
    format: proto.media.Format,
    extradata: []const u8,
} {
    const device = if (wc.selected) |s| wc.devices.getPtr(s) else null;
    const config: proto.media.Config = .{ .fps = 30, .width = 1280, .height = 720 };
    const codec_config = try wc.vc.start(config);
    try wc.os.startCapture(core, device, &wc.vc);
    return .{
        .format = .{ .config = config, .codec = codec_config.codec },
        .extradata = codec_config.extradata,
    };
}

pub fn stopCapture(wc: *WebcamCapture, core: *Core) void {
    std.log.debug("stop webcam capture requested", .{});
    wc.os.stopCapture(core, &wc.vc);
    wc.vc.stop();
    std.log.debug("webcam capture canceled", .{});
}

/// Called by OS implementations to update the device list.
/// Uses fieldParentPtr to lock *Core while modifying the data.
/// `id` and `name` will be duped when inserting the device for the first time.
pub fn upsertDevice(
    wc: *WebcamCapture,
    id: []const u8,
    name: []const u8,
    connected: bool,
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
        };
    } else {
        gop.value_ptr.connected = connected;
    }
}

const DummyInterface = opaque {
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

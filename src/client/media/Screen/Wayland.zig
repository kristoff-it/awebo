const Interface = @This();

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wl_ext = wayland.client.ext;
const Allocator = std.mem.Allocator;
const video = @import("../video.zig");
const Core = @import("../../Core.zig");
const log = std.log.scoped(.wayland_screen_capture);

pub const supports_os_picker = false;

/// This mutex protects this entire struct. All reading or writing
/// must be done while holding the lock. Upon registering with Wayland,
/// a separate thread will receive events that will modify 'outputs' and
/// related fields.
mutex: Io.Mutex = .init,

core: *Core,
arena: std.heap.ArenaAllocator,
event_loop: Io.Future(error{Canceled}!void) = undefined,
capture_session_loop: Io.Future(CaptureSessionError!void) = undefined,

// Singleton interfaces.
display: *wl.Display,
wl_shm: ?*wl.Shm = null,
ext_image_copy_capture_manager: ?*wl_ext.ImageCopyCaptureManagerV1 = null,
ext_output_image_capture_source_manager: ?*wl_ext.OutputImageCaptureSourceManagerV1 = null,

/// Each `wl_output` is bound from the registry and stored here.
outputs: std.array_hash_map.Auto(*wl.Output, struct {
    done: bool,
    /// arena-allocated string
    name: ?[]const u8,
    /// arena-allocated string
    description: ?[]const u8,
    size: [2]u32,
}) = .empty,

/// Incremented when we bind an output and add it to `outputs`; decremented once we finish
/// learning properties of that output. So once this drops to 0, we have learnt about all
/// outputs.
pending_outputs: u32 = 0,

shm_formats: std.ArrayList(wl.Shm.Format) = .empty,
shm_formats_done: Io.Event = .unset,

buf_width: u32 = 0,
buf_height: u32 = 0,

frame_ready: Io.Event = .unset,
frames: [3]WaylandFrame = undefined,

pub const WaylandFrame = struct {
    wl_buffer: *wl.Buffer,
    wl_buffer_bytes: [*]u8,
};

pub fn init(i: *Interface, core: *Core) void {
    i.* = .{
        .core = core,
        .arena = .init(core.gpa),
        .display = wl.Display.connect(null) catch @panic("could not connect to wayland display"),
    };
    i.event_loop = core.io.concurrent(eventLoop, .{i}) catch @panic("oom");
}

pub fn deinit(i: *Interface, core: *Core) void {
    assert(core == i.core);
    i.event_loop.cancel(core.io) catch {};
    i.display.disconnect();
    i.outputs.deinit(core.gpa);
    i.shm_formats.deinit(core.gpa);
    i.arena.deinit();
}

fn eventLoop(i: *Interface) Io.Cancelable!void {
    const registry = i.display.getRegistry() catch @panic("unable to get wayland registry");
    registry.setListener(*Interface, registryListener, i);

    if (i.display.roundtrip() != .SUCCESS) @panic("roundtrip");
    // TODO: state transition to let core know we can now start capture

    const display_fd = i.display.getFd();

    var logged_outputs: bool = false;
    while (true) {
        // Instead of the higher-level `wl_display_dispatch` API (`i.display.dispatch()`), we use a
        // slightly more complex interface to manually dispatch events, flush requests, and wait for
        // events. The benefit of this is that because we get to write the fd polling logic, we're
        // able to integrate it with cancelation.
        while (!i.display.prepareRead()) {
            switch (i.display.dispatchPending()) {
                .SUCCESS => {},
                else => |e| {
                    log.err("wayland event dispatch failed: {t}", .{e});
                    return;
                },
            }
        }
        switch (i.display.flush()) {
            .SUCCESS => {},
            else => |e| {
                log.err("wayland request flush failed: {t}", .{e});
                return;
            },
        }

        // TODO: we want to do a cancelable `poll` without actually reading any bytes, but `std.Io`
        // doesn't currently have a way to do that, so for now let's just poll with a timeout as a
        // brute-force way of picking up on cancelations. There actually is a higher-level function
        // `wl_display_dispatch_timeout` which can do this for us, but zig-wayland doesn't appear to
        // emit a binding for it (but doing this ourselves is probably a better approach anyway).
        var pollfds: [1]std.posix.pollfd = .{.{
            .fd = display_fd,
            .events = std.posix.POLL.IN,
        }};
        const poll_result = std.posix.poll(&pollfds, 300) catch |err| switch (err) {
            error.NetworkDown, error.SystemResources, error.Unexpected => |e| {
                log.err("wayland fd poll failed: {t}", .{e});
                return;
            },
        };
        switch (poll_result) {
            0 => i.display.cancelRead(), // timeout
            1 => switch (i.display.readEvents()) {
                .SUCCESS => {},
                else => |e| {
                    log.err("wayland event read failed: {t}", .{e});
                    return;
                },
            },
            else => unreachable, // we only passed one fd
        }
        try i.core.io.checkCancel();

        if (!logged_outputs and i.pending_outputs == 0) {
            logged_outputs = true;
            for (i.outputs.values(), 0..) |info, idx| {
                log.debug("wl_output [{d}] {s} ({s})", .{
                    idx,
                    info.name orelse "(no name)",
                    info.description orelse info.name orelse "(no desc)",
                });
            }
        }
    }
}

pub fn startCapture(
    i: *Interface,
    core: *Core,
    vc: *video.Capture,
    display_index: usize,
) Io.ConcurrentError!void {
    assert(core == i.core);
    i.capture_session_loop = try i.core.io.concurrent(captureSessionLoop, .{ i, vc, display_index });
}

pub const CaptureSessionError = error{
    NameTooLong,
    OutOfMemory,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    SystemOutdated,
    Unexpected,
    AccessDenied,
    PermissionDenied,
    LockedMemoryLimitExceeded,
    MemoryMappingNotSupported,
    MappingAlreadyExists,
    Canceled,
};

fn captureSessionLoop(
    i: *Interface,
    vc: *video.Capture,
    display_idx: usize,
) CaptureSessionError!void {
    const io = i.core.io;
    const gpa = i.core.gpa;

    const config = vc.active.?.format.config;

    i.shm_formats.clearRetainingCapacity();
    i.shm_formats_done.reset();

    log.debug("started capture session", .{});
    const wl_shm = i.wl_shm orelse {
        @panic("wl_shm unavailable");
    };

    const ext_image_copy_capture_manager = i.ext_image_copy_capture_manager orelse {
        @panic("ext_image_copy_capture_manager unavailable");
    };

    const ext_output_image_capture_source_manager = i.ext_output_image_capture_source_manager orelse {
        @panic("ext_output_image_capture_source_manager unavailable");
    };

    const output = if (display_idx < i.outputs.count())
        i.outputs.keys()[display_idx]
    else
        @panic("display idx > i.outputs.count");

    // This "opaque image capture source" is a thing that produces frames (in this case from the given output):
    const capture_source = ext_output_image_capture_source_manager.createSource(output) catch @panic("wayland");
    defer capture_source.destroy();

    // This "image copy capture session" consumes those opaque frames and allows us to write them into a "buffer":
    const capture_session = ext_image_copy_capture_manager.createSession(capture_source, .{ .paint_cursors = true }) catch @panic("wayland");
    defer capture_session.destroy();

    // Before we can make the buffer, we need to learn a) how big the buffer should be, and b) what
    // pixel format it needs. The copy capture session sends us events to signal this.
    capture_session.setListener(*Interface, copyCaptureSessionListener, i);

    log.debug("waiting for shm_formats_done...", .{});
    if (i.display.flush() != .SUCCESS) @panic("flush failed");
    try i.shm_formats_done.wait(io);

    for (i.shm_formats.items) |shm_format| {
        log.debug("supported pix_fmt {t}", .{shm_format});
    }

    // We've been given a list of allowed shared memory formats. I'm pretty sure everything should
    // support either `.argb8888` or `.xrgb8888`. Note that those are written from least-significant
    // bit to most-significant bit of a little-endian u32, so in terms of *byte* order, they're
    // actually BGRA and BGRx respectively.
    const shm_format: wl.Shm.Format, const shm_rgb_layout: video.Image.InMemory.Rgb.Layout, const bytes_per_pixel: u8 = for (i.shm_formats.items) |shm_format| {
        break switch (shm_format) {
            else => continue,
            .argb8888 => .{ shm_format, .bgra8888, 4 },
            .xrgb8888 => .{ shm_format, .bgrx8888, 4 },
            .abgr8888 => .{ shm_format, .rgba8888, 4 },
            .xbgr8888 => .{ shm_format, .rgbx8888, 4 },
            .rgba8888 => .{ shm_format, .abgr8888, 4 },
            .rgbx8888 => .{ shm_format, .xbgr8888, 4 },
            .bgra8888 => .{ shm_format, .argb8888, 4 },
            .bgrx8888 => .{ shm_format, .xrgb8888, 4 },
            .rgb888 => .{ shm_format, .bgr888, 3 },
            .bgr888 => .{ shm_format, .rgb888, 3 },
        };
    } else @panic("pixel format not supported");

    // Although technically unspecified, the captured image almost always uses sRGB. In the future
    // we may be able to use the xx-image-capture-color-management-v1 protocol (if it's available)
    // to reliably determine the color space, but that extension is way too new right now.
    const shm_rgb_color: video.ColorRepr.Rgb = .srgb;

    // Either way, this is the number of bytes we need:
    const buf_size = i.buf_width * i.buf_height * bytes_per_pixel * 3;

    // We need to create a shared memory fd (memfd) to hold the data:
    const fd = try std.posix.memfd_create("awebo-wayland-screencap", 0);
    if (std.posix.errno(std.posix.system.ftruncate(fd, buf_size)) != .SUCCESS) {
        @panic("failed to set memfd size");
    }

    // We want to mmap it, so that we can read the data:
    const buf_mapped = try std.posix.mmap(
        null,
        buf_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );
    defer std.posix.munmap(buf_mapped);

    // Now we can actually make the corresponding Wayland objects. We make a "shared memory pool"
    // from the memfd, and then a "buffer" from that.
    const shm_pool = try wl_shm.createPool(fd, @intCast(buf_size));
    defer shm_pool.destroy();
    const shm_buf1 = try shm_pool.createBuffer(
        0,
        @intCast(i.buf_width),
        @intCast(i.buf_height),
        @intCast(i.buf_width * bytes_per_pixel), // stride
        shm_format,
    );
    defer shm_buf1.destroy();

    const shm_buf2 = try shm_pool.createBuffer(
        @intCast(@divExact(buf_size, 3)),
        @intCast(i.buf_width),
        @intCast(i.buf_height),
        @intCast(i.buf_width * bytes_per_pixel), // stride
        shm_format,
    );
    defer shm_buf2.destroy();

    const shm_buf3 = try shm_pool.createBuffer(
        @intCast(@divExact(buf_size, 3) * 2),
        @intCast(i.buf_width),
        @intCast(i.buf_height),
        @intCast(i.buf_width * bytes_per_pixel), // stride
        shm_format,
    );
    defer shm_buf3.destroy();

    var scaler: video.FfmpegScaler = try .init(.{
        .src_width = i.buf_width,
        .src_height = i.buf_height,
        .dst_width = config.width,
        .dst_height = config.height,
        .dst_format = .nv12_bt709f,
    });
    defer scaler.deinit();

    const nv12_buf_len = scaler.destBufferSize();
    const nv12_bufs = try gpa.alloc(u8, 3 * nv12_buf_len);
    defer gpa.free(nv12_bufs);

    const nv12_slices: [3][]u8 = .{
        nv12_bufs[0 * nv12_buf_len ..][0..nv12_buf_len],
        nv12_bufs[1 * nv12_buf_len ..][0..nv12_buf_len],
        nv12_bufs[2 * nv12_buf_len ..][0..nv12_buf_len],
    };

    i.frames = .{
        .{
            .wl_buffer = shm_buf1,
            .wl_buffer_bytes = buf_mapped.ptr,
        },
        .{
            .wl_buffer = shm_buf2,
            .wl_buffer_bytes = buf_mapped[@divExact(buf_size, 3)..].ptr,
        },
        .{
            .wl_buffer = shm_buf3,
            .wl_buffer_bytes = buf_mapped[@divExact(buf_size, 3) * 2 ..].ptr,
        },
    };

    defer vc.waitToFreeFrames(io);

    // Now we're ready to start actually capturing frames! We'll use sleeps to limit the FPS. This
    // definitely isn't a great way of doing it, but for screen sharing it's... probably fine.
    const start_time: std.Io.Timestamp = .now(io, .awake);

    var wip_frame_index: video.Capture.FrameIndex = .none;
    var wip_capture_frame: ?*wl_ext.ImageCopyCaptureFrameV1 = null;
    defer if (wip_capture_frame) |frame| frame.destroy();

    var frame_index: usize = 1;
    while (true) : (frame_index += 1) {
        if (wip_frame_index == .none) {
            wip_frame_index = vc.writableFrame();

            const frame = try capture_session.createFrame();
            wip_capture_frame = frame;
            frame.attachBuffer(i.frames[@backingInt(wip_frame_index)].wl_buffer);
            frame.damageBuffer(0, 0, @intCast(i.buf_width), @intCast(i.buf_height));
            frame.setListener(*Interface, copyCaptureFrameListener, i);

            // This flag will be set by `copyCaptureFrameListener` once we're able to read the frame
            // from our buffer. Reset it to `false` now so we can poll it in a moment.
            i.frame_ready.reset();

            frame.capture();
        }

        // Wait for the flag before attempting again to capture a new frame.
        // The main work will be done directly by the capture frame listener,
        // this wait is performed exclusively to avoid errors then the system
        // lags and capturing a frame takes too long. Without waiting, we might
        // end up asking for a new capture before the last one is done, which
        // might cause errors (not sure if that would result in a wayland protocol
        // error or some other kind of malfunction).
        if (i.display.flush() != .SUCCESS) @panic("flush failed");

        const now: Io.Timestamp = .now(io, .awake);

        const next_frame_index = (@as(u96, @intCast(start_time.durationTo(now).toNanoseconds())) * config.fps / std.time.ns_per_s) + 1;
        if (next_frame_index > frame_index) {
            log.warn("screen capture running behind, dropping {d} frames", .{next_frame_index - frame_index});
            frame_index = @intCast(next_frame_index);
        }

        const delta_from_start_ms: u64 = frame_index * std.time.ms_per_s / config.fps;
        const capture_at = start_time.addDuration(.fromMilliseconds(@intCast(delta_from_start_ms)));
        try std.Io.Timeout.sleep(.{ .deadline = capture_at.withClock(.awake) }, io);

        if (false) log.debug("capture frame @ {d}!", .{delta_from_start_ms});

        if (i.frame_ready.isSet()) {
            const src_image: video.Image = .{ .in_memory = .{ .rgb = .{
                .layout = shm_rgb_layout,
                .pixels = i.frames[@backingInt(wip_frame_index)].wl_buffer_bytes,
                .stride = i.buf_width * bytes_per_pixel,
                .color = shm_rgb_color,
            } } };

            const dst_image = scaler.frame(src_image, nv12_slices[@backingInt(wip_frame_index)]) catch |err| switch (err) {
                error.ScaleFail => @panic("image scaling failed"),
            };
            vc.frames[@backingInt(wip_frame_index)] = dst_image;
            vc.newFrame(wip_frame_index);

            wip_capture_frame.?.destroy();
            wip_capture_frame = null;
            wip_frame_index = .none;
        }

        vc.encodeFrame(delta_from_start_ms);
    }
}

pub fn stopCapture(i: *Interface, core: *Core, vc: *video.Capture) void {
    _ = vc;
    assert(core == i.core);
    i.capture_session_loop.cancel(core.io) catch {};
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, i: *Interface) void {
    i.mutex.lock(i.core.io) catch |err| switch (err) {
        error.Canceled => return,
    };
    defer i.mutex.unlock(i.core.io);

    switch (event) {
        .global => |global| if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name).compare(.eq)) {
            const output = registry.bind(global.name, wl.Output, 4) catch |err| {
                std.debug.panic("error binding: {s}", .{@errorName(err)});
            };
            i.outputs.putNoClobber(i.core.gpa, output, .{
                .done = false,
                .name = null,
                .description = null,
                .size = .{ 0, 0 },
            }) catch @panic("oom");
            i.pending_outputs += 1;
            output.setListener(*Interface, outputListener, i);
        } else if (std.mem.orderZ(u8, global.interface, wl.Shm.interface.name).compare(.eq)) {
            i.wl_shm = registry.bind(global.name, wl.Shm, 2) catch |err| {
                std.debug.panic("error binding: {s}", .{@errorName(err)});
            };
        } else if (std.mem.orderZ(u8, global.interface, wl_ext.ImageCopyCaptureManagerV1.interface.name).compare(.eq)) {
            i.ext_image_copy_capture_manager = registry.bind(global.name, wl_ext.ImageCopyCaptureManagerV1, 1) catch |err| {
                std.debug.panic("error binding: {s}", .{@errorName(err)});
            };
        } else if (std.mem.orderZ(u8, global.interface, wl_ext.OutputImageCaptureSourceManagerV1.interface.name).compare(.eq)) {
            i.ext_output_image_capture_source_manager = registry.bind(global.name, wl_ext.OutputImageCaptureSourceManagerV1, 1) catch |err| {
                std.debug.panic("error binding: {s}", .{@errorName(err)});
            };
        } else {
            const name = std.mem.span(global.interface);
            log.debug("registry advertised global interface: '{s}'", .{name});
        },
        .global_remove => {},
    }
}

fn outputListener(output: *wl.Output, event: wl.Output.Event, i: *Interface) void {
    i.mutex.lock(i.core.io) catch |err| switch (err) {
        error.Canceled => return,
    };
    defer i.mutex.unlock(i.core.io);

    const dest = i.outputs.getPtr(output).?;
    if (dest.done) {
        i.pending_outputs += 1;
        dest.done = false;
    }
    switch (event) {
        .name => |n| dest.name = i.arena.allocator().dupe(u8, std.mem.span(n.name)) catch @panic("oom"),
        .description => |d| dest.description = i.arena.allocator().dupe(u8, std.mem.span(d.description)) catch @panic("oom"),
        .done => {
            dest.done = true;
            i.pending_outputs -= 1;
        },
        .mode => |mode| {
            if (mode.flags.current) {
                dest.size = .{ @intCast(mode.width), @intCast(mode.height) };
            }
        },
        .scale, .geometry => {},
    }
}

fn copyCaptureSessionListener(
    capture_session: *wl_ext.ImageCopyCaptureSessionV1,
    event: wl_ext.ImageCopyCaptureSessionV1.Event,
    i: *Interface,
) void {
    _ = capture_session;
    log.debug("copyCaptureSessionListener new event: {any}", .{event});
    switch (event) {
        .shm_format => |f| {
            i.shm_formats.append(i.core.gpa, f.format) catch @panic("oom");
        },
        .buffer_size => |s| {
            i.buf_width = s.width;
            i.buf_height = s.height;
        },
        .done => i.shm_formats_done.set(i.core.io),
        .dmabuf_device, .dmabuf_format, .stopped => {},
    }
}

fn copyCaptureFrameListener(
    frame: *wl_ext.ImageCopyCaptureFrameV1,
    event: wl_ext.ImageCopyCaptureFrameV1.Event,
    i: *Interface,
) void {
    _ = frame;
    switch (event) {
        .transform, .damage, .presentation_time => {},
        .failed => @panic("oh deary me"),
        .ready => {
            i.frame_ready.set(i.core.io);
        },
    }
}

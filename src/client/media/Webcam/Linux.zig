const Interface = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Core = @import("../../Core.zig");
const video = @import("../video.zig");
const WebcamCapture = @import("../Webcam.zig");
const c = @import("c");
const log = std.log.scoped(.v4l2);
const errno = std.os.linux.errno;

pub const Webcam = struct {};

capture_thread: ?Io.Future(void) = null,

pub fn init(i: *Interface, core: *Core, wc: *WebcamCapture) void {
    _ = core;
    _ = wc;
    i.* = .{};
}

pub fn deinit(i: *Interface, core: *Core) void {
    const io = core.io;
    if (i.capture_thread) |*as| as.cancel(io);
}

pub fn discoverDevicesAndListen(i: *Interface, core: *Core, wc: *WebcamCapture) !void {
    _ = i;
    const io = core.io;

    const v4l_dir = Io.Dir.cwd().openDir(io, "/dev", .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.debug("unable to open /dev: {t}", .{err});
            return;
        },
    };
    defer v4l_dir.close(io);

    var it = v4l_dir.iterateAssumeFirstIteration();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "video")) continue;

        const file = v4l_dir.openFile(io, entry.name, .{ .mode = .read_write }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                log.info("unable to open /dev/{s}: {t}", .{ entry.name, err });
                continue;
            },
        };
        defer file.close(io);

        var caps = std.mem.zeroes(c.v4l2_capability);
        {
            const result = try io.operate(.{
                .device_io_control = .{
                    .file = file,
                    .code = c.VIDIOC_QUERYCAP,
                    .arg = &caps,
                },
            });

            switch (errno(result.device_io_control)) {
                else => continue,
                .SUCCESS => {},
            }

            const is_capture = (caps.capabilities & c.V4L2_CAP_VIDEO_CAPTURE) != 0;

            log.debug("webcam: {s} Driver: {s} Card: {s} Bus: {s} Version: {}.{}.{} is capture: {}", .{
                entry.name,
                caps.driver,
                caps.card,
                caps.bus_info,
                (caps.version >> 16) & 0xff,
                (caps.version >> 8) & 0xff,
                caps.version & 0xff,
                is_capture,
            });

            if (!is_capture) continue;
        }

        var fmt_desc = std.mem.zeroes(c.v4l2_fmtdesc);
        fmt_desc.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        fmt_desc.index = 0;
        var uncompressed_fmt: ?u32 = null;
        while (true) : (fmt_desc.index += 1) {
            const result = try io.operate(.{
                .device_io_control = .{
                    .file = file,
                    .code = c.VIDIOC_ENUM_FMT,
                    .arg = &fmt_desc,
                },
            });

            switch (result.device_io_control) {
                0 => {
                    const compressed = (fmt_desc.flags & c.V4L2_FMT_FLAG_COMPRESSED) != 0;
                    const emulated = (fmt_desc.flags & c.V4L2_FMT_FLAG_EMULATED) != 0;
                    log.debug("format idx: {} desc: {s} foucc: {s} compressed: {} emulated: {}", .{
                        fmt_desc.index,
                        fmt_desc.description,
                        @as([4]u8, @bitCast(fmt_desc.pixelformat)),
                        compressed,
                        emulated,
                    });

                    if (!compressed) {
                        uncompressed_fmt = fmt_desc.pixelformat;
                    }

                    continue;
                },
                else => break,
            }
        }

        if (fmt_desc.index == 0) {
            log.debug("device doesn't suport any format, skipping", .{});
            continue;
        }

        if (uncompressed_fmt == null) {
            log.debug("device doesn't suport any non-compressed format, skipping", .{});
            continue;
        }

        wc.upsertDevice(entry.name, &caps.card, true);
    }
}

pub fn startCapture(
    i: *Interface,
    core: *Core,
    device: ?*WebcamCapture.Device,
    vc: *video.Capture,
) !void {
    i.capture_thread = try core.io.concurrent(captureThread, .{ core, device, vc });
}

fn captureThread(
    core: *Core,
    device: ?*WebcamCapture.Device,
    vc: *video.Capture,
) void {
    captureThreadFallible(core, device, vc) catch |err| switch (err) {
        error.Canceled => {
            // This indicates a non-error exit of the capture loop.
            // We don't need to propagate cancelation as this is the end of this
            // coroutine and our exit should not trigger the exit of any other
            // subsystem.
        },
        else => {
            // Something went wrong, we must cancel the webcam streaming session
            log.debug("capture loop exited with an error", .{});
            if (@errorReturnTrace()) |et| std.debug.dumpErrorReturnTrace(et);
            core.putEvent(.{ .capture_failed = .camera }) catch {};
        },
    };
}

fn captureThreadFallible(
    core: *Core,
    device: ?*WebcamCapture.Device,
    vc: *video.Capture,
) !noreturn {
    const io = core.io;
    const gpa = core.gpa;

    const config = vc.active.?.config;

    const dev_dir = Io.Dir.cwd().openDir(io, "/dev", .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => |e| {
            log.err("unable to open /dev: {t}", .{e});
            return e;
        },
    };
    defer dev_dir.close(io);

    const device_name = if (device) |d| d.id else "video0";
    const device_file = dev_dir.openFile(io, device_name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => |e| {
            log.err("unable to open /dev/{s}: {t}", .{ device_name, e });
            return e;
        },
    };
    defer device_file.close(io);

    // Source format
    const src = try negotiateFormat(io, device_file);

    log.debug("active format: {}x{} {s}", .{
        src.width,
        src.height,
        @as([4]u8, @bitCast(src.pixfmt)),
    });

    var decoder: video.Decoder = if (src.pixfmt != c.V4L2_PIX_FMT_MJPEG) undefined else blk: {
        break :blk video.Decoder.init(.{
            .width = @intCast(src.width),
            .height = @intCast(src.height),
            .fps = @intCast(src.fps),
        }, .mjpeg) catch |err| switch (err) {
            else => |e| return e,
            error.NoSuitableCodec => return error.Failed,
        };
    };
    defer if (src.pixfmt != c.V4L2_PIX_FMT_MJPEG) {} else {
        decoder.deinit();
    };

    var decoder_frame: video.Decoder.Frame = if (src.pixfmt != c.V4L2_PIX_FMT_MJPEG) undefined else try .create();
    defer if (src.pixfmt != c.V4L2_PIX_FMT_MJPEG) {} else decoder_frame.destroy();

    var scaler: video.FfmpegScaler = try .init(.{
        .src_width = src.width,
        .src_height = src.height,
        .dst_width = config.width,
        .dst_height = config.height,
        .dst_format = .nv12_bt601v,
    });
    defer scaler.deinit();

    const frame_buf_len = scaler.destBufferSize();

    const nv12_bufs = try gpa.alloc(u8, 3 * frame_buf_len);
    defer gpa.free(nv12_bufs);

    const nv12_slices: [3][]u8 = .{
        nv12_bufs[0 * frame_buf_len ..][0..frame_buf_len],
        nv12_bufs[1 * frame_buf_len ..][0..frame_buf_len],
        nv12_bufs[2 * frame_buf_len ..][0..frame_buf_len],
    };

    defer vc.waitToFreeFrames(io);

    var reqbuf = std.mem.zeroes(c.v4l2_requestbuffers);
    reqbuf.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
    reqbuf.memory = c.V4L2_MEMORY_MMAP;
    reqbuf.count = 5;

    {
        const result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_REQBUFS,
                .arg = &reqbuf,
            },
        });

        switch (errno(result.device_io_control)) {
            else => |err| {
                log.err("unable to setup v4l2 memory buffers ({t}, {})", .{
                    err,
                    result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }
    }

    log.debug("got {} buffers", .{reqbuf.count});

    if (reqbuf.count < 2 or reqbuf.count > 5) {
        // It's not clear to me what exactly I should expect to get from
        // v4l2 in this case. Am I setting the maximum number of buffers?
        // Why do we need more than 2?
        log.err("unexpected number of buffers: {}", .{reqbuf.count});
        return error.Failed;
    }

    var max_buffers: [5]struct {
        // info.length contains the number of valid planes.
        info: c.v4l2_buffer = std.mem.zeroes(c.v4l2_buffer),
        planes_buf: [3]c.v4l2_plane = @splat(std.mem.zeroes(c.v4l2_plane)),
        bytes: []u8 = undefined,
    } = @splat(.{});
    const buffers = max_buffers[0..reqbuf.count];

    // init_index is used to both index buffers for the ioctl call, and
    // also to track partial initialization for the subsequent
    // errdefer.
    var init_index: usize = 0;
    defer for (buffers[0..init_index]) |b| {
        std.posix.munmap(@alignCast(b.bytes));
    };

    for (buffers) |*b| {
        b.info = std.mem.zeroes(c.v4l2_buffer);
        b.info.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.info.index = @intCast(init_index);

        const result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_QUERYBUF,
                .arg = &b.info,
            },
        });

        switch (errno(result.device_io_control)) {
            else => |err| {
                log.err("unable query buffer info ({t}, {})", .{
                    err,
                    result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }

        if (b.info.memory != c.V4L2_MEMORY_MMAP) {
            log.err("buffer index {d} was in memory mode '{d}', wanted V4L2_MEMORY_MMAP", .{ init_index, b.info.memory });
            return error.Failed;
        }

        log.debug("mmapping #{} {any}", .{ init_index, b.info });

        b.bytes = try std.posix.mmap(
            null,
            b.info.length,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            device_file.handle,
            b.info.m.offset,
        );
        init_index += 1;
    }

    log.debug("mmap complete", .{});

    for (buffers) |*b| {
        const result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_QBUF,
                .arg = &b.info,
            },
        });

        switch (errno(result.device_io_control)) {
            else => |err| {
                log.err("unable enqueue buffer ({t}, {})", .{
                    err,
                    result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }
    }

    var buf_type: u32 = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
    {
        const result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_STREAMON,
                .arg = &buf_type,
            },
        });

        switch (errno(result.device_io_control)) {
            else => |err| {
                log.err("unable to start streaming ({t}, {})", .{
                    err,
                    result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }
    }

    log.debug("capture stream on!", .{});

    defer {
        const try_result = io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_STREAMOFF,
                .arg = &buf_type,
            },
        });

        if (try_result) |result| {
            switch (errno(result.device_io_control)) {
                else => |err| {
                    log.warn("error while stopping streaming ({t}, {})", .{
                        err,
                        result.device_io_control,
                    });
                },
                .SUCCESS => {},
            }
        } else |err| log.warn(
            "error while stopping streaming ({t})",
            .{err},
        );
    }

    // main capture loop
    defer log.debug("exiting main loop", .{});
    const start: Io.Timestamp = .now(io, .awake);
    //var last_frame: Io.Timestamp = start;
    while (true) {
        var buffer_info = std.mem.zeroes(c.v4l2_buffer);
        buffer_info.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        buffer_info.memory = c.V4L2_MEMORY_MMAP;

        {
            const result = io.operateTimeout(.{
                .device_io_control = .{
                    .file = device_file,
                    .code = c.VIDIOC_DQBUF,
                    .arg = &buffer_info,
                },
            }, .{
                .duration = .{
                    .clock = .awake,
                    .raw = Io.Duration.fromSeconds(3),
                },
            }) catch |err| switch (err) {
                error.ConcurrencyUnavailable => return error.Failed,
                error.Canceled => return error.Canceled,
                error.Timeout => {
                    log.err("camera frame read timed out", .{});
                    return error.Failed;
                },
            };

            switch (errno(result.device_io_control)) {
                else => |err| {
                    log.err("unable to dequeue buffer ({t}, {})", .{
                        err,
                        result.device_io_control,
                    });
                    return error.Failed;
                },
                .SUCCESS => {},
            }
        }
        const now: Io.Timestamp = .now(io, .awake);
        // log.debug("frame delta {}ms", .{now - last_frame});
        // last_frame = now;

        const b = buffers[buffer_info.index];
        const src_image: video.Image = switch (src.pixfmt) {
            else => {
                log.err(
                    "missing support for V4L2 pixel format '{s}'",
                    .{@as([4]u8, @bitCast(src.pixfmt))},
                );
                return error.Failed;
            },
            c.V4L2_PIX_FMT_YUYV => .{ .in_memory = .{ .yuv_packed = .{
                .layout = .yuyv422,
                .data = b.bytes.ptr,
                .stride = src.stride,
                .color = color: {
                    const full: bool = switch (src.quantization) {
                        c.V4L2_QUANTIZATION_DEFAULT => false,
                        c.V4L2_QUANTIZATION_LIM_RANGE => false,
                        c.V4L2_QUANTIZATION_FULL_RANGE => true,
                        else => |quantization| std.debug.panic(
                            "unsupported V4L2 YCbCr quantization '{d}'",
                            .{quantization},
                        ),
                    };
                    break :color switch (src.ycbcr_encoding) {
                        c.V4L2_YCBCR_ENC_601 => if (full) .bt601f else .bt601v,
                        c.V4L2_YCBCR_ENC_709 => if (full) .bt709f else .bt709v,
                        c.V4L2_YCBCR_ENC_BT2020 => if (full) .bt2020f else .bt2020v,
                        else => |encoding| std.debug.panic(
                            "unsupported V4L2 YCbCr encoding '{d}'",
                            .{encoding},
                        ),
                    };
                },
            } } },
            c.V4L2_PIX_FMT_MJPEG => image: {
                const data = b.bytes.ptr[0..buffer_info.length];
                decoder.decodeFrame(&decoder_frame, data, &.{}) catch |err| {
                    log.err("failed to decode frame: {t}", .{err});
                    continue;
                };
                break :image decoder_frame.image();
            },
        };

        const frame_index = vc.writableFrame();
        const dst_image = try scaler.frame(src_image, nv12_slices[@backingInt(frame_index)]);

        // Release v4l2 frame
        {
            const result = try io.operate(.{
                .device_io_control = .{
                    .file = device_file,
                    .code = c.VIDIOC_QBUF,
                    .arg = &buffer_info,
                },
            });

            switch (errno(result.device_io_control)) {
                else => |err| {
                    log.err("unable to re-queue buffer ({t}, {})", .{
                        err,
                        result.device_io_control,
                    });
                    return error.Failed;
                },
                .SUCCESS => {},
            }
        }

        vc.frames[@backingInt(frame_index)] = dst_image;
        vc.newFrame(frame_index);
        vc.encodeFrame(@intCast(start.durationTo(now).toMilliseconds()));
    }
}

pub fn stopCapture(i: *Interface, core: *Core, vc: *video.Capture) void {
    _ = vc;
    const io = core.io;
    i.capture_thread.?.cancel(io);
}

const SrcFormat = struct {
    height: u32,
    width: u32,
    pixfmt: u32,
    ycbcr_encoding: u32,
    quantization: u32,
    stride: u32,
    fps: u32,
};

fn negotiateFormat(io: Io, device_file: Io.File) !SrcFormat {
    var active = std.mem.zeroes(c.v4l2_format);
    active.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;

    // Get the current active config
    {
        const result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_G_FMT,
                .arg = &active,
            },
        });

        switch (errno(result.device_io_control)) {
            else => |err| {
                log.err("unable to query pixel format ({t}, {})", .{
                    err,
                    result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }
    }

    // If the config doesn't have mjpeg as pixfmt, try to switch to it.
    // If that fails, switch to a non-compressed format as a fallback.
    if (active.fmt.pix.pixelformat != c.V4L2_PIX_FMT_MJPEG) {
        var has_mjpeg = false;
        var first_non_compressed: ?u32 = null;

        // Discover supported formats
        {
            var fmt_desc = std.mem.zeroes(c.v4l2_fmtdesc);
            fmt_desc.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
            fmt_desc.index = 0;
            while (true) : (fmt_desc.index += 1) {
                const result = try io.operate(.{
                    .device_io_control = .{
                        .file = device_file,
                        .code = c.VIDIOC_ENUM_FMT,
                        .arg = &fmt_desc,
                    },
                });

                switch (result.device_io_control) {
                    0 => {
                        if (fmt_desc.pixelformat == c.V4L2_PIX_FMT_MJPEG) {
                            has_mjpeg = true;
                            continue;
                        }

                        const compressed = (fmt_desc.flags & c.V4L2_FMT_FLAG_COMPRESSED) != 0;
                        if (!compressed) {
                            first_non_compressed = fmt_desc.pixelformat;
                        }
                    },
                    else => break,
                }
            }
        }

        active.fmt.pix.width = 0;
        active.fmt.pix.height = 0;
        if (has_mjpeg) {
            active.fmt.pix.pixelformat = c.V4L2_PIX_FMT_MJPEG;
        } else if (first_non_compressed) |pixfmt| {
            active.fmt.pix.pixelformat = pixfmt;
        } else {
            log.err("unable to find a supported pixel format", .{});
            return error.Failed;
        }

        const change_result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_S_FMT,
                .arg = &active,
            },
        });

        switch (errno(change_result.device_io_control)) {
            else => |err| {
                log.err("unable to change pixel format ({t}, {})", .{
                    err,
                    change_result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }
    }

    // Request 24fps.
    var active_stream = std.mem.zeroes(c.v4l2_streamparm);
    active_stream.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
    {
        const result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_G_PARM,
                .arg = &active_stream,
            },
        });

        switch (errno(result.device_io_control)) {
            else => |err| {
                log.err("unable to get stream info ({t}, {})", .{
                    err,
                    result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }
    }

    // Set fps if needed

    const num: f32 = @floatFromInt(active_stream.parm.capture.timeperframe.numerator);
    const den: f32 = @floatFromInt(active_stream.parm.capture.timeperframe.denominator);
    if (num / den != 1.0 / 30.0) {
        log.debug("found fps {any}, setting to 1/30", .{active_stream.parm.capture.timeperframe});
        active_stream.parm.capture.timeperframe = .{
            .numerator = 1,
            .denominator = 30,
        };
        const result = try io.operate(.{
            .device_io_control = .{
                .file = device_file,
                .code = c.VIDIOC_S_PARM,
                .arg = &active_stream,
            },
        });

        switch (errno(result.device_io_control)) {
            else => |err| {
                log.err("unable to set fps to 1/30 ({t}, {})", .{
                    err,
                    result.device_io_control,
                });
                return error.Failed;
            },
            .SUCCESS => {},
        }

        const num_after: f32 = @floatFromInt(active_stream.parm.capture.timeperframe.numerator);
        const den_after: f32 = @floatFromInt(active_stream.parm.capture.timeperframe.denominator);
        if (num_after / den_after != 1.0 / 30.0) {
            log.err("failed to set fps to 1/30 ({any})", .{
                active_stream.parm.capture.timeperframe,
            });
            return error.Failed;
        }
    }

    return .{
        .width = active.fmt.pix.width,
        .height = active.fmt.pix.height,
        .pixfmt = active.fmt.pix.pixelformat,
        .ycbcr_encoding = active.fmt.pix.unnamed_0.ycbcr_enc,
        .quantization = active.fmt.pix.quantization,
        .stride = active.fmt.pix.bytesperline,
        .fps = 30,
    };
}

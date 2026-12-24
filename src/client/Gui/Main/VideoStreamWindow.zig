const VideoStreamWindow = @This();

position: Position,
id_extra: u32,
visible: bool,
stats: bool,
cached_texture: ?struct {
    width: u32,
    height: u32,
    pixel_format: dvui.enums.TexturePixelFormat,
    color_space: dvui.enums.TextureColorSpace,
    texture: dvui.Texture,
},

pub const Position = enum { floating, fixed };

pub fn init(id_extra: u32) VideoStreamWindow {
    return .{
        .position = .fixed,
        .id_extra = id_extra,
        .visible = true,
        .stats = false,
        .cached_texture = null,
    };
}

pub fn deinit(vsw: *VideoStreamWindow) void {
    if (vsw.cached_texture) |*cached| {
        cached.texture.destroyLater();
    }
}

pub const DrawOptions = struct {
    caller_display_name: []const u8,
    stream_kind: proto.media.StreamKind.Video,
    is_preview: bool,
    source: union(enum) {
        capture: *video.Capture,
        stream: *video.Stream,
    },
};

pub fn draw(vsw: *VideoStreamWindow, core: *Core, opts: DrawOptions, position: Position) std.Io.Cancelable!void {
    if (!vsw.visible) return;
    if (vsw.position != position) return;
    switch (vsw.position) {
        .floating => {
            const window = dvui.floatingWindow(@src(), .{ .resize = .preserve_aspect_ratio }, .{
                .id_extra = vsw.id_extra,
                .padding = .all(0),
                .margin = .all(0),
                // Remove the default border on the floating window itself; instead we'll add our
                // own border within the window in `drawInner`.
                .border = .all(0),
            });
            defer window.deinit();
            try vsw.drawInner(core, opts);
        },
        .fixed => {
            const box = dvui.box(@src(), .{}, .{
                .id_extra = vsw.id_extra,
                .padding = .all(0),
                .margin = .all(12),
            });
            defer box.deinit();
            try vsw.drawInner(core, opts);
        },
    }
}
fn drawInner(vsw: *VideoStreamWindow, core: *Core, opts: DrawOptions) std.Io.Cancelable!void {
    std.debug.assert(vsw.visible);

    const id_extra = vsw.id_extra;

    const format: proto.media.Format = switch (opts.source) {
        .capture => |vc| vc.active.?.format,
        .stream => |vs| vs.format,
    };

    switch (opts.source) {
        .capture => |vc| if (vc.acquireFrontFrame()) |image| {
            defer vc.releaseFrontFrame(core.io);
            vsw.updateTexture(format.config.width, format.config.height, &image);
        },
        .stream => |vs| if (vs.getFrontFrame()) |frame| {
            vsw.updateTexture(frame.width, frame.height, &frame.image);
        },
    }

    const preview_height_pixels: u32 = 360;
    const preview_width_pixels: u32 = preview_height_pixels *| format.config.width / format.config.height;

    // Fill the window with an overlay so that our controls & labels in the different corners of the
    // window don't affect one another's positions. This overlay expands to cover the surrounding
    // window or box; we'll draw our texture on its content rect, then use the overlay to add any
    // controls or labels we want.
    const overlay = dvui.overlay(@src(), .{
        .id_extra = id_extra,
        .padding = .all(4),
        .expand = .both,
        .min_size_content = .{
            .w = @floatFromInt(preview_width_pixels),
            .h = @floatFromInt(preview_height_pixels),
        },
        // We force the video's border to have square corners instead of rounded corners because the
        // perfectly rectangular video stream texture obscures the rounded corners.
        .border = .all(2),
        .corners = .square,
    });
    defer overlay.deinit();

    const overlay_label_opts: dvui.Options = .{
        .id_extra = id_extra,
        .background = true,
        // Slightly transparent black background, so that the text is legible.
        .color_fill = .fromColor(.{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 0x80 }),
        .color_text = .white,
        .padding = .all(2),
    };

    if (vsw.cached_texture) |*cached| {
        dvui.renderTexture(cached.texture, overlay.data().backgroundRectScale(), .{}) catch |err| switch (err) {
            error.Canceled => comptime unreachable,
            else => |e| dvui.label(@src(), "render error: {t}", .{e}, .{
                .color_text = .red,
                .id_extra = id_extra,
                .gravity_x = 0.5,
                .gravity_y = 0.5,
            }),
        };
    } else {
        dvui.labelNoFmt(@src(), "LOADING", .{}, .{
            .font = dvui.Font.theme(.title).larger(8),
            .id_extra = id_extra,
            .gravity_x = 0.5,
            .gravity_y = 0.5,
        });
    }

    if (dvui.button(@src(), "Close", .{}, .{
        .id_extra = id_extra,
        .gravity_x = 1,
        .gravity_y = 0,
        .margin = .all(0),
    })) {
        vsw.visible = false;
    }

    switch (vsw.position) {
        .floating => if (dvui.button(@src(), "Return to list", .{}, .{
            .id_extra = id_extra,
            .gravity_x = 0.0,
            .gravity_y = 1.0,
            .margin = .{ .h = 5 },
        })) {
            vsw.position = .fixed;
        },
        .fixed => if (dvui.button(@src(), "Pop out", .{}, .{
            .id_extra = id_extra,
            .gravity_x = 0.0,
            .gravity_y = 1.0,
            .margin = .{ .h = 5 },
        })) {
            vsw.position = .floating;
        },
    }

    dvui.label(@src(), "{s} {t}{s}", .{
        opts.caller_display_name,
        opts.stream_kind,
        if (opts.is_preview) " (preview)" else "",
    }, overlay_label_opts.override(.{
        .gravity_x = 1,
        .gravity_y = 1,
    }));

    const stats_box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = id_extra,
        .gravity_x = 0,
        .gravity_y = 0,
    });
    defer stats_box.deinit();

    if (dvui.button(@src(), "Stats", .{}, .{
        .id_extra = id_extra,
        .margin = .{ .h = 5 },
    })) {
        vsw.stats = !vsw.stats;
    }

    if (vsw.stats) {
        dvui.label(@src(), "{d}x{d}@{d} {t}", .{
            format.config.width,
            format.config.height,
            format.config.fps,
            format.codec,
        }, overlay_label_opts);
        switch (opts.source) {
            .capture => {},
            .stream => |vs| {
                const stats = try vs.packet_buffer.getStats(core.io);
                dvui.label(@src(), "buffer duration: {f}", .{stats.buffer_duration}, overlay_label_opts);
                dvui.label(@src(), "jitter allowance: {f}", .{stats.jitter_allowance}, overlay_label_opts);
                dvui.label(@src(), "gop duration: {d:.2}s", .{
                    @as(f32, @floatFromInt(stats.gop_duration.toMilliseconds())) / 1000.0,
                }, overlay_label_opts);
                dvui.label(@src(), "keyframe late chunks: {d}/{d} ({d}%)", .{
                    stats.keyframe_chunks.late,
                    stats.keyframe_chunks.total,
                    stats.keyframe_chunks.late * 100 / @max(stats.keyframe_chunks.total, 1),
                }, overlay_label_opts);
                dvui.label(@src(), "keyframe lost chunks: {d}/{d} ({d}%)", .{
                    stats.keyframe_chunks.lost,
                    stats.keyframe_chunks.total,
                    stats.keyframe_chunks.lost * 100 / @max(stats.keyframe_chunks.total, 1),
                }, overlay_label_opts);
                dvui.label(@src(), "recent late chunks: {d}/{d} ({d}%)", .{
                    stats.recent_chunks.late,
                    stats.recent_chunks.total,
                    stats.recent_chunks.late * 100 / @max(stats.recent_chunks.total, 1),
                }, overlay_label_opts);
                dvui.label(@src(), "recent lost chunks: {d}/{d} ({d}%)", .{
                    stats.recent_chunks.lost,
                    stats.recent_chunks.total,
                    stats.recent_chunks.lost * 100 / @max(stats.recent_chunks.total, 1),
                }, overlay_label_opts);
            },
        }
    }
}

fn updateTexture(vsw: *VideoStreamWindow, width: u32, height: u32, image: *const video.Image) void {
    const mem_image = image.toMemory();

    const pixel_format: dvui.enums.TexturePixelFormat = switch (mem_image) {
        .yuv_planar => |yuv| switch (yuv.subsampling) {
            .@"420" => .yuv420p,
            .@"422" => .yuv422p,
            .@"444" => .yuv444p,
            .@"440" => @panic("missing support for yuv440p dvui textures"),
            .@"411" => @panic("missing support for yuv411p dvui textures"),
        },
        .yuv_packed => |yuv| switch (yuv.layout) {
            .yuyv422 => .yuyv422,
        },
        .nv12 => .nv12,
        .rgb => |rgb| switch (rgb.layout) {
            .bgra8888 => .bgra_32,
            .bgrx8888 => .bgrx_32,
            .rgba8888 => .rgba_32,
            .rgbx8888 => .rgbx_32,
            .abgr8888 => .abgr_32,
            .xbgr8888 => .xbgr_32,
            .argb8888 => .argb_32,
            .xrgb8888 => .xrgb_32,
            .bgr888 => .bgr_24,
            .rgb888 => .rgb_24,
        },
    };
    const color_space: dvui.enums.TextureColorSpace = switch (mem_image.color()) {
        .yuv => |yuv_color| switch (yuv_color) {
            .bt601v => .bt601_limited,
            .bt601f => .bt601_full,
            .bt709v => .bt709_limited,
            .bt709f => .bt709_full,
            .bt2020v => @panic("missing support for BT.2020 dvui textures"),
            .bt2020f => @panic("missing support for BT.2020 dvui textures"),
        },
        .rgb => |rgb_color| switch (rgb_color) {
            .srgb => .srgb,
        },
    };
    if (vsw.cached_texture) |*cached| {
        if (cached.width != width or
            cached.height != height or
            cached.pixel_format != pixel_format or
            cached.color_space != color_space)
        {
            cached.texture.destroyLater();
            vsw.cached_texture = null;
        }
    }
    if (vsw.cached_texture == null) {
        const tex = dvui.Texture.create(null, .{
            .width = width,
            .height = height,
            .interpolation = .linear,
            .format = pixel_format,
            .color_space = color_space,
        }) catch |err| switch (err) {
            error.Canceled => comptime unreachable,
            else => |e| {
                std.log.err(
                    "failed to create dvui texture with format '{t}': {t}",
                    .{ pixel_format, e },
                );
                return;
            },
        };
        vsw.cached_texture = .{
            .width = width,
            .height = height,
            .pixel_format = pixel_format,
            .color_space = color_space,
            .texture = tex,
        };
    }
    const tex = &vsw.cached_texture.?.texture;
    const update_result = switch (mem_image) {
        .yuv_planar => |yuv| tex.updatePlanar(&.{
            .{ .pixels = yuv.y, .stride = yuv.y_stride },
            .{ .pixels = yuv.cb, .stride = yuv.cb_stride },
            .{ .pixels = yuv.cr, .stride = yuv.cr_stride },
        }),
        .yuv_packed => |yuv| tex.updatePlanar(&.{
            .{ .pixels = yuv.data, .stride = yuv.stride },
        }),
        .nv12 => |nv12| tex.updatePlanar(&.{
            .{ .pixels = nv12.y, .stride = nv12.y_stride },
            .{ .pixels = nv12.cbcr, .stride = nv12.cbcr_stride },
        }),
        .rgb => |rgb| tex.updatePlanar(&.{
            .{ .pixels = rgb.pixels, .stride = rgb.stride },
        }),
    };
    update_result catch |err| switch (err) {
        error.Canceled => comptime unreachable,
        else => |e| {
            std.log.err(
                "failed to update dvui texture with format '{t}': {t}",
                .{ pixel_format, e },
            );
        },
    };
}

const std = @import("std");
const dvui = @import("dvui");
const Core = @import("../../Core.zig");
const video = @import("../../media/video.zig");
const proto = @import("../../../proto.zig");

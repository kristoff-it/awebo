const ScreenshareBox = @This();

const builtin = @import("builtin");
const std = @import("std");
const dvui = @import("dvui");
const Backend = @import("SDLBackend");
const Core = @import("../../Core.zig");
const video = @import("../../media/video.zig");

texture: ?dvui.Texture,
visible: bool,

pub const init: ScreenshareBox = .{ .texture = null, .visible = true };

pub fn draw(sb: *ScreenshareBox, core: *Core, comptime source: enum { camera, screen }) !void {
    const extra = @backingInt(source);

    const id = dvui.Id.extendId(null, @src(), extra);
    const millis_per_frame = std.time.ms_per_s / 60;

    if (dvui.timerDoneOrNone(id)) {
        const vc: *video.Capture = switch (source) {
            .screen => &core.screen_capture.vc,
            .camera => &core.webcam_capture.vc,
        };
        if (vc.acquireFrontFrame()) |image| {
            defer vc.releaseFrontFrame(core.io);
            const width: u32 = vc.active.?.config.width;
            const height: u32 = vc.active.?.config.height;
            const pixels: [*]u8, const format: dvui.enums.TexturePixelFormat = switch (image.toMemory()) {
                .yuv_planar => |yuv| switch (yuv.subsampling) {
                    .@"420" => tex: {
                        if (yuv.color != .bt601v) @panic("missing support for non-bt601v yuv420p dvui textures");
                        if (yuv.y_stride != width) @panic("missing support for weird yuv420p strides");
                        if (yuv.cb_stride != (width + 1) / 2) @panic("missing support for weird yuv420p strides");
                        if (yuv.cr_stride != (width + 1) / 2) @panic("missing support for weird yuv420p strides");
                        const half: usize = ((height + 1) / 2) * ((width + 1) / 2);
                        var planes = dvui.currentWindow().arena().alloc(u8, width * height + 2 * half) catch @panic("OOM");
                        @memcpy(planes[0 .. width * height], yuv.y);
                        @memcpy(planes[width * height ..][0..half], yuv.cr);
                        @memcpy(planes[width * height + half ..][0..half], yuv.cb);
                        break :tex .{ planes.ptr, .fourcc_yv12 };
                    },
                    .@"422" => @panic("missing support for yuv422p dvui textures"),
                    .@"444" => @panic("missing support for yuv444p dvui textures"),
                    .@"440" => @panic("missing support for yuv440p dvui textures"),
                    .@"411" => @panic("missing support for yuv411p dvui textures"),
                },
                .yuv_packed => |yuv| switch (yuv.layout) {
                    .yuyv422 => tex: {
                        if (yuv.color != .bt601v) @panic("missing support for non-bt601v yuyv422 dvui textures");
                        if (yuv.stride != width * 2) @panic("missing support for weird yuyv422 strides");
                        break :tex .{ yuv.data, .fourcc_yuy2 };
                    },
                },
                .nv12 => |nv12| tex: {
                    if (nv12.color != .bt601v) @panic("missing support for non-bt601v nv12 dvui textures");
                    if (nv12.y_stride != width) @panic("missing support for weird nv12 strides");
                    if (nv12.cbcr_stride != width) @panic("missing support for weird nv12 strides");
                    const half: usize = ((height + 1) / 2) * ((width + 1) / 2);
                    var planes = dvui.currentWindow().arena().alloc(u8, width * height + 2 * half) catch @panic("OOM");
                    @memcpy(planes[0 .. width * height], nv12.y);
                    @memcpy(planes[width * height ..], nv12.cbcr);
                    for (0..half) |idx| {
                        planes[width * height ..][idx] = nv12.cbcr[idx * 2 + 1];
                        planes[width * height ..][idx + half] = nv12.cbcr[idx * 2];
                    }
                    break :tex .{ planes.ptr, .fourcc_yv12 };
                },
                .rgb => |rgb| tex: {
                    if (rgb.color != .srgb) @panic("missing support for non-srgb rgb dvui textures");
                    if (rgb.stride != width * 4) @panic("missing support for weird rgb strides");
                    break :tex .{ rgb.pixels, switch (rgb.layout) {
                        .bgra8888 => .bgra_32,
                        .bgrx8888 => .bgrx_32,
                        .rgbx8888 => .rgbx_32,
                    } };
                },
            };

            var backend = dvui.currentWindow().backend;
            if (sb.texture) |tex| {
                try backend.textureUpdate(tex, pixels);
            } else {
                sb.texture = try backend.textureCreate(pixels, .{
                    .width = @intCast(width),
                    .height = @intCast(height),
                    .interpolation = .linear,
                    .format = format,
                });
            }
        }
        const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
        const left = @as(i32, @intCast(@rem(millis, millis_per_frame)));
        const wait = 1000 * (millis_per_frame - left);
        dvui.timer(id, wait);
    }

    const tex = sb.texture orelse return;

    const preview_width_pixels: u32 = 160 * 3;
    const preview_height_pixels: u32 = preview_width_pixels *| tex.height / tex.width;

    if (!sb.visible) return;

    const extraf: f32 = @floatFromInt(extra);
    const w = dvui.floatingWindow(@src(), .{}, .{
        .id_extra = extra,
        .gravity_x = 1.0 - 0.5 * extraf,
        .gravity_y = 1.0 - 0.5 * extraf,
        // .background = false,
        .border = null,
        .padding = .all(0),
        .margin = .all(0),
        .expand = .ratio,
        .min_size_content = .{
            .w = @floatFromInt(preview_width_pixels),
            .h = @floatFromInt(preview_height_pixels),
        },
    });
    defer w.deinit();

    try dvui.renderTexture(tex, w.wd.contentRectScale(), .{});

    if (dvui.button(@src(), "Close", .{}, .{
        .id_extra = extra,
        .gravity_x = 1,
        .gravity_y = 0,
    })) {
        sb.visible = false;
    }

    dvui.label(@src(), "{t} preview", .{source}, .{
        .id_extra = extra,
        .gravity_x = 1,
        .gravity_y = 1,
    });
}

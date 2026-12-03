const ScreenshareBox = @This();

const builtin = @import("builtin");
const std = @import("std");
const dvui = @import("dvui");
const Backend = @import("SDLBackend");
const Core = @import("../../Core.zig");

texture: ?dvui.Texture,
visible: bool,

pub const init: ScreenshareBox = .{ .texture = null, .visible = true };

pub fn draw(sb: *ScreenshareBox, core: *Core, comptime source: enum { camera, screen }) !void {
    const extra = @backingInt(source);

    const id = dvui.Id.extendId(null, @src(), extra);
    const millis_per_frame = std.time.ms_per_s / 60;

    if (dvui.timerDoneOrNone(id)) {
        const maybe_frame = switch (source) {
            .screen => core.screen_capture.framePull(),
            .camera => core.webcam_capture.framePull(),
        };

        if (maybe_frame) |new| {
            defer new.release();

            const img = new.getImage();
            const width, const height, const planes = blk: switch (img) {
                .videotoolbox, .vaapi => unreachable,
                .yuv => |yuv| {
                    const ww: usize = @intCast(yuv.width);
                    const hh: usize = @intCast(yuv.height);
                    const half: usize = ((hh + 1) / 2) * ((ww + 1) / 2);
                    var planes = dvui.currentWindow().arena().alloc(u8, ww * hh + 2 * half) catch @panic("OOM");
                    @memcpy(planes[0 .. ww * hh], yuv.y);
                    @memcpy(planes[ww * hh ..][0..half], yuv.cr);
                    @memcpy(planes[ww * hh + half ..][0..half], yuv.cb);
                    break :blk .{ ww, hh, planes.ptr };
                },
                .nv12 => |nv12| {
                    const ww: usize = @intCast(nv12.width);
                    const hh: usize = @intCast(nv12.height);
                    const half: usize = ((hh + 1) / 2) * ((ww + 1) / 2);
                    var planes = dvui.currentWindow().arena().alloc(u8, ww * hh + 2 * half) catch @panic("OOM");
                    @memcpy(planes[0 .. ww * hh], nv12.y);
                    @memcpy(planes[ww * hh ..], nv12.cbcr);
                    for (0..half) |idx| {
                        planes[ww * hh ..][idx] = nv12.cbcr[idx * 2 + 1];
                        planes[ww * hh ..][idx + half] = nv12.cbcr[idx * 2];
                    }
                    break :blk .{ ww, hh, planes.ptr };
                },
                .bgra => |bgrx| {
                    break :blk .{ bgrx.width, bgrx.height, bgrx.pixels };
                },
            };

            var backend = dvui.currentWindow().backend;
            if (sb.texture) |tex| {
                try backend.textureUpdate(tex, @ptrCast(planes));
            } else {
                sb.texture = try backend.textureCreate(
                    @ptrCast(planes),
                    .{
                        .width = @intCast(width),
                        .height = @intCast(height),
                        .interpolation = .nearest,
                        .format = switch (img) {
                            .bgra => .bgra_32,
                            .nv12, .videotoolbox, .vaapi, .yuv => .fourcc_yv12,
                        },
                    },
                );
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

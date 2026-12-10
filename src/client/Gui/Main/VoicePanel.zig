const VoicePanel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const dvui = @import("dvui");
const awebo = @import("../../../awebo.zig");
const Channel = awebo.Channel;
const Core = @import("../../Core.zig");
const VideoPreviewBox = @import("ScreenshareBox.zig");

const Resolution = enum { @"1440p", @"1080p", @"720p" };
const Fps = enum { @"30", @"60" };

textureBin: std.ArrayList(dvui.Texture) = .empty,
show_screenshare_window: bool = false,
screen_config: struct {
    resolution: Resolution = .@"1080p",
    fps: Fps = .@"30",
    display_idx: u32 = 0,
} = .{},
subviews: struct {
    screen_preview: VideoPreviewBox = .init,
    camera_preview: VideoPreviewBox = .init,
} = .{},

pub fn draw(vp: *VoicePanel, core: *Core, frozen: bool) !void {
    _ = frozen;

    while (vp.textureBin.pop()) |t| t.destroyLater();

    var box = dvui.box(
        @src(),
        .{ .dir = .vertical },
        .{
            .expand = .both,
            .min_size_content = .{ .h = 40 },
            .background = true,
        },
    );
    defer box.deinit();

    const h = core.hosts.get(core.active_host).?;
    const c = h.channels.get(h.client.active_channel.?).?;
    const ac = &(core.active_call orelse {
        dvui.labelNoFmt(@src(), "Join this voice channel to see video controls.", .{}, .{});
        return;
    });

    if (ac.voice_id != c.id) {
        dvui.labelNoFmt(@src(), "Join this voice channel to see video controls.", .{}, .{});
        return;
    }

    const webcam_label = if (ac.camera == .off) "Webcam ON" else "Webcam OFF";
    if (dvui.button(@src(), webcam_label, .{}, .{})) {
        switch (ac.camera) {
            .off => try ac.cameraShareBegin(core),
            .requesting_permission, .sharing => try ac.cameraShareEnd(core),
        }
    }

    const screenshare_label = if (ac.screen == .off) "Screenshare ON" else "Screenshare OFF";
    if (dvui.button(@src(), screenshare_label, .{}, .{})) {
        switch (ac.screen) {
            .off => {
                vp.show_screenshare_window = true;
            },
            .requesting_permission, .sharing => try ac.screenshareEnd(core),
        }
    }

    if (vp.show_screenshare_window) {
        vp.configureScreensharePopup(ac, core);
    }

    var any_stream = false;

    if (ac.screen != .off and !vp.subviews.screen_preview.visible) {
        var session_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .border = .all(1),
        });
        defer session_box.deinit();
        dvui.label(@src(), "screen preview", .{}, .{});
        if (dvui.button(@src(), "Watch", .{}, .{})) {
            vp.subviews.screen_preview.visible = true;
        }
    }
    if (ac.camera != .off and !vp.subviews.camera_preview.visible) {
        var session_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .border = .all(1),
        });
        defer session_box.deinit();
        dvui.label(@src(), "camera preview", .{}, .{});
        if (dvui.button(@src(), "Watch", .{}, .{})) {
            vp.subviews.camera_preview.visible = true;
        }
    }

    for (ac.callers.keys(), ac.callers.values()) |id, *caller| {
        if (ac.caller_id) |self_cid| if (self_cid.eql(id)) continue;
        const caller_meta = h.client.callers.get(id).?;

        for (
            [2]?*Core.video.Stream{ caller.screen, caller.camera },
            [2]awebo.protocol.media.StreamKind{ .screen, .camera },
        ) |maybe_stream, kind| {
            const stream = maybe_stream orelse {
                // render caller with sessions that we are not watching
                const stream_format = switch (kind) {
                    else => unreachable,
                    .screen => if (caller_meta.state.share.screen) |s| s.format else continue,
                    .camera => caller_meta.state.share.camera orelse continue,
                };

                var session_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .border = .all(1),
                    .id_extra = (id.toInt() << 1) + @backingInt(kind),
                });
                defer session_box.deinit();

                const u = h.users.get(id.user_id).?;
                switch (kind) {
                    else => unreachable,
                    .screen => {
                        dvui.label(@src(), "{s} screenshare ({}x{}@{}, {t})", .{
                            u.display_name,
                            stream_format.config.width,
                            stream_format.config.height,
                            stream_format.config.fps,
                            stream_format.codec,
                        }, .{
                            .id_extra = (id.toInt() << 1) + @backingInt(kind),
                            .style = .window,
                        });
                    },
                    .camera => {
                        dvui.label(@src(), "{s} camera", .{u.display_name}, .{
                            .id_extra = (id.toInt() << 1) + @backingInt(kind),
                            .style = .window,
                        });
                    },
                }

                if (dvui.button(@src(), "Watch", .{}, .{ .id_extra = (id.toInt() << 1) + @backingInt(kind) })) {
                    try ac.shareSessionJoin(core, id, kind, stream_format);
                }

                continue;
            };

            any_stream = true;

            if (stream.getFrontFrame()) |frame| {
                const mem_image = frame.image.toMemory();
                if (stream.ui_data == null) {
                    const texture: *dvui.Texture = try core.gpa.create(dvui.Texture);
                    errdefer core.gpa.destroy(texture);
                    texture.* = try .create(null, .{
                        .width = frame.width,
                        .height = frame.height,
                        .interpolation = .linear,
                        .format = switch (mem_image) {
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
                                .rgbx8888 => .rgbx_32,
                            },
                        },
                        .color_space = switch (mem_image.color()) {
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
                        },
                    });
                    stream.ui_data = .{
                        .context = vp,
                        .data = texture,
                        .deinit = deinitTexture,
                    };
                }
                const tex: *dvui.Texture = @ptrCast(@alignCast(stream.ui_data.?.data.?));
                switch (mem_image) {
                    .yuv_planar => |yuv| {
                        try tex.updatePlanar(&.{
                            .{ .pixels = yuv.y, .stride = yuv.y_stride },
                            .{ .pixels = yuv.cb, .stride = yuv.cb_stride },
                            .{ .pixels = yuv.cr, .stride = yuv.cr_stride },
                        });
                    },
                    .yuv_packed => |yuv| {
                        try tex.updatePlanar(&.{
                            .{ .pixels = yuv.data, .stride = yuv.stride },
                        });
                    },
                    .nv12 => |nv12| {
                        try tex.updatePlanar(&.{
                            .{ .pixels = nv12.y, .stride = nv12.y_stride },
                            .{ .pixels = nv12.cbcr, .stride = nv12.cbcr_stride },
                        });
                    },
                    .rgb => |rgb| {
                        try tex.updatePlanar(&.{
                            .{ .pixels = rgb.pixels, .stride = rgb.stride },
                        });
                    },
                }
            }
        }
    }

    if (ac.screen != .off) {
        try vp.subviews.screen_preview.draw(core, .screen);
    }

    if (ac.camera != .off) {
        try vp.subviews.camera_preview.draw(core, .camera);
    }

    if (!any_stream) return;

    const timer_id = dvui.Id.extendId(null, @src(), 0);
    const millis_per_frame = std.time.ms_per_s / 60;
    const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
    const left = @as(i32, @intCast(@rem(millis, millis_per_frame)));
    const wait = 1000 * (millis_per_frame - left);
    dvui.timer(timer_id, wait);

    for (ac.callers.keys(), ac.callers.values(), 0..) |id, *caller, idx| {
        const extraf: f32 = @floatFromInt(idx);

        for (
            [2]?*Core.video.Stream{ caller.screen, caller.camera },
            [2]awebo.protocol.media.StreamKind{ .screen, .camera },
        ) |maybe_stream, kind| {
            const stream = maybe_stream orelse continue;

            const maybe_tex: ?*dvui.Texture = tex: {
                if (stream.decoder.ctx == null) {
                    break :tex null;
                }
                const ui = stream.ui_data orelse {
                    std.log.debug("no texture yet", .{});
                    break :tex null;
                };
                break :tex @ptrCast(@alignCast(ui.data.?));
            };

            const preview_width_pixels: u32 = 160 * 3;
            const preview_height_pixels: u32 = preview_height: {
                const video_width: u32, const video_height: u32 = video_size: {
                    const caller_meta = h.client.callers.get(id).?;
                    switch (kind) {
                        .screen => if (caller_meta.state.share.screen) |screen| {
                            break :video_size .{ screen.format.config.width, screen.format.config.height };
                        },
                        .camera => if (caller_meta.state.share.camera) |camera| {
                            break :video_size .{ camera.config.width, camera.config.height };
                        },
                        .voice => unreachable,
                        .reserved => unreachable,
                    }
                    if (maybe_tex) |tex| break :video_size .{ tex.width, tex.height };
                    break :video_size .{ 1920, 1080 };
                };
                break :preview_height preview_width_pixels *| video_height / video_width;
            };

            const w = dvui.floatingWindow(@src(), .{}, .{
                .id_extra = (id.toInt() << 1) + @backingInt(kind),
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

            if (maybe_tex) |tex| {
                try dvui.renderTexture(tex.*, w.wd.contentRectScale(), .{});
            } else {
                dvui.labelNoFmt(@src(), "LOADING", .{}, .{
                    .font = dvui.Font.theme(.title).larger(8),
                    .id_extra = (id.toInt() << 1) + @backingInt(kind),
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                });
            }

            if (dvui.button(@src(), "Close", .{}, .{
                .id_extra = (id.toInt() << 1) + @backingInt(kind),
                .gravity_x = 1,
                .gravity_y = 0,
            })) {
                try ac.shareSessionLeave(core, caller, id, kind);
            }

            const u = h.users.get(id.user_id).?;
            dvui.label(@src(), "{s} {t}", .{ u.display_name, kind }, .{
                .id_extra = (id.toInt() << 1) + @backingInt(kind),
                .gravity_x = 1,
                .gravity_y = 1,
            });
        }
    }
}

fn deinitTexture(gpa: Allocator, vp: ?*anyopaque, tex: ?*anyopaque) void {
    const voice: *VoicePanel = @ptrCast(@alignCast(vp.?));
    const texture_ptr: *dvui.Texture = @ptrCast(@alignCast(tex.?));
    const texture = texture_ptr.*;
    gpa.destroy(texture_ptr);
    voice.textureBin.append(gpa, texture) catch {
        std.log.warn("unable to collect texture for cleanup, leaking it!", .{});
    };
}

fn configureScreensharePopup(vp: *VoicePanel, ac: *Core.ActiveCall, core: *Core) void {
    var fw = dvui.floatingWindow(@src(), .{ .modal = true }, .{});
    defer fw.deinit();

    fw.dragAreaSet(dvui.windowHeader(.{
        .title = "Screenshare",
        .open_flag = &vp.show_screenshare_window,
    }));

    var vbox = dvui.box(@src(), .{ .dir = .vertical }, .{});
    defer vbox.deinit();

    {
        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{});
        defer hbox.deinit();

        dvui.labelNoFmt(@src(), "Resolution:", .{}, .{});
        const choice: dvui.DropdownChoice(Resolution) = .{ .choice = &vp.screen_config.resolution };
        if (dvui.dropdownEnum(@src(), Resolution, choice, .{}, .{})) {}
    }
    {
        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{});
        defer hbox.deinit();

        dvui.labelNoFmt(@src(), "FPS:", .{}, .{});
        const choice: dvui.DropdownChoice(Fps) = .{ .choice = &vp.screen_config.fps };
        if (dvui.dropdownEnum(@src(), Fps, choice, .{}, .{})) {}
    }

    const display: ?u32 = if (!Core.ScreenCapture.supports_os_picker) blk: {
        core.screen_capture.os.mutex.lock(core.io) catch |err| switch (err) {
            error.Canceled => return,
        };
        defer core.screen_capture.os.mutex.unlock(core.io);

        const entries = core.screen_capture.os.outputs.values();
        {
            var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{});
            defer hbox.deinit();

            dvui.labelNoFmt(@src(), "Display:", .{}, .{});
            const choice: dvui.DropdownChoice(u32) = .{ .choice = &vp.screen_config.display_idx };
            const selected_index = vp.screen_config.display_idx;

            if (entries.len != 0) {
                var dd: dvui.DropdownWidget = undefined;
                dd.init(@src(), .{
                    .selected_index = selected_index,
                    .label = entries[selected_index].name orelse "loading...",
                }, .{});

                if (dd.dropped()) {
                    for (entries, 0..) |e, i| {
                        if (dd.addChoiceLabel(e.name orelse "loading...")) {
                            switch (choice) {
                                inline else => |ch| ch.* = @intCast(i),
                            }
                        }
                    }
                }

                dd.deinit();
            } else {
                dvui.labelNoFmt(@src(), "LOADING", .{}, .{});
            }
        }

        if (entries.len >= vp.screen_config.display_idx) {
            const desc = entries[vp.screen_config.display_idx].description orelse "loading...";
            dvui.labelNoFmt(@src(), desc, .{}, .{});
        }

        break :blk vp.screen_config.display_idx;
    } else null;

    _ = dvui.separator(@src(), .{ .expand = .horizontal });

    {
        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{});
        defer hbox.deinit();

        if (dvui.button(@src(), "Cancel", .{}, .{})) vp.show_screenshare_window = false;

        const confirm_text = if (Core.ScreenCapture.supports_os_picker)
            "Select Display or Window"
        else
            "Start Sharing";

        if (dvui.button(@src(), confirm_text, .{}, .{})) {
            vp.show_screenshare_window = false;

            const width: u16, const height: u16 = switch (vp.screen_config.resolution) {
                .@"1440p" => .{ 2560, 1440 },
                .@"1080p" => .{ 1920, 1080 },
                .@"720p" => .{ 1280, 720 },
            };

            const fps: u8 = switch (vp.screen_config.fps) {
                .@"30" => 30,
                .@"60" => 60,
            };

            ac.screenshareBegin(core, .{
                .width = width,
                .height = height,
                .fps = fps,
            }, display) catch @panic("TODO");
        }
    }
}

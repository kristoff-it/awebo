const VoicePanel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const dvui = @import("dvui");
const proto = @import("../../../proto.zig");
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

    const h = core.getHost(core.active_host.?).?;
    const ac = switch (core.active_call) {
        .none => {
            dvui.labelNoFmt(@src(), "Join this voice channel to see video controls.", .{}, .{});
            return;
        },
        .connecting => |*connecting| {
            if (h.active_channel.? != connecting.channel_id) {
                dvui.labelNoFmt(@src(), "Join this voice channel to see video controls.", .{}, .{});
            }
            return;
        },
        .connected => |*c| c,
    };
    if (h.active_channel.? != ac.channel_id) {
        dvui.labelNoFmt(@src(), "Join this voice channel to see video controls.", .{}, .{});
        return;
    }

    const webcam_label = if (ac.sharing_camera == .off) "Webcam ON" else "Webcam OFF";
    if (dvui.button(@src(), webcam_label, .{}, .{})) {
        switch (ac.sharing_camera) {
            .off => try core.putEvent(.camera_share_begin),
            .requesting_permission, .sharing => try core.putEvent(.camera_share_end),
        }
    }

    const screenshare_label = if (ac.sharing_screen == .off) "Screenshare ON" else "Screenshare OFF";
    if (dvui.button(@src(), screenshare_label, .{}, .{})) {
        switch (ac.sharing_screen) {
            .off => vp.show_screenshare_window = true,
            .requesting_permission, .sharing => try core.putEvent(.screen_share_end),
        }
    }

    if (vp.show_screenshare_window) {
        try vp.configureScreensharePopup(core);
    }

    var any_stream = false;

    if (ac.sharing_screen != .off and !vp.subviews.screen_preview.visible) {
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
    if (ac.sharing_camera != .off and !vp.subviews.camera_preview.visible) {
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

    const self_client_id: proto.client.Id = .{
        .user_id = h.self_user_id,
        .slot = switch (h.connection) {
            .active => |a| a.client_slot,
            else => @fromBackingInt(0), // TODO
        },
    };

    var it = h.iterateCallers(ac.channel_id);
    while (it.next(h)) |caller| {
        if (caller.client_id == self_client_id) continue;

        for (
            @as([2]?proto.media.Format, .{ caller.sharing_screen, caller.sharing_camera }),
            @as([2]proto.media.StreamKind.Video, .{ .screen, .camera }),
        ) |maybe_format, kind| {
            const maybe_stream = ac.video_streams.get(.{
                .client_id = caller.client_id,
                .kind = kind.toStreamKind(),
            });

            const format = maybe_format orelse {
                std.debug.assert(maybe_stream == null);
                continue;
            };

            const stream = maybe_stream orelse {
                var session_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .border = .all(1),
                    .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind),
                });
                defer session_box.deinit();

                const user_display = h.getUserDisplay(caller.client_id.user_id).?;
                switch (kind) {
                    .screen => {
                        dvui.label(@src(), "{s} screenshare ({}x{}@{}, {t})", .{
                            user_display.name,
                            format.config.width,
                            format.config.height,
                            format.config.fps,
                            format.codec,
                        }, .{
                            .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind),
                            .style = .window,
                        });
                    },
                    .camera => {
                        dvui.label(@src(), "{s} camera", .{user_display.name}, .{
                            .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind),
                            .style = .window,
                        });
                    },
                }

                if (dvui.button(@src(), "Watch", .{}, .{ .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind) })) {
                    try core.putEvent(.{ .share_session_join = .{
                        .client_id = caller.client_id,
                        .kind = kind.toStreamKind(),
                    } });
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
                                .rgba8888 => .rgba_32,
                                .rgbx8888 => .rgbx_32,
                                .abgr8888 => .abgr_32,
                                .xbgr8888 => .xbgr_32,
                                .argb8888 => .argb_32,
                                .xrgb8888 => .xrgb_32,
                                .bgr888 => .bgr_24,
                                .rgb888 => .rgb_24,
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

    if (ac.sharing_screen != .off) {
        try vp.subviews.screen_preview.draw(core, .screen);
    }

    if (ac.sharing_camera != .off) {
        try vp.subviews.camera_preview.draw(core, .camera);
    }

    if (!any_stream) return;

    const timer_id = dvui.Id.extendId(null, @src(), 0);
    const millis_per_frame = std.time.ms_per_s / 60;
    const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
    const left = @as(i32, @intCast(@rem(millis, millis_per_frame)));
    const wait = 1000 * (millis_per_frame - left);
    dvui.timer(timer_id, wait);

    it = h.iterateCallers(ac.channel_id);
    var pos_offset: f32 = 0;
    while (it.next(h)) |caller| : (pos_offset += 0.5) {
        if (caller.client_id == self_client_id) {
            continue;
        }

        for (
            @as([2]?proto.media.Format, .{ caller.sharing_screen, caller.sharing_camera }),
            @as([2]proto.media.StreamKind.Video, .{ .screen, .camera }),
        ) |maybe_format, kind| {
            const stream = ac.video_streams.get(.{
                .client_id = caller.client_id,
                .kind = kind.toStreamKind(),
            }) orelse continue;
            const format = maybe_format.?;

            const maybe_tex: ?*dvui.Texture = tex: {
                const ui = stream.ui_data orelse {
                    std.log.debug("no texture yet", .{});
                    break :tex null;
                };
                break :tex @ptrCast(@alignCast(ui.data.?));
            };

            const preview_width_pixels: u32 = 160 * 3;
            const preview_height_pixels: u32 = preview_height: {
                const width = format.config.width;
                const height = format.config.height;
                break :preview_height preview_width_pixels *| height / width;
            };

            const w = dvui.floatingWindow(@src(), .{ .resize = .preserve_aspect_ratio }, .{
                .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind),
                .gravity_x = 1.0 - pos_offset,
                .gravity_y = 1.0 - pos_offset,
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
                    .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind),
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                });
            }

            if (dvui.button(@src(), "Close", .{}, .{
                .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind),
                .gravity_x = 1,
                .gravity_y = 0,
            })) {
                try core.putEvent(.{ .share_session_leave = .{
                    .client_id = caller.client_id,
                    .kind = kind.toStreamKind(),
                } });
            }

            const user_display = h.getUserDisplay(caller.client_id.user_id).?;
            dvui.label(@src(), "{s} {t}", .{ user_display.name, kind }, .{
                .id_extra = (caller.client_id.toInt() << 1) + @backingInt(kind),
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

fn configureScreensharePopup(vp: *VoicePanel, core: *Core) !void {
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

            try core.putEvent(.{ .screen_share_begin = .{
                .config = .{ .width = width, .height = height, .fps = fps },
                .display_index = display,
            } });
        }
    }
}

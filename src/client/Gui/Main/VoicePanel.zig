const VoicePanel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const dvui = @import("dvui");
const proto = @import("../../../proto.zig");
const Core = @import("../../Core.zig");
const VideoStreamWindow = @import("VideoStreamWindow.zig");

const Resolution = enum { source, @"1440p", @"1080p", @"720p" };
const Fps = enum { @"5", @"15", @"30", @"60" };

textureBin: std.ArrayList(dvui.Texture) = .empty,
show_screenshare_window: bool = false,
screen_config: struct {
    resolution: Resolution = .@"1080p",
    fps: Fps = .@"30",
    display_idx: u32 = 0,
} = .{},
camera_preview: VideoStreamWindow = .init(0),
screen_preview: VideoStreamWindow = .init(1),
streams: std.array_hash_map.Auto(proto.media.StreamId, VideoStreamWindow) = .empty,
next_video_stream_id: u32 = 2,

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

    if (ac.sharing_screen != .off and !vp.screen_preview.visible) {
        var session_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .border = .all(1),
        });
        defer session_box.deinit();
        dvui.label(@src(), "screen preview", .{}, .{});
        if (dvui.button(@src(), "Watch", .{}, .{})) {
            vp.screen_preview.visible = true;
        }
    }
    if (ac.sharing_camera != .off and !vp.camera_preview.visible) {
        var session_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .border = .all(1),
        });
        defer session_box.deinit();
        dvui.label(@src(), "camera preview", .{}, .{});
        if (dvui.button(@src(), "Watch", .{}, .{})) {
            vp.camera_preview.visible = true;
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
            const stream_id: proto.media.StreamId = .{
                .client_id = caller.client_id,
                .kind = kind.toStreamKind(),
            };

            const format = maybe_format orelse {
                std.debug.assert(!ac.video_streams.contains(stream_id));
                continue;
            };

            if (ac.video_streams.contains(stream_id)) {
                const gop = try vp.streams.getOrPut(core.gpa, stream_id);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .init(vp.next_video_stream_id);
                    vp.next_video_stream_id += 1;
                }
            } else {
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
            }
        }
    }

    if (vp.streams.count() == 0 and
        ac.sharing_screen == .off and
        ac.sharing_camera == .off)
    {
        return;
    }

    const timer_id = dvui.Id.extendId(null, @src(), 0);
    const millis_per_frame = std.time.ms_per_s / 60;
    const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
    const left = @as(i32, @intCast(@rem(millis, millis_per_frame)));
    const wait = 1000 * (millis_per_frame - left);
    dvui.timer(timer_id, wait);

    if (ac.sharing_screen != .off) {
        try vp.screen_preview.draw(core, .{
            .caller_display_name = h.getUserDisplay(h.self_user_id).?.name,
            .stream_kind = .screen,
            .is_preview = true,
            .source = .{ .capture = &core.screen_capture.vc },
        });
    }

    if (ac.sharing_camera != .off) {
        try vp.camera_preview.draw(core, .{
            .caller_display_name = h.getUserDisplay(h.self_user_id).?.name,
            .stream_kind = .camera,
            .is_preview = true,
            .source = .{ .capture = &core.webcam_capture.vc },
        });
    }

    var index: usize = 0;
    while (index < vp.streams.count()) {
        const stream_id = vp.streams.keys()[index];
        const stream_window = &vp.streams.values()[index];

        const stream = ac.video_streams.get(stream_id) orelse {
            // This stream no longer exists, so we should delete its window too.
            stream_window.deinit();
            vp.streams.swapRemoveAt(index);
            continue;
        };

        index += 1; // for next time

        try stream_window.draw(core, .{
            .caller_display_name = h.getUserDisplay(stream_id.client_id.user_id).?.name,
            .stream_kind = switch (stream_id.kind) {
                .camera => .camera,
                .screen => .screen,
                .voice => unreachable,
                .reserved => unreachable,
            },
            .is_preview = false,
            .source = .{ .stream = stream },
        });
        if (!stream_window.visible) {
            try core.putEvent(.{ .share_session_leave = stream_id });
        }
    }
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
        try core.screen_capture.os.mutex.lock(core.io);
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

            const display_width: u32, const display_height: u32 = display_size: {
                const index = display orelse break :display_size .{ 1920, 1080 };
                try core.screen_capture.os.mutex.lock(core.io);
                defer core.screen_capture.os.mutex.unlock(core.io);
                break :display_size core.screen_capture.os.outputs.values()[index].size;
            };

            const height: u16 = switch (vp.screen_config.resolution) {
                .source => std.math.lossyCast(u16, display_height),
                .@"1440p" => 1440,
                .@"1080p" => 1080,
                .@"720p" => 720,
            };
            const width: u16 = std.math.lossyCast(u16, height *| display_width / @max(display_height, 1));

            const fps: u8 = switch (vp.screen_config.fps) {
                .@"5" => 5,
                .@"15" => 15,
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

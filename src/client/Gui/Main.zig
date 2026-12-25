const Main = @This();

const std = @import("std");
const assert = std.debug.assert;
const dvui = @import("dvui");
const Host = @import("../Host.zig");
const HostBar = @import("Main/HostBar.zig");
const ChannelList = @import("Main/ChannelList.zig");
const HomePanel = @import("Main/HomePanel.zig");
const ChatPanel = @import("Main/ChatPanel.zig");
const VoicePanel = @import("Main/VoicePanel.zig");
const VideoStreamWindow = @import("Main/VideoStreamWindow.zig");
const Gui = @import("../Gui.zig");
const Core = @import("../Core.zig");
const proto = @import("../../proto.zig");

camera_preview_window: ?VideoStreamWindow,
screen_preview_window: ?VideoStreamWindow,
video_stream_windows: std.array_hash_map.Auto(proto.media.StreamId, VideoStreamWindow),
next_video_window_id: u32,

subviews: struct {
    host_bar: HostBar,
    channel_list: ChannelList,
    home_panel: HomePanel,
    chat_panel: ChatPanel,
    voice_panel: VoicePanel,
},

pub const init: Main = .{
    .camera_preview_window = null,
    .screen_preview_window = null,
    .video_stream_windows = .empty,
    .next_video_window_id = 0,
    .subviews = .{
        .host_bar = .{},
        .channel_list = .{},
        .home_panel = .{},
        .chat_panel = .{},
        .voice_panel = .{},
    },
};

pub fn draw(main: *Main, core: *Core, active_scene: *Gui.ActiveScene) !void {
    if (core.active_host == null) {
        std.debug.assert(core.hosts.items.len > 0);
        core.active_host = @fromBackingInt(0);
    }
    const h = core.getHost(core.active_host.?).?;
    const frozen: bool = switch (h.connection) {
        .active => |a| !a.synced,
        else => true,
    };

    try main.updateVideoStreamWindows(core);
    try main.drawVideoStreams(core, .floating);

    if (core.error_messages.items.len > 0) {
        const fw = dvui.floatingWindow(@src(), .{ .modal = true }, .{
            .padding = dvui.Rect.all(10),
        });
        defer fw.deinit();

        fw.dragAreaSet(dvui.windowHeader(.{
            .title = "Error Message(s)",
        }));

        const vbox = dvui.box(@src(), .{ .dir = .vertical }, .{});
        defer vbox.deinit();

        for (core.error_messages.items, 0..) |msg, idx| {
            dvui.labelNoFmt(@src(), msg, .{}, .{
                .id_extra = idx,
            });
        }

        if (dvui.button(@src(), "OK", .{}, .{})) {
            core.error_messages.clearRetainingCapacity();
        }
    }

    main.subviews.host_bar.draw(core);

    {
        var vbox = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
        });
        defer vbox.deinit();

        if (frozen) {
            var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .background = true,
            });
            defer bar.deinit();

            switch (h.connection) {
                .none => {},
                .attempting => {
                    dvui.labelNoFmt(@src(), "connecting", .{}, .{ .gravity_x = 0.5 });
                },
                .failed => |retry_time| {
                    {
                        const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
                        const left = @as(i32, @intCast(@rem(millis, 1000)));
                        if (dvui.timerDoneOrNone(bar.data().id)) dvui.timer(bar.data().id, 100 * (1000 - left));
                    }

                    {
                        const left_s = @divCeil(retry_time -| core.now(), std.time.ns_per_s);
                        dvui.label(@src(), "reconnecting in {d}s", .{left_s}, .{
                            .gravity_x = 0.5,
                            .color_text = .yellow,
                        });
                    }
                },
                .active => |active| {
                    std.debug.assert(!active.synced); // otherwise `frozen` would be `false`
                    dvui.labelNoFmt(@src(), "synchronizing", .{}, .{ .gravity_x = 0.5 });
                },
            }
        }

        {
            var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .both,
                .background = true,
            });
            defer hbox.deinit();
            try main.subviews.channel_list.draw(core, active_scene);
            if (h.active_channel) |ac| {
                const inner_vbox = dvui.box(@src(), .{ .dir = .vertical }, .{
                    .expand = .both,
                });
                defer inner_vbox.deinit();
                {
                    const streams_box = dvui.flexbox(@src(), .{
                        .justify_content = .start,
                        .border_collapse = .{ .x = 12, .y = 12 },
                    }, .{
                        .gravity_y = 0.0,
                        .gravity_x = 0.5,
                        .expand = .horizontal,
                        .background = true,
                        //.color_fill = .{ .r = 0x10, .g = 0x10, .b = 0x10 },
                        .style = .window,
                    });
                    defer streams_box.deinit();
                    try main.drawVideoStreams(core, .fixed);
                }
                switch (h.getChannel(ac).?.per_kind) {
                    .chat => try main.subviews.chat_panel.draw(core, frozen),
                    .voice => try main.subviews.voice_panel.draw(
                        core,
                        if (main.camera_preview_window) |*preview| &preview.visible else null,
                        if (main.screen_preview_window) |*preview| &preview.visible else null,
                    ),
                }
            }
        }
    }
}

fn updateVideoStreamWindows(main: *Main, core: *Core) std.mem.Allocator.Error!void {
    switch (core.active_call) {
        .none, .connecting => {
            // Not in a call, deinit all video streams!
            for (main.video_stream_windows.values()) |*stream_window| {
                stream_window.deinit();
            }
            main.video_stream_windows.clearRetainingCapacity();
            // (and previews too!)
            if (main.camera_preview_window) |*preview_window| {
                preview_window.deinit();
                main.camera_preview_window = null;
            }
            if (main.screen_preview_window) |*preview_window| {
                preview_window.deinit();
                main.screen_preview_window = null;
            }
        },
        .connected => |*ac| {
            // Remove windows for any streams we have stopped watching:
            var index: usize = 0;
            while (index < main.video_stream_windows.count()) {
                const stream_id = main.video_stream_windows.keys()[index];
                if (!ac.video_streams.contains(stream_id)) {
                    const stream_window = &main.video_stream_windows.values()[index];
                    stream_window.deinit();
                    main.video_stream_windows.swapRemoveAt(index);
                } else {
                    index += 1;
                }
            }
            // Create windows for any streams we have started watching:
            if (main.video_stream_windows.count() < ac.video_streams.count()) {
                try main.video_stream_windows.ensureTotalCapacity(core.gpa, ac.video_streams.count());
                for (ac.video_streams.keys()) |stream_id| {
                    const gop = main.video_stream_windows.getOrPutAssumeCapacity(stream_id);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = .init(main.next_video_window_id);
                        main.next_video_window_id += 1;
                    }
                }
            }
            // Also update camera and screen streams:
            if (ac.sharing_camera != .off and main.camera_preview_window == null) {
                main.camera_preview_window = .init(main.next_video_window_id);
                main.next_video_window_id += 1;
            } else if (ac.sharing_camera == .off and main.camera_preview_window != null) {
                main.camera_preview_window.?.deinit();
                main.camera_preview_window = null;
            }
            if (ac.sharing_screen != .off and main.screen_preview_window == null) {
                main.screen_preview_window = .init(main.next_video_window_id);
                main.next_video_window_id += 1;
            } else if (ac.sharing_screen == .off and main.screen_preview_window != null) {
                main.screen_preview_window.?.deinit();
                main.screen_preview_window = null;
            }
        },
    }
}
fn drawVideoStreams(main: *Main, core: *Core, position: VideoStreamWindow.Position) std.Io.Cancelable!void {
    const ac = switch (core.active_call) {
        .none, .connecting => {
            assert(main.camera_preview_window == null);
            assert(main.screen_preview_window == null);
            assert(main.video_stream_windows.count() == 0);
            return;
        },
        .connected => |*ac| ac,
    };
    const ac_host: *Host = core.getHost(ac.host_id).?; // the host must exist in order to be in a call
    const self_client_id = ac_host.activeClientId().?; // the host must be connected in order to be in a call
    const self_display_name: []const u8 = name: {
        if (ac_host.getUserDisplay(self_client_id.user_id)) |display| {
            break :name display.name;
        } else {
            break :name "(unknown)";
        }
    };

    var max_fps: u16 = 0;

    if (main.camera_preview_window) |*video_window| {
        try video_window.draw(core, .{
            .caller_display_name = self_display_name,
            .stream_kind = .camera,
            .is_preview = true,
            .source = .{ .capture = &core.webcam_capture.vc },
        }, position);
        if (video_window.visible) {
            max_fps = @max(max_fps, core.webcam_capture.vc.active.?.format.config.fps);
        }
    }
    if (main.screen_preview_window) |*video_window| {
        try video_window.draw(core, .{
            .caller_display_name = self_display_name,
            .stream_kind = .screen,
            .is_preview = true,
            .source = .{ .capture = &core.screen_capture.vc },
        }, position);
        if (video_window.visible) {
            max_fps = @max(max_fps, core.screen_capture.vc.active.?.format.config.fps);
        }
    }
    for (main.video_stream_windows.keys(), main.video_stream_windows.values()) |stream_id, *video_window| {
        const stream = ac.video_streams.get(stream_id).?;
        try video_window.draw(core, .{
            .caller_display_name = ac_host.getUserDisplay(stream_id.client_id.user_id).?.name,
            .stream_kind = switch (stream_id.kind) {
                .reserved => unreachable,
                .voice => unreachable,
                .camera => .camera,
                .screen => .screen,
            },
            .is_preview = false,
            .source = .{ .stream = stream },
        }, position);
        max_fps = @max(max_fps, stream.format.config.fps);
        if (!video_window.visible) {
            core.putEvent(.{ .share_session_leave = stream_id }) catch |err| switch (err) {
                else => |e| return e,
                error.Closed => unreachable, // we never close this queue
            };
        }
    }

    if (max_fps > 0) {
        // We drew at least one stream, so refresh the UI on its next frame.
        const timer_id = dvui.Id.extendId(null, @src(), 0);
        const millis_per_frame = std.time.ms_per_s / max_fps;
        const millis = @divFloor(dvui.frameTimeNS(), std.time.ns_per_ms);
        const left: i32 = @intCast(@rem(millis, millis_per_frame));
        const wait = 1000 * (millis_per_frame - left);
        dvui.timer(timer_id, wait);
    }
}

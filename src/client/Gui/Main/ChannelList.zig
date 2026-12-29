const ChannelList = @This();

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const dvui = @import("dvui");
const proto = @import("../../../proto.zig");
const Host = @import("../../Host.zig");
const Gui = @import("../../Gui.zig");
const Core = @import("../../Core.zig");
const VideoStreamWindow = @import("VideoStreamWindow.zig");
const widgets = @import("../widgets.zig");

show_new_chat: bool = false,
show_deny_popup: bool = false,
show_requesting_popup: bool = false,
debug: Debug = if (builtin.mode != .debug) {} else .{},

const Debug = if (builtin.mode != .debug) void else struct {
    window: bool = false,
    playback: bool = false,
    webcam: bool = false,
    webcam_preview: VideoStreamWindow = .init(std.math.maxInt(u32)),
};

pub fn draw(cl: *ChannelList, core: *Core, active_scene: *Gui.ActiveScene) !void {
    const host_id = core.active_host.?;
    const h = core.getHost(host_id).?;
    var box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .vertical,
    });
    defer box.deinit();

    try cl.newChatFloatingWindow(core, host_id, h);

    cl.hostName(core, h);
    try cl.channelList(core, core.active_host.?, h);
    try cl.joinedVoice(core);
    try cl.userbox(active_scene, h);
    if (cl.show_deny_popup) cl.denyPopup();
    if (cl.show_requesting_popup) cl.requestingPopup();
}

pub fn hostName(cl: *ChannelList, core: *Core, h: *Host) void {
    {
        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
        });
        defer hbox.deinit();

        var m = dvui.menu(@src(), .horizontal, .{
            .background = true,
            .expand = .horizontal,
        });
        defer m.deinit();

        if (Debug != void) {
            if (dvui.menuItemLabel(
                @src(),
                "Debug",
                .{ .submenu = true },
                .{ .expand = .none },
            )) |r| {
                var fw = dvui.floatingMenu(@src(), .{
                    .from = dvui.Rect.Natural.fromPoint(dvui.Point.Natural{
                        .x = r.x,
                        .y = r.y + r.h,
                    }),
                }, .{});
                defer fw.deinit();

                if (dvui.menuItemLabel(@src(), "New Chat", .{}, .{}) != null) {
                    cl.show_new_chat = true;
                    m.close();
                }
                if (dvui.menuItemLabel(@src(), "Awebo A/V Debug Window", .{}, .{}) != null) {
                    cl.debug.window = !cl.debug.window;
                    m.close();
                }
                if (dvui.menuItemLabel(@src(), "DVUI Debug Window", .{}, .{}) != null) {
                    dvui.toggleDebugWindow();
                    m.close();
                }
            }

            if (cl.debug.window) cl.renderAVDebugWindow(core);
        }

        dvui.labelNoFmt(@src(), h.name, .{}, .{
            .gravity_x = 0.5,
            .font = dvui.Font.theme(.title).larger(2),
        });
    }
    _ = dvui.separator(@src(), .{ .expand = .horizontal });
}

/// This function only draws the window if it is actually meant to be visible, so should be called
/// on every frame.
fn newChatFloatingWindow(cl: *ChannelList, core: *Core, host_id: Host.Id, host: *Host) !void {
    const io = core.io;

    const status_msg: ?[]const u8 = status_msg: {
        try core.channel_create.mutex.lock(io);
        defer core.channel_create.mutex.unlock(io);
        break :status_msg switch (core.channel_create.status) {
            .none => switch (cl.show_new_chat) {
                true => null,
                false => return, // nothing to show!
            },
            .pending => "pending...",
            .rate_limit => "rate limited",
            .no_permission => "no permission",
            .name_taken => "name already taken",
        };
    };

    const fw = dvui.floatingWindow(@src(), .{ .modal = true }, .{
        .padding = dvui.Rect.all(10),
    });
    defer fw.deinit();

    {
        var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
        });
        defer box.deinit();
        if (dvui.button(@src(), "X", .{}, .{
            .expand = .vertical,
        })) {
            cl.show_new_chat = false;
            try core.channel_create.mutex.lock(io);
            defer core.channel_create.mutex.unlock(io);
            core.channel_create.status = .none;
        }
        dvui.labelNoFmt(@src(), "Create new Chat", .{}, .{
            .gravity_x = 0.5,
            .font = dvui.Font.theme(.title).larger(2),
            .expand = .horizontal,
        });
    }
    _ = dvui.separator(@src(), .{ .expand = .horizontal });
    dvui.labelNoFmt(@src(), "Choose a name for the new chat channel.", .{}, .{
        .gravity_x = 0.5,
        .expand = .horizontal,
    });

    if (status_msg) |msg| {
        dvui.labelNoFmt(@src(), msg, .{}, .{
            .gravity_x = 0.5,
            .expand = .horizontal,
        });
    } else {
        _ = dvui.spacer(@src(), .{});
    }

    var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_y = 1,
        .expand = .horizontal,
    });
    defer box.deinit();

    const clicked = dvui.button(@src(), "Create", .{}, .{
        .gravity_x = 1,
        .margin = .{ .x = 0, .y = 4, .w = 4, .h = 4 },
        // .corner_radius = .{ .x = 0, .y = 5, .w = 5, .h = 0 },
        .background = true,
        .border = dvui.Rect.all(1),
        .expand = .vertical,
    });

    var in = dvui.textEntry(@src(), .{}, .{
        .expand = .horizontal,
        .margin = .{ .x = 4, .y = 4, .w = 0, .h = 4 },
        // .corner_radius = .{ .x = 5, .y = 0, .w = 0, .h = 5 },
        // .color_fill = .{ .name = .fill_window },
    });
    defer in.deinit();

    var enter_pressed = false;
    for (dvui.events()) |*e| {
        if (!in.matchEvent(e))
            continue;

        if (e.evt == .key and e.evt.key.code == .enter and e.evt.key.action == .down) {
            e.handled = true;
            enter_pressed = true;
        }

        if (!e.handled) {
            in.processEvent(e);
        }
    }

    if (clicked or enter_pressed) submit: {
        const name = std.mem.trim(u8, in.getText(), " \t\n\r");
        if (name.len == 0) break :submit;

        const origin = core.newPacketNonce();

        try core.sendToHost(host, .{ .channel_create = .{
            .kind = .chat,
            .name = name,
            .origin = origin,
        } });

        try core.channel_create.mutex.lock(io);
        defer core.channel_create.mutex.unlock(io);

        core.channel_create.status = .{ .pending = .{
            .host = host_id,
            .origin = origin,
        } };

        cl.show_new_chat = false;
        in.len = 0;
    }
}

fn channelList(cl: *ChannelList, core: *Core, host_id: Host.Id, h: *Host) !void {
    var list_scroll = dvui.scrollArea(
        @src(),
        .{},
        .{
            .expand = .both,
            // .color_fill = .{ .name = .fill_window },
        },
    );
    defer list_scroll.deinit();

    var menu = dvui.menu(
        @src(),
        .vertical,
        .{
            .expand = .both,
            .min_size_content = .{ .w = 250 },
            .background = true,
            .margin = .{ .x = 8, .w = 8 },
            // .color_fill = .{ .name = .fill },
        },
    );
    defer menu.deinit();
    for (h.channels.items, 0..) |*channel, idx| {
        switch (channel.per_kind) {
            .chat => |*chat| {
                const item = dvui.menuItem(@src(), .{}, .{
                    .gravity_x = 0,
                    .id_extra = idx,
                    .expand = .horizontal,
                });
                defer item.deinit();

                if (item.activated) {
                    // Save newest loaded message
                    if (h.active_channel) |old_chat_id| {
                        const old_chat = h.getChannel(old_chat_id).?;
                        if (old_chat.per_kind == .chat) {
                            old_chat.per_kind.chat.last_newest = if (core.message_window.latest()) |l|
                                .next(l.id.uid())
                            else
                                .max;
                        }
                    }

                    // Reset message window and set new channel
                    h.active_channel = channel.id;
                    core.message_window.reset(core.gpa);

                    // Replace messages in the message window
                    var rs = h.qs.select_chat_history.run(@src(), h.db, .{
                        .below_uid = chat.last_newest,
                        .channel = channel.id,
                        .limit = 64,
                    });
                    std.log.debug("loadig from last newest {}", .{chat.last_newest});

                    while (rs.next()) |r| {
                        std.log.debug("loading message {}", .{r.get(.uid)});
                        const kind = r.get(.kind);
                        switch (kind) {
                            .missing_messages_older, .missing_messages_newer => break,
                            else => {},
                        }
                        std.log.debug("continuinig {}", .{r.get(.uid)});
                        core.message_window.backfill(core.gpa, .{
                            .id = r.get(.uid),
                            .origin = r.get(.origin),
                            .created = r.get(.created),
                            .update_uid = r.get(.update_uid),
                            .kind = kind,
                            .author = r.get(.author),
                            .text = try r.text(core.gpa, .body),
                        }) catch @panic("oom");
                    }
                }

                const active = if (h.active_channel) |ac|
                    ac == channel.id
                else
                    false;

                if (active) {
                    // item.wd.options.color_fill = .{ .name = .fill_press };
                    item.wd.options.background = true;
                    // try item.drawBackground(.{});
                }

                dvui.labelNoFmt(@src(), channel.name, .{}, .{
                    .font = dvui.Font.theme(.title).larger(4),
                    .id_extra = idx,
                });
            },
            .voice => try cl.renderVoiceChannel(core, host_id, h, channel, idx),
        }
    }
}

fn renderVoiceChannel(cl: *ChannelList, core: *Core, host_id: Host.Id, h: *Host, v: *const Host.Channel, idx: usize) !void {
    {
        var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = idx,
            .expand = .horizontal,
        });
        defer box.deinit();

        const in_this_call: bool = switch (core.active_call) {
            .none => false,
            .connecting => |*ac| ac.host_id == host_id and ac.channel_id == v.id,
            .connected => |*ac| ac.host_id == host_id and ac.channel_id == v.id,
        };
        if (!in_this_call) {
            const synced: bool = switch (h.connection) {
                .active => |c| c.synced,
                else => false,
            };
            const enabled: widgets.Enabled = if (synced) .on else .{
                .off = "disconnected from the host",
            };

            if (widgets.button(@src(), enabled, "Join", .{}, .{
                .id_extra = idx,
                .expand = .vertical,
                .gravity_x = 1,
                .margin = dvui.Rect.all(4),
            })) {
                switch (try core.callJoin(host_id, v.id)) {
                    .granted, .unknown => {},
                    .denied => cl.show_deny_popup = true,
                    .requesting => cl.show_requesting_popup = true,
                }
            }
        }

        {
            const item = dvui.menuItem(@src(), .{}, .{
                .gravity_x = 0,
                .id_extra = idx,
                .expand = .horizontal,
            });
            defer item.deinit();

            if (item.activated) {
                h.active_channel = v.id;
            }

            if (in_this_call) {
                // item.wd.options.color_fill = .{ .name = .fill };
                item.wd.options.background = true;
                // try item.drawBackground(.{});
            }
            dvui.labelNoFmt(@src(), v.name, .{}, .{
                .font = dvui.Font.theme(.title).larger(4),
                .id_extra = idx,
            });
        }
    }

    const members_menu = dvui.menu(@src(), .vertical, .{
        .id_extra = idx,
    });
    defer members_menu.deinit();

    var it = h.iterateCallers(v.id);
    while (it.next(h)) |caller| {
        const m = h.getUserDisplay(caller.client_id.user_id).?;
        const item = dvui.menuItem(@src(), .{}, .{
            .margin = .{ .x = 8, .w = 8 },
            .gravity_x = 0,
            .id_extra = caller.client_id.toInt(),
            .expand = .horizontal,
        });
        defer item.deinit();

        // const ctext = dvui.context(@src(), .{}, .{ .expand = .horizontal });
        // defer ctext.deinit();

        const box = dvui.box(@src(), .{ .dir = .horizontal }, .{});
        defer box.deinit();

        // if (ctext.activePoint()) |cp| {
        //     var fw2 = try dvui.floatingMenu(
        //         @src(),
        //         dvui.Rect.fromPoint(cp),
        //         .{
        //             .id_extra = idx,
        //         },
        //     );
        //     defer fw2.deinit();

        //     if (dvui.menuItemLabel(@src(), "Kick", .{}, .{
        //         .id_extra = idx,
        //         .expand = .horizontal,
        //     })) |_| blk: {
        //         dvui.menuGet().?.close();
        //         break :blk;
        //         //if (mid == h.client.user_id) {
        //         //    app.command(.{ .ui = .call_leave });
        //         //} else {
        //         //    const vc_idx = for (
        //         //        v.members.slice(),
        //         //        0..,
        //         //    ) |vm, vc_idx| {
        //         //        if (vm == mid) break vc_idx;
        //         //    } else break :blk;

        //         //    _ = v.members.orderedRemove(vc_idx);
        //         //}
        //     }
        // }

        //  dvui.image(@src(), "zig favicon", m.avatar, .{
        //     .gravity_y = 0.5,
        //     .min_size_content = .{ .w = 20, .h = 20 },
        //     .id_extra = idx,
        // });

        const pending: bool = switch (core.active_call) {
            .connecting => true,
            .none, .connected => false,
        };

        const text_color: dvui.Color = text_color: {
            if (h.activeClientId()) |self_client_id| {
                if (caller.client_id == self_client_id and pending) {
                    break :text_color .gray;
                }
            }
            break :text_color .white;
        };

        const speaking: bool = switch (core.active_call) {
            .none, .connecting => false,
            .connected => |*ac| speaking: {
                if (ac.host_id != host_id) break :speaking false;
                if (ac.channel_id != v.id) break :speaking false;
                // We're in this voice channel!
                const self_client_id = h.activeClientId().?; // must be connected to the host in order to be in a call

                const threshold_ns = core.now() - 250 * std.time.ns_per_ms;
                if (caller.client_id == self_client_id) {
                    break :speaking ac.self_speaking_last_ns >= threshold_ns;
                }
                if (ac.voice_streams.get(caller.client_id)) |voice| {
                    break :speaking voice.speaking_last_ns >= threshold_ns;
                }
                break :speaking false;
            },
        };

        if (dvui.timerDoneOrNone(box.data().id)) {
            const millis_per_frame = 300;
            const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
            const left = @as(i32, @intCast(@rem(millis, millis_per_frame)));
            const wait = 1000 * (millis_per_frame - left);
            dvui.timer(box.data().id, wait);
        }

        dvui.label(@src(), "{s}{s}", .{
            m.name,
            if (caller.muted) " [M]" else "",
        }, .{
            .font = .theme(.title),
            .id_extra = caller.client_id.toInt(),
            .color_text = .{ .color = text_color },
            .background = true,
            .color_border = if (speaking) .{ .color = .yellow } else null,
            .border = .all(2),
        });
    }
}

fn joinedVoice(cl: *ChannelList, core: *Core) !void {
    _ = cl;
    const host_id: Host.Id, const channel_id: proto.channel.Id, const wip: bool = switch (core.active_call) {
        .none => return,
        .connecting => |*ac| .{ ac.host_id, ac.channel_id, true },
        .connected => |*ac| .{ ac.host_id, ac.channel_id, false },
    };

    const hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .margin = .{ .x = 8, .w = 8 },
    });
    defer hbox.deinit();

    {
        const vbox = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
        });
        defer vbox.deinit();

        dvui.labelNoFmt(@src(), if (wip) "Voice Connecting" else "Voice Connected", .{}, .{
            .font = dvui.Font.theme(.heading).larger(-2),
        });

        const host = core.getHost(host_id).?;
        const channel = host.getChannel(channel_id).?;

        dvui.label(@src(), "{s} / {s}", .{ channel.name, host.name }, .{
            .font = dvui.Font.theme(.body).larger(-2),
        });
    }

    const mute_label = switch (core.audio.capture_mute_state) {
        .muted => "Unmute",
        .unmuted => "Mute",
    };

    if (dvui.button(@src(), mute_label, .{}, .{ .expand = .vertical })) {
        try core.callSetMute(core.audio.capture_mute_state.not());
    }

    if (dvui.button(@src(), "Leave", .{}, .{ .expand = .vertical })) {
        try core.putEvent(.call_leave);
    }
}

fn userbox(cl: *ChannelList, active_scene: *Gui.ActiveScene, h: *Host) !void {
    _ = cl;

    var user_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        // x left, y top, w right, h bottom
        .padding = dvui.Rect.all(8),
        // .border = dvui.Rect.all(1),
        // .color_border = .{ .name = .text_press },
        // .color_fill = .{ .name = .fill_control },
    });
    defer user_box.deinit();

    const self_client_id = h.activeClientId() orelse return;
    const user_display = h.getUserDisplay(self_client_id.user_id) orelse return;
    // try dvui.image(@src(), "avatar", user.avatar, .{
    //     .gravity_y = 0,
    //     .gravity_x = 0.5,
    //     .min_size_content = .{ .w = 30, .h = 30 },
    //     .border = dvui.Rect.all(1),
    //     .background = true,
    //     .corner_radius = dvui.Rect.all(100),
    //     .color_border = .{ .name = .accent },
    // });

    {
        var text_box = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            // .color_fill = .{ .name = .fill_control },
        });
        defer text_box.deinit();

        dvui.labelNoFmt(@src(), user_display.name, .{}, .{
            .font = dvui.Font.theme(.heading).larger(-2),
            // x left, y top, w right, h bottom
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
        });

        dvui.labelNoFmt(@src(), "Online", .{}, .{
            // x left, y top, w right, h bottom
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
        });
    }

    if (dvui.button(@src(), "Settings", .{}, .{})) {
        active_scene.* = .user_settings;
    }
}

fn renderAVDebugWindow(cl: *ChannelList, core: *Core) void {
    const fw = dvui.floatingWindow(@src(), .{ .modal = false }, .{
        .padding = dvui.Rect.all(10),
    });
    defer fw.deinit();

    fw.dragAreaSet(dvui.windowHeader(.{
        .title = "Awebo A/V Debug",
        .open_flag = &cl.debug.window,
    }));

    const webcam_label = if (cl.debug.webcam) "Camera OFF" else "Camera ON";
    if (dvui.button(@src(), webcam_label, .{}, .{})) {
        if (cl.debug.webcam) {
            cl.debug.webcam = false;
            _ = core.webcam_capture.stopCapture(core);
        } else {
            cl.debug.webcam = true;
            _ = core.webcam_capture.startCapture(core) catch {};
        }
    }

    if (dvui.button(@src(), "Drop next incoming media packet", .{}, .{})) {
        @import("../../Core/network.zig").debug.drop_next_media_packets.store(1, .release);
    }

    if (dvui.button(@src(), "Drop next incoming 3 media packets", .{}, .{})) {
        @import("../../Core/network.zig").debug.drop_next_media_packets.store(3, .release);
    }

    if (cl.debug.webcam) {
        cl.debug.webcam_preview.draw(core, .{
            .caller_display_name = "DEBUG",
            .stream_kind = .camera,
            .is_preview = true,
            .source = .{ .capture = &core.webcam_capture.vc },
        }, .floating) catch |err| switch (err) {
            error.Canceled => core.io.recancel(),
        };
    }
}

fn denyPopup(cl: *ChannelList) void {
    var fw = dvui.floatingWindow(@src(), .{ .modal = true }, .{});
    defer fw.deinit();

    dvui.labelNoFmt(@src(),
        \\Awebo has no permission to access the microphone.
        \\Go to your OS settings and grant permission to be able to join a call.
    , .{}, .{});

    if (dvui.button(@src(), "OK", .{}, .{ .gravity_x = 0.5 })) {
        cl.show_deny_popup = false;
    }
}

fn requestingPopup(cl: *ChannelList) void {
    var fw = dvui.floatingWindow(@src(), .{ .modal = true }, .{});
    defer fw.deinit();

    dvui.labelNoFmt(@src(),
        \\There is an open OS window to grant Awebo access to your microphone.
        \\Grant permission before attempting to join a call.
    , .{}, .{});

    if (dvui.button(@src(), "OK", .{}, .{ .gravity_x = 0.5 })) {
        cl.show_requesting_popup = false;
    }
}

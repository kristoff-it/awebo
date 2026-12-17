const Main = @This();

const std = @import("std");
const dvui = @import("dvui");
const HostBar = @import("Main/HostBar.zig");
const ChannelList = @import("Main/ChannelList.zig");
const HomePanel = @import("Main/HomePanel.zig");
const ChatPanel = @import("Main/ChatPanel.zig");
const VoicePanel = @import("Main/VoicePanel.zig");
const Gui = @import("../Gui.zig");
const Core = @import("../Core.zig");

subviews: struct {
    host_bar: HostBar = .{},
    channel_list: ChannelList = .{},
    home_panel: HomePanel = .{},
    chat_panel: ChatPanel = .{},
    voice_panel: VoicePanel = .{},
} = .{},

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

        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .both,
            .background = true,
        });
        defer hbox.deinit();
        try main.subviews.channel_list.draw(core, active_scene);
        if (h.active_channel) |ac| {
            switch (h.getChannel(ac).?.per_kind) {
                .chat => try main.subviews.chat_panel.draw(core, frozen),
                .voice => try main.subviews.voice_panel.draw(core, frozen),
            }
        }
    }
}

pub fn deinit(main: *Main, gpa: std.mem.Allocator) void {
    main.subviews.voice_panel.textureBin.deinit(gpa);
}

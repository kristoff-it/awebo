const Gui = @This();

const std = @import("std");
const dvui = @import("dvui");
const Core = @import("Core.zig");

active_scene: ActiveScene = .main,
scenes: struct {
    main: @import("Gui/Main.zig"),
    settings: @import("Gui/Settings.zig"),
},

pub const init: Gui = .{
    // Assume that there's a host we should show when the application loads. If there are no hosts
    // we will automatically switch to `.add_host` in `draw`.
    .active_scene = .main,
    .scenes = .{
        .main = .init,
        .settings = .{},
    },
};

pub const ActiveScene = enum {
    main,
    user_settings,
    server_settings,
};

pub fn draw(gui: *Gui, core: *Core) !void {
    var main_box = dvui.box(
        @src(),
        .{ .dir = .horizontal },
        .{
            .expand = .both,
            .background = true,
        },
    );
    defer main_box.deinit();

    switch (gui.active_scene) {
        .main => try gui.scenes.main.draw(core, &gui.active_scene),
        .user_settings => gui.scenes.settings.draw(core, &gui.active_scene),
        .server_settings => @panic("TODO"),
    }
}

const Gui = @This();

const std = @import("std");
const dvui = @import("dvui");
const Core = @import("Core.zig");

active_scene: ActiveScene = .main,
scenes: struct {
    empty: @import("Gui/Empty.zig") = .{},
    main: @import("Gui/Main.zig") = .{},
    settings: @import("Gui/Settings.zig") = .{},
} = .{},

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

    if (core.hosts.items.len == 0) {
        try gui.scenes.empty.draw(core);
        return;
    }

    switch (gui.active_scene) {
        .main => try gui.scenes.main.draw(core, &gui.active_scene),
        .user_settings => gui.scenes.settings.draw(core, &gui.active_scene),
        else => @panic("TODO"),
    }
}

pub fn deinit(gui: *Gui, gpa: std.mem.Allocator) void {
    gui.scenes.main.deinit(gpa);
}

const HostBar = @This();

const std = @import("std");
const dvui = @import("dvui");
const Core = @import("../../Core.zig");
const Host = @import("../../Host.zig");
const awebby = @embedFile("appicon");

pub fn draw(
    hb: *HostBar,
    core: *Core,
    show_add_host: *bool,
) std.Io.Cancelable!void {
    _ = hb;

    const bar = dvui.scrollArea(
        @src(),
        .{},
        .{
            .expand = .vertical,
            // .color_fill = .{ .name = .fill_window },
        },
    );
    defer bar.deinit();

    const box = dvui.menu(
        @src(),
        .vertical,
        .{
            .expand = .vertical,
            .min_size_content = .{ .w = 40 },
            .background = true,
            .margin = .{ .x = 8, .w = 8 },
            .padding = .{ .y = 5, .h = 5 },
        },
    );
    defer box.deinit();

    for (core.hosts_by_id.keys()) |host_id| {
        const host = core.getHost(host_id).?;

        if (host.initial_connection) {
            // This host shouldn't be visible to the user yet.
            continue;
        }

        // TODO: this widget has some behavior I do not understand where if you hover over it and
        // then move your cursor away, in certain cases, the lighter background color persists---I
        // think because the widget retains focus? `focus_as_outline` seems to sort of work around
        // it, but this might be a bug in the widget which needs fixing upstream!
        const item = dvui.menuItem(@src(), .{ .focus_as_outline = true }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 48, .h = 48 },
            .max_size_content = .{ .w = 48, .h = 48 },
            .id_extra = @backingInt(host_id),
            .margin = .{ .y = 5 },
            .padding = .all(4),
            .background = core.active_host == host_id,
            .border = .all(1),
        });
        defer item.deinit();

        if (item.activated) {
            core.active_host = host_id;
        }

        _ = dvui.image(@src(), .{
            .source = .{ .imageFile = .{
                .bytes = awebby,
                .name = "server-logo",
            } },
        }, .{
            .id_extra = @backingInt(host_id),
            .gravity_y = 0.5,
            .gravity_x = 0.5,
            .expand = .ratio,
        });

        dvui.tooltip(
            @src(),
            .{ .active_rect = item.data().borderRectScale().r },
            "{s}",
            .{host.name},
            .{ .id_extra = @backingInt(host_id) },
        );

        const context = dvui.context(@src(), .{ .rect = item.data().borderRectScale().r }, .{
            .id_extra = @backingInt(host_id),
        });
        defer context.deinit();

        if (context.activePoint()) |context_point| {
            const context_menu = dvui.floatingMenu(@src(), .{ .from = .fromPoint(context_point) }, .{
                .id_extra = @backingInt(host_id),
            });
            defer context_menu.deinit();

            if ((dvui.menuItemLabel(@src(), "Delete", .{}, .{ .expand = .horizontal })) != null) {
                try core.putEvent(.{ .delete_host = host_id });
            }
        }
    }

    {
        const item = dvui.menuItem(@src(), .{ .focus_as_outline = true }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 48, .h = 48 },
            .max_size_content = .{ .w = 48, .h = 48 },
            .margin = .{ .y = 5 },
            .border = .all(1),
        });
        defer item.deinit();

        if (item.activated) {
            show_add_host.* = true;
        }

        dvui.labelNoFmt(@src(), "+", .{}, .{
            .font = .{ .size = 26 },
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .padding = .all(0),
        });
    }
}

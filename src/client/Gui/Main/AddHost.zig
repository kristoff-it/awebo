const AddHost = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const dvui = @import("dvui");
const awebo = @import("../../../awebo.zig");
const Core = @import("../../Core.zig");
const Host = @import("../../Host.zig");

const log = std.log.scoped(.@"gui/add_host");

status: union(enum) {
    closed,
    idle,
    failed: []const u8,
    pending: Host.Id,
},

pub const init: AddHost = .{
    .status = .closed,
};

pub fn draw(ah: *AddHost, core: *Core) !void {
    // If we are attempting to add a host, check on its status.
    switch (ah.status) {
        .closed, .idle, .failed => {},
        .pending => |host_id| if (core.getHost(host_id)) |host| {
            if (!host.initial_connection) {
                // We have successfully added the new host! Close the modal.
                ah.status = .closed;
            }
        } else {
            // The host was removed, which probably means it failed!
            if (core.host_add_error) |host_add_error| {
                ah.status = .{ .failed = host_add_error.message() };
            } else {
                ah.status = .idle;
            }
        },
    }

    if (ah.status == .closed) return;

    const fw = dvui.floatingWindow(@src(), .{
        .modal = true,
        .resize = .none,
    }, .{
        .padding = .all(10),
    });
    defer fw.deinit();

    fw.autoSize();

    {
        var is_open: bool = true;
        fw.dragAreaSet(dvui.windowHeader(.{
            .title = "Add server",
            .open_flag = &is_open,
        }));
        if (!is_open) {
            if (ah.status == .pending) {
                // Modal closed while adding a host, so delete that WIP host.
                try core.putEvent(.{ .delete_host = ah.status.pending });
            }
            ah.status = .closed;
        }
    }

    {
        const hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .both,
            .margin = .{ .x = 8, .y = 16, .w = 8, .h = 8 },
            .min_size_content = .{ .w = 500, .h = 0 },
        });
        defer hbox.deinit();

        {
            const vbox = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
            });
            defer vbox.deinit();

            var submit = false;

            const invite: []const u8 = invite: {
                var input = dvui.textEntry(
                    @src(),
                    .{ .placeholder = "Invite" },
                    .{ .expand = .horizontal },
                );
                defer input.deinit();
                if (input.enter_pressed) submit = true;
                break :invite input.textGet();
            };

            const username: []const u8 = username: {
                var input = dvui.textEntry(
                    @src(),
                    .{ .placeholder = "Username" },
                    .{ .expand = .horizontal },
                );
                defer input.deinit();
                if (input.enter_pressed) submit = true;
                break :username input.textGet();
            };

            const password: []const u8 = password: {
                var input = dvui.textEntry(@src(), .{ .placeholder = "Password", .password_char = "*" }, .{ .expand = .horizontal });
                defer input.deinit();
                if (input.enter_pressed) submit = true;
                break :password input.textGet();
            };

            const password_confirm: []const u8 = password_confirm: {
                var input = dvui.textEntry(@src(), .{ .placeholder = "Confirm Password", .password_char = "*" }, .{ .expand = .horizontal });
                defer input.deinit();
                if (input.enter_pressed) submit = true;
                break :password_confirm input.textGet();
            };

            if (dvui.button(@src(), "Register", .{}, .{
                .background = true,
                .border = .all(1),
                .margin = .{ .x = 4, .y = 8, .w = 4, .h = 4 },
                .expand = .horizontal,
            })) {
                submit = true;
            }

            if (submit) submit: {
                if (ah.status == .pending) {
                    // Don't interrupt the in-progress host add!
                    break :submit;
                }

                const invite_trimmed = std.mem.trim(u8, invite, " \t\n\r");
                if (invite_trimmed.len == 0) {
                    ah.status = .{ .failed = "missing invite" };
                    break :submit;
                }

                const username_trimmed = std.mem.trim(u8, username, " \t\n\r");
                if (username_trimmed.len == 0) {
                    ah.status = .{ .failed = "missing username" };
                    break :submit;
                }

                if (password.len == 0) {
                    ah.status = .{ .failed = "missing password" };
                    break :submit;
                }

                if (!std.mem.eql(u8, password, password_confirm)) {
                    ah.status = .{ .failed = "passwords do not match" };
                    break :submit;
                }

                const gpa = core.gpa;
                const invite_parsed = awebo.Invite.parse(gpa, invite_trimmed) catch {
                    ah.status = .{ .failed = "invalid invite" };
                    break :submit;
                };
                defer invite_parsed.deinit(gpa);

                log.debug("Parsed invite: Invite(address: {f}, port: {d}, slug: \"{s}\")", .{
                    invite_parsed.address,
                    invite_parsed.port,
                    invite_parsed.slug,
                });

                // TODO: core.inviteSignup(invite_parsed, username_trimmed, password, &app.in_progress_host_join.?);
                ah.status = .{ .failed = "TODO: add via invite" };
            }
        }

        {
            const vbox = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .vertical,
                .padding = .{ .y = 8, .h = 8, .x = 12, .w = 12 },
            });
            defer vbox.deinit();

            _ = dvui.separator(@src(), .{ .expand = .vertical, .gravity_x = 0.5 });
            dvui.labelNoFmt(@src(), "or", .{}, .{});
            _ = dvui.separator(@src(), .{ .expand = .vertical, .gravity_x = 0.5 });
        }

        {
            const vbox = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
            });
            defer vbox.deinit();

            var submit = false;

            const address: []const u8 = address: {
                var input = dvui.textEntry(
                    @src(),
                    .{ .placeholder = "Server" },
                    .{ .expand = .horizontal },
                );
                defer input.deinit();
                if (input.enter_pressed) submit = true;
                break :address input.textGet();
            };

            const username: []const u8 = username: {
                var input = dvui.textEntry(
                    @src(),
                    .{ .placeholder = "Username" },
                    .{ .expand = .horizontal },
                );
                defer input.deinit();
                if (input.enter_pressed) submit = true;
                break :username input.textGet();
            };

            const password: []const u8 = password: {
                var input = dvui.textEntry(@src(), .{
                    .placeholder = "Password",
                    .password_char = "*",
                }, .{ .expand = .horizontal });
                defer input.deinit();
                if (input.enter_pressed) submit = true;
                break :password input.textGet();
            };

            if (dvui.button(@src(), "Sign in", .{}, .{
                .background = true,
                .border = .all(1),
                .margin = .{ .x = 4, .y = 8, .w = 4, .h = 4 },
                .expand = .horizontal,
            })) {
                submit = true;
            }
            if (submit) submit: {
                if (ah.status == .pending) {
                    // Don't interrupt the in-progress host add!
                    break :submit;
                }

                const address_trimmed = std.mem.trim(u8, address, " \t\n\r");
                if (address_trimmed.len == 0) {
                    ah.status = .{ .failed = "missing server" };
                    break :submit;
                }

                const username_trimmed = std.mem.trim(u8, username, " \t\n\r");
                if (username_trimmed.len == 0) {
                    ah.status = .{ .failed = "missing username" };
                    break :submit;
                }

                if (password.len == 0) {
                    ah.status = .{ .failed = "missing password" };
                    break :submit;
                }

                core.host_add_error = null;
                if (core.addHost(.{
                    .initial_connection = true,
                    .address = address_trimmed,
                    .username = username_trimmed,
                    .password = password,
                })) |host_id| {
                    ah.status = .{ .pending = host_id };
                } else |err| switch (err) {
                    error.DuplicateHost => {
                        ah.status = .{ .failed = "duplicate server address" };
                    },
                    else => |e| return e,
                }
            }
        }
    }

    switch (ah.status) {
        .idle, .closed => {},
        .failed => |msg| dvui.labelNoFmt(@src(), msg, .{}, .{ .color_text = .red }),
        .pending => dvui.labelNoFmt(@src(), "connecting...", .{}, .{}),
    }
}

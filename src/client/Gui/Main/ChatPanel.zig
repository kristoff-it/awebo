const ChatPanel = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const dvui = @import("dvui");
const awebo = @import("../../../awebo.zig");
const proto = @import("../../../proto.zig");
const Core = @import("../../Core.zig");
const Host = @import("../../Host.zig");
const awebby = @embedFile("appicon");
const log = std.log.scoped(.chat_panel);

pub fn draw(cp: *ChatPanel, core: *Core, frozen: bool) !void {
    const host_id = core.active_host.?;
    const h = core.getHost(host_id).?;
    const channel_id = h.active_channel.?;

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

    try cp.header(core, h, channel_id);
    try cp.sendBar(core, host_id, channel_id, frozen);
    try cp.typingActivity(core, h, channel_id);

    const content_and_sidebar_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .both,
    });
    defer content_and_sidebar_box.deinit();

    try cp.messageList(core, h, channel_id);
    try sidebar(core, h);
}

fn header(cp: *ChatPanel, core: *Core, host: *Host, channel_id: proto.channel.Id) !void {
    _ = cp;

    const box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .style = .app2,
        .gravity_y = 0,
    });
    defer box.deinit();

    {
        const channel_name_layout = dvui.textLayout(@src(), .{}, .{
            .font = dvui.themeGet().font_title,
            .gravity_x = 0,
        });
        defer channel_name_layout.deinit();

        channel_name_layout.addText("# ", .{});
        channel_name_layout.addText(host.getChannel(channel_id).?.name, .{});
    }

    {
        var search_placeholder_buf: [128]u8 = undefined;
        const search_placeholder = std.fmt.bufPrint(&search_placeholder_buf, "Search {s}", .{host.name}) catch return error.OutOfMemory;

        const search_bar = dvui.textEntry(@src(), .{
            .placeholder = search_placeholder,
        }, .{
            .gravity_x = 1,
        });
        defer search_bar.deinit();

        if (search_bar.enter_pressed) submit: {
            sidebar_state.show_search = true;

            const search_bar_text = search_bar.textGet();
            if (search_bar_text.len == 0) {
                sidebar_state.show_search = false;
                break :submit;
            }

            const origin = core.now();

            {
                try core.search_messages.mutex.lock(core.io);
                defer core.search_messages.mutex.unlock(core.io);
                var search_arena = core.search_messages.arena.promote(core.gpa);
                defer core.search_messages.arena = search_arena.state;
                _ = search_arena.reset(.{ .retain_with_limit = 1_000_000 });
                core.search_messages.origin = origin;
                core.search_messages.results = null;
                core.search_messages.query = try search_arena.allocator().dupe(u8, search_bar_text);
            }

            try core.sendToHost(host, .{ .search_messages = .{
                .query = search_bar_text,
                .origin = origin,
            } });

            search_bar.enter_pressed = false;
        }
    }
}

fn typingActivity(cp: *ChatPanel, core: *Core, h: *Host, channel_id: proto.channel.Id) !void {
    _ = cp;

    var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_y = 1,
        .expand = .horizontal,
    });
    defer box.deinit();

    var label = dvui.textLayout(@src(), .{}, .{});
    defer label.deinit();

    const update_results = h.updateTyping(channel_id, core.now());
    if (update_results.num_typing == 0) return;

    // Force a re-render when the typing indicator should expire
    dvui.timer(label.data().id, @intCast(update_results.ns_to_expiry / std.time.ns_per_us));

    if (update_results.num_typing > 3) {
        label.format("{d} people are typing", .{update_results.num_typing}, .{});
    } else if (update_results.num_typing == 1) {
        var it = h.iterateTyping(channel_id);
        const user_id = it.next(h).?;
        assert(it.next(h) == null);
        label.format("{s} is typing", .{h.getUserDisplay(user_id).?.name}, .{});
    } else if (update_results.num_typing == 2) {
        var it = h.iterateTyping(channel_id);
        const user_id_0 = it.next(h).?;
        const user_id_1 = it.next(h).?;
        assert(it.next(h) == null);
        label.format("{s} and {s} are typing", .{
            h.getUserDisplay(user_id_0).?.name,
            h.getUserDisplay(user_id_1).?.name,
        }, .{});
    } else {
        var it = h.iterateTyping(channel_id);
        for (0..update_results.num_typing - 1) |_| {
            const user_id = it.next(h).?;
            label.format("{s}, ", .{h.getUserDisplay(user_id).?.name}, .{});
        }
        const last_user_id = it.next(h).?;
        assert(it.next(h) == null);
        label.format("and {s} are typing", .{h.getUserDisplay(last_user_id).?.name}, .{});
    }
}

fn sendBar(cp: *ChatPanel, core: *Core, host_id: Host.Id, channel_id: proto.channel.Id, frozen: bool) !void {
    _ = cp;

    var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_y = 1,
        .expand = .horizontal,
    });
    defer box.deinit();

    const clicked = dvui.button(@src(), "send", .{}, .{
        .gravity_x = 1,
        .margin = .{ .x = 0, .y = 4, .w = 4, .h = 4 },
        // .corner_radius = .{ .x = 0, .y = 5, .w = 5, .h = 0 },
        .background = true,
        .border = dvui.Rect.all(1),
        .expand = .vertical,
    }) and !frozen;

    var in = dvui.textEntry(@src(), .{}, .{
        .expand = .horizontal,
        .margin = .{ .x = 4, .y = 4, .w = 0, .h = 4 },
        // .corner_radius = .{ .x = 5, .y = 0, .w = 0, .h = 5 },
        // .color_fill = .{ .name = .fill_window },
    });
    defer in.deinit();

    if (clicked or (in.enter_pressed and !frozen)) {
        const message_text = std.mem.trim(u8, in.textGet(), " \t\n\r");
        if (message_text.len > 0) {
            try core.messageSend(host_id, channel_id, message_text);
            in.textSet("", false);
        }
    } else if (in.text_changed_added > 0) {
        try core.chatTypingNotify(host_id, channel_id);
    }
}

fn messageList(cp: *ChatPanel, core: *Core, h: *Host, channel_id: proto.channel.Id) !void {
    _ = cp;

    const c = &h.getChannel(channel_id).?.per_kind.chat;

    const gpa = core.gpa;
    const tz = &core.tz;

    const first_load = c.scroll_info == null;

    if (c.scroll_info == null) c.scroll_info = .{};
    const scroll_info = &c.scroll_info.?;

    var scroll_lock_visible = false;
    const stick_to_bottom = scroll_info.offsetFromMax(.vertical) <= 0;

    // are we close enough to the top to load more old messages?
    const oldest_uid: proto.Uid = if (core.message_window.oldest()) |old| old.id.uid() else .min;

    const want_more_history = h.connection == .active and
        h.connection.active.synced and !c.waiting_for_history and
        // on first frame layout calculations are not reliable
        (!first_load and scroll_info.offset(.vertical) <= 100) and
        !c.loaded_all_old_messages;

    if (want_more_history) {
        var rs = h.qs.select_chat_history.run(@src(), h.db, .{
            .below_uid = oldest_uid,
            .channel = channel_id,
            .limit = 16,
        });

        var count: usize = 0;
        var missing_messages: union(enum) {
            // we successfully fetched some history from the db and don't need to contact the server yet
            none,
            // We found a missing_messages_older message, must fetch towards the past
            older: proto.message.Id,
            // We found a missing_messages_newer message, must fetch towards the present
            newer: proto.message.Id,
        } = .none;

        while (rs.next()) |r| : (count += 1) {
            const kind = r.get(.kind);
            switch (kind) {
                else => {},
                .missing_messages_older => {
                    missing_messages = .{ .older = r.get(.uid) };
                    break;
                },
                .missing_messages_newer => {
                    missing_messages = .{ .newer = r.get(.uid) };
                    break;
                },
            }
            log.debug("chat panel: pushing history message {}", .{r.get(.uid)});
            core.message_window.pushOld(gpa, .{
                .id = r.get(.uid),
                .origin = r.get(.origin),
                .created = r.get(.created),
                .update_uid = r.get(.update_uid),
                .kind = kind,
                .author = r.get(.author),
                .text = try r.text(gpa, .body),
            }) catch @panic("oom");
        } else {
            // we didn't find any missing history marker if we loaded less
            // than a full batch, then we reached the end of chat history
            if (count != 16) {
                c.loaded_all_old_messages = true;
            }
        }

        if (count != 0) {
            c.loaded_all_new_messages = false;
            scroll_lock_visible = true;
        }

        log.debug("loaded {} history messages from db oldest_uid = {}", .{ count, oldest_uid });

        switch (missing_messages) {
            .none => {},
            .older => |id| {
                log.debug("fetching older history from server from {}", .{id});
                try core.chatHistoryGet(h, channel_id, id.uid(), .older);
                c.waiting_for_history = true;
            },
            .newer => |id| {
                log.debug("fetching newer history from server from {}", .{id});
                try core.chatHistoryGet(h, channel_id, id.uid(), .newer);
                c.waiting_for_history = true;
            },
        }
    }

    // are we close enough to the bottom to want to load newer messages?
    const newest_uid: proto.Uid = if (core.message_window.latest()) |new| new.id.uid() else .min;
    const want_more_present = h.connection == .active and
        h.connection.active.synced and !c.waiting_for_history and
        (!first_load and scroll_info.offset(.vertical) > scroll_info.scrollMax(.vertical) - 150) and
        !c.loaded_all_new_messages;

    if (want_more_present) {
        var rs = h.qs.select_chat_present.run(@src(), h.db, .{
            .above_uid = newest_uid,
            .channel = channel_id,
            .limit = 16,
        });

        var count: usize = 0;
        var missing_messages: union(enum) {
            // we successfully fetched some history from the db and don't need to contact the server yet
            none,
            // We found a missing_messages_older message, must fetch towards the past
            older: proto.message.Id,
            // We found a missing_messages_newer message, must fetch towards the present
            newer: proto.message.Id,
        } = .none;
        while (rs.next()) |r| : (count += 1) {
            const kind = r.get(.kind);
            log.debug("loading new message {} {t}", .{ r.get(.uid), kind });
            switch (kind) {
                else => {},
                .missing_messages_older => {
                    missing_messages = .{ .older = r.get(.uid) };
                    break;
                },
                .missing_messages_newer => {
                    missing_messages = .{ .newer = r.get(.uid) };
                    break;
                },
            }
            core.message_window.pushNew(gpa, .{
                .id = r.get(.uid),
                .origin = r.get(.origin),
                .created = r.get(.created),
                .update_uid = r.get(.update_uid),
                .kind = kind,
                .author = r.get(.author),
                .text = try r.text(gpa, .body),
            }) catch @panic("oom");
        } else {
            // we didn't find any missing history marker if we loaded less
            // than a full batch, then we reached the present
            if (count != 16) {
                c.loaded_all_new_messages = true;
            }
        }

        log.debug("loaded {} new messages from uid {}", .{ count, newest_uid });

        if (count != 0) {
            c.loaded_all_old_messages = false;
            scroll_lock_visible = true;
        }

        switch (missing_messages) {
            .none => {},
            .older => |id| {
                log.debug("fetching older history from server from {}", .{id});
                try core.chatHistoryGet(h, channel_id, id.uid(), .older);
                c.waiting_for_history = true;
            },
            .newer => |id| {
                log.debug("fetching newer history from server from {}", .{id});
                try core.chatHistoryGet(h, channel_id, id.uid(), .newer);
                c.waiting_for_history = true;
            },
        }
    }

    var scroll_data: dvui.WidgetData = undefined;
    var scroll = dvui.scrollArea(@src(), .{
        .scroll_info = scroll_info,
        .lock_visible = scroll_lock_visible,
    }, .{
        .data_out = &scroll_data,
        .min_size_content = .{ .h = 250 },

        .expand = .both,
        // .color_fill = .{ .name = .fill_control },
    });

    var last_author: ?proto.user.Id = null;
    var mit: MessageIterator = .init(core.message_window.slices());
    while (mit.next()) |m| {
        const omit_author: bool = last_author != null and last_author.? == m.author;
        last_author = m.author;
        drawMessage(
            h,
            if (omit_author) null else m.author,
            m.created.fmt(tz, h.epoch),
            .raw,
            m.text,
            .{ .existing = m.id },
        );
    }
    {
        var it = h.iteratePendingMessages(channel_id);
        var pending_index: u32 = 1;
        while (it.next(h)) |pending_text| : (pending_index += 1) {
            const omit_author: bool = last_author != null and last_author.? == h.self_user_id;
            last_author = h.self_user_id;
            drawMessage(
                h,
                if (omit_author) null else h.self_user_id,
                null,
                .raw,
                pending_text,
                .{ .pending = pending_index },
            );
        }
    }

    scroll.deinit();

    if (c.waiting_for_history) {
        const r = scroll_data.rectScale().r;
        const pt: dvui.Point.Physical = .{ .x = r.x + r.w / 2, .y = r.y };
        var fw: dvui.FloatingWidget = undefined;
        fw.init(@src(), .{ .from = pt, .from_gravity_y = 1.0 }, .{
            .background = true,
            .style = .window,
            // .corner_radius = .all(1000),
            .padding = .all(4),
            .margin = .all(4),
        });
        dvui.labelNoFmt(@src(), "Loading History...", .{}, .{});
        fw.deinit();
    }

    if (first_load or (c.new_messages and stick_to_bottom)) {
        c.new_messages = false;
        // do this after scrollArea has given scroll_info the new size
        scroll_info.scrollToOffset(.vertical, std.math.floatMax(f32));
    }
}

const MessageIterator = struct {
    rb_slices: [2][]const awebo.Message,

    idx: usize = 0,
    state: union(enum) {
        history: std.Deque(awebo.Message).Iterator,
        ringbuf: struct { slice_idx: u1 = 0, idx: usize = 0 },
    },

    pub fn init(
        rb_slices: [2][]const awebo.Message,
    ) MessageIterator {
        return .{
            .state = .{ .ringbuf = .{} },
            .rb_slices = rb_slices,
        };
    }

    pub fn next(mi: *MessageIterator) ?awebo.Message {
        state: switch (mi.state) {
            .history => |*hit| return hit.next() orelse {
                mi.state = .{ .ringbuf = .{} };
                continue :state mi.state;
            },
            .ringbuf => |*rb| {
                while (rb.idx >= mi.rb_slices[rb.slice_idx].len) {
                    if (rb.slice_idx == mi.rb_slices.len - 1) return null;
                    rb.slice_idx += 1;
                    rb.idx = 0;
                }

                const msg = mi.rb_slices[rb.slice_idx][rb.idx];
                rb.idx += 1;
                return msg;
            },
        }
    }

    pub fn peek(mi: *MessageIterator) ?awebo.Message {
        var temp = mi.*;
        return temp.next();
    }
};

fn drawMessage(
    h: *Host,
    /// null means this message is a continuation of a previous message
    /// from the same author
    author_id: ?proto.user.Id,
    /// null means that this is a pending message that we wrote
    date_fmt: ?proto.Date.Formatter,
    text_fmt: enum { highlighted, raw },
    text: []const u8,
    message_id: union(enum) {
        existing: proto.message.Id,
        pending: usize,
    },
) void {
    if (date_fmt == null) if (author_id) |aid| assert(aid == h.self_user_id);

    const id_extra: u64 = switch (message_id) {
        .existing => |id| @backingInt(id),
        .pending => |offset| 0x8000_0000_0000_0000 + offset,
    };

    const msg_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .id_extra = id_extra,
        // x left, y top, w right, h bottom
        .padding = .all(5),
        // .border = dvui.Rect.all(1),
        // .color_border = .{ .name = .text_press },
        // .color_fill = .{ .name = .fill_control },
    });
    defer msg_box.deinit();

    // light up on mouseover
    const hover = blk: {
        var hover = false;
        const evts = dvui.events();
        for (evts) |*e| {
            if (!dvui.eventMatchSimple(e, msg_box.data())) {
                continue;
            }

            if (e.evt == .mouse and e.evt.mouse.action == .position) {
                msg_box.data().options.background = true;
                msg_box.data().options.color_fill = .{ .color = dvui.themeGet().color(.content, .fill_hover) };
                hover = true;
                e.handle(@src(), msg_box.data());
            }
        }
        msg_box.drawBackground();
        break :blk hover;
    };

    // No author id means that this message is a "continuation"
    // from a previous message.
    const main_box = if (author_id) |aid| blk: {
        {
            const image_box = dvui.box(@src(), .{}, .{
                .id_extra = id_extra,
                .min_size_content = .{ .w = 40, .h = 35 },
                // x left, y top, w right, h bottom
                .margin = .rect(0, 0, 10, 0),
            });
            defer image_box.deinit();

            _ = dvui.image(@src(), .{
                .source = .{
                    .imageFile = .{
                        .bytes = awebby,
                        .name = "avatar",
                    },
                },
            }, .{
                .min_size_content = .{ .w = 35, .h = 35 },
                .id_extra = id_extra,
                .background = true,
                .border = dvui.Rect.all(1),
                // .corner_radius = dvui.Rect.all(100),
                .gravity_y = 0.5,
                .gravity_x = 1,
                // .color_border = .{ .name = .accent },
            });
        }
        const main_box = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            // .color_fill = .{ .name = .fill_control },
            .id_extra = id_extra,
        });

        {
            const author = h.getUserDisplay(aid).?;
            const author_date_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .id_extra = id_extra,
                // x left, y top, w right, h bottom
                .margin = .{ .h = 5 },
            });
            defer author_date_box.deinit();

            dvui.labelNoFmt(@src(), author.name, .{}, .{
                // .font_style = dvui.Font.theme(.heading).larger(-2),
                .id_extra = id_extra,
                // x left, y top, w right, h bottom
                .padding = dvui.Rect.all(0),
                .margin = dvui.Rect.all(0),
                .font = dvui.Font.theme(.heading).larger(3),
            });

            if (date_fmt) |fmt| {
                dvui.label(@src(), "  {f}", .{fmt}, .{
                    // .font_style = dvui.Font.theme(.heading).larger(-2),
                    .id_extra = id_extra,
                    .gravity_y = 0.5,
                    // x left, y top, w right, h bottom
                    .padding = dvui.Rect.all(0),
                    .margin = dvui.Rect.all(0),
                    .font = .theme(.body),
                    .color_text = .gray,
                });
            }
        }

        break :blk main_box;
    } else blk: {
        const left_box = dvui.box(@src(), .{}, .{
            .min_size_content = .{ .w = 40, .h = 10 },
            // x left, y top, w right, h bottom
            .margin = .rect(0, 0, 11, 0),
        });

        defer left_box.deinit();

        if (date_fmt) |fmt| {
            const hour_fmt: proto.Date.Formatter = .{
                .server_epoch = fmt.server_epoch,
                .date = fmt.date,
                .tz = fmt.tz,
                .gofmt = "15:04",
            };

            dvui.label(@src(), "{f}", .{hour_fmt}, .{
                // .font_style = dvui.Font.theme(.heading).larger(-2),
                .id_extra = id_extra,
                // x left, y top, w right, h bottom
                .padding = .all(0),
                .margin = .all(0),
                .font = .theme(.mono),
                .color_text = if (hover) .{ .color = dvui.Color.gray.lighten(8) } else .transparent,
            });
        }

        break :blk null;
    };
    defer if (main_box) |mb| mb.deinit();

    var tl = dvui.textLayout(@src(), .{}, .{
        .expand = .horizontal,
        .id_extra = id_extra,
        .margin = .all(0),
        .padding = .all(0),
        .background = false,
        .color_text = if (date_fmt == null) .gray else null,
    });

    defer tl.deinit();

    switch (text_fmt) {
        .raw => tl.addText(text, .{}),
        .highlighted => {
            var rest = text;
            while (std.mem.cut(u8, rest, &.{ 0x20, 0x0B })) |cut| {
                const unhighlighted, const highlight_start = cut;
                tl.addText(unhighlighted, .{});
                const highlighted, rest = std.mem.cut(u8, highlight_start, &.{ 0x20, 0x0B }).?;
                tl.addText(highlighted, .{
                    .background = true,
                    .color_fill = if (dvui.themeGet().highlight.fill) |f| .{ .color = f } else null,
                });
            }
            tl.addText(rest, .{});
        },
    }
}

var sidebar_state: struct {
    show_search: bool = false,
} = .{};

fn sidebar(core: *Core, host: *Host) std.Io.Cancelable!void {
    if (!sidebar_state.show_search) return;

    try core.search_messages.mutex.lock(core.io);
    defer core.search_messages.mutex.unlock(core.io);

    const static_width = dvui.themeGet().font_body.size * 25;
    const box = dvui.box(@src(), .{}, .{
        .background = true,
        .style = .app2,
        .padding = .all(5),
        .min_size_content = .width(static_width),
        .max_size_content = .width(static_width),
    });
    defer box.deinit();

    {
        const search_header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
        });
        defer search_header.deinit();

        if (core.search_messages.origin != null) {
            const font = dvui.themeGet().font_heading.withStyle(.normal).withWeight(.normal);
            const search_header_search_text = dvui.textLayout(@src(), .{
                .show_touch_draggables = false,
                .touch_edit_just_focused = false,
            }, .{
                .font = font,
            });
            defer search_header_search_text.deinit();

            if (core.search_messages.results) |results| {
                var buffer: [32]u8 = undefined;
                const length = std.fmt.bufPrint(&buffer, "{d}", .{results.len}) catch unreachable;
                search_header_search_text.addText(length, .{});
                search_header_search_text.addText(" results", .{});
            } else {
                search_header_search_text.addText("Searching ", .{});
                search_header_search_text.addText(host.name, .{
                    .font = font.withStyle(.italic).withWeight(.bold),
                });
            }
            search_header_search_text.addText(" for \"", .{});
            search_header_search_text.addText(core.search_messages.query, .{
                .font = font.withStyle(.italic).withWeight(.bold),
            });
            search_header_search_text.addText("\"", .{});
            if (core.search_messages.results == null) {
                search_header_search_text.addText("...", .{});
            }
        }
    }

    const scroll = dvui.scrollArea(@src(), .{}, .{
        .expand = .both,
    });
    defer scroll.deinit();

    const results = core.search_messages.results orelse return;

    var current_channel_id: ?proto.channel.Id = null;
    for (results, 0..) |result, idx| {
        if (current_channel_id != result.channel) {
            const channel_header = dvui.textLayout(@src(), .{
                .show_touch_draggables = false,
                .touch_edit_just_focused = false,
            }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .font = dvui.themeGet().font_title,
                .padding = .{
                    .x = 5,
                    .y = 10,
                    .w = 5,
                    .h = 0, // bottom padding is guaranteed by card_box
                },
            });
            defer channel_header.deinit();

            channel_header.addText("# ", .{});
            const current_channel = host.getChannel(result.channel).?;
            channel_header.addText(current_channel.name, .{});
            current_channel_id = result.channel;
        }

        const card_box = dvui.box(@src(), .{}, .{
            .id_extra = idx,
            .expand = .horizontal,
            .background = true,
            .border = .all(2),
            .style = .app3,
            .padding = .all(5),
        });
        defer card_box.deinit();

        drawMessage(
            host,
            result.author,
            result.created.fmt(&core.tz, host.epoch),
            .highlighted,
            result.preview,
            .{ .existing = result.id },
        );
    }
}

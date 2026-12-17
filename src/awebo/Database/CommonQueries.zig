const context = @import("options").context;
const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const proto = @import("../../proto.zig");
const awebo = @import("../../awebo.zig");
const Database = @import("../Database.zig");
const Query = Database.Query;

const log = std.log.scoped(.query);

// -- Queries --
select_max_uid: Query(blk: {
    // This query finds the highest id value.
    //  - In awebo-server it's used to know which id to generate next
    //  - In awebo-client it's used to know which is the last observed event
    //
    // The query is generated automatically from the database schema by
    // looking for columns either named 'uid' or suffixed by '_uid'.
    //
    // The query has this shape:
    //
    //  SELECT MAX(value) as max_uid
    //  FROM (
    //      SELECT MAX(uid) as value FROM users
    //      UNION ALL
    //      SELECT MAX(update_uid) as value FROM users
    //      UNION ALL
    //      SELECT MAX(update_uid) as value FROM channels
    //      UNION ALL
    //      SELECT MAX(uid) as value FROM messages
    //  );
    //
    // See Database.init for some commented code that can print
    // the end result of this comptime query builder.
    var query: [:0]const u8 = "SELECT MAX(value) as max_uid \nFROM (\n";

    var first = true;
    const struct_info = @typeInfo(Database.tables).@"struct";
    for (struct_info.decl_names) |decl_name| {
        const table = @field(Database.tables, decl_name);
        if (@TypeOf(table) != Database.tables.Table) continue;
        if (table.context) |ctx| if (context != ctx) continue;

        const schema = table.schema;
        var line_it = std.mem.tokenizeScalar(u8, schema, '\n');
        while (line_it.next()) |line| {
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            const col_name = it.next() orelse continue;

            if (std.mem.eql(u8, col_name, "uid") or
                std.mem.endsWith(u8, col_name, "_uid"))
            {
                query = query ++ std.fmt.comptimePrint((if (first)
                    ""
                else
                    "    UNION ALL\n") ++
                    \\    SELECT MAX({s}) as value FROM {s}
                    \\
                , .{ col_name, decl_name });
                first = false;
            }
        }
    }

    // NOTE: this query cannot end in a semicolon because we embed it
    //       in some other queries and the semicolon would be a syntax
    //       error in that context, even though this query by itself
    //       would be correct.
    query = query ++ "\n)";
    break :blk query;
}, .{
    .kind = .row,
    .cols = struct { max_uid: proto.Uid },
}),

select_host_kvs: Query(
    \\SELECT key, value FROM host;
,
    .{
        .kind = .rows,
        .cols = struct {
            key: []const u8,
            value: void,
            // value has a different type per row,
            // use .getAs() to specify the expected type
        },
    },
),

select_host_kv: Query(
    \\SELECT value FROM host WHERE key = ?;
,
    .{
        .kind = .row,
        .cols = struct {
            /// The value has a different type per row; use .getAs() to specify the expected type.
            value: void,
        },
        .args = struct { key: []const u8 },
    },
),

select_channels: Query(
    \\SELECT id, name, update_uid, privacy, kind FROM channels;
, .{
    .kind = .rows,
    .cols = struct {
        id: proto.channel.Id,
        name: []const u8,
        update_uid: proto.Uid,
        privacy: proto.channel.Privacy,
        kind: proto.channel.Kind,
    },
}),

select_channel_messages: Query(
    \\SELECT uid, origin, created, update_uid, kind, author, body FROM messages
    \\WHERE channel = ? ORDER BY uid DESC LIMIT ?;
, .{
    .kind = .rows,
    .cols = struct {
        uid: proto.message.Id,
        origin: u64,
        created: proto.Date,
        update_uid: proto.Uid,
        kind: awebo.Message.Kind,
        author: proto.user.Id,
        body: []const u8,
    },
    .args = struct {
        channel: proto.channel.Id,
        limit: u64,
    },
}),

select_chat_history: Query(
    \\SELECT uid, origin, created, update_uid, kind, author, body FROM messages
    \\WHERE channel = ?1 AND uid < ?2 ORDER BY uid DESC LIMIT ?3;
, .{
    .kind = .rows,
    .cols = struct {
        uid: proto.message.Id,
        origin: u64,
        created: proto.Date,
        update_uid: proto.Uid,
        kind: awebo.Message.Kind,
        author: proto.user.Id,
        body: []const u8,
    },
    .args = struct {
        channel: proto.channel.Id,
        below_uid: proto.Uid,
        limit: u64,
    },
}),

select_chat_present: Query(
    \\SELECT uid, origin, created, update_uid, kind, author, body FROM messages
    \\WHERE channel = ?1 AND uid > ?2 ORDER BY uid ASC LIMIT ?3;
, .{
    .kind = .rows,
    .cols = struct {
        uid: proto.message.Id,
        origin: u64,
        created: proto.Date,
        update_uid: proto.Uid,
        kind: awebo.Message.Kind,
        author: proto.user.Id,
        body: []const u8,
    },
    .args = struct {
        channel: proto.channel.Id,
        above_uid: proto.Uid,
        limit: u64,
    },
}),

select_users: Query(
    \\SELECT id, created, update_uid, handle, power, invited_by, display_name, avatar FROM users
, .{
    .kind = .rows,
    .cols = struct {
        id: proto.user.Id,
        created: proto.Date,
        update_uid: proto.Uid,
        handle: []const u8,
        power: proto.user.Power,
        invited_by: ?proto.user.Id,
        display_name: []const u8,
        avatar: ?[]const u8,
    },
}),

insert_user: Query(
    \\INSERT INTO users
    \\  (created, update_uid, invited_by, power, handle,
    \\     display_name, avatar)
    \\  VALUES
    \\  (?1,         ?2,         ?3,         ?4,     ?5,
    \\     ?6,           NULL)
    \\RETURNING users.id
    \\;
, .{
    .kind = .returning,
    .cols = struct { id: proto.user.Id },
    .args = struct {
        created: proto.Date,
        update_uid: proto.Uid,
        invited_by: ?proto.user.Id,
        power: proto.user.Power,
        handle: []const u8,
        display_name: []const u8,
    },
}),

insert_channel: Query(
    \\INSERT INTO channels
    \\  (update_uid, section, sort, name, kind, privacy)
    \\  VALUES
    \\  (?1,         NULL,    ?2,   ?3,  ?4,    ?5)
    \\RETURNING channels.id
    \\;
, .{
    .kind = .returning,
    .cols = struct { id: proto.channel.Id },
    .args = struct {
        update_uid: proto.Uid,
        sort: u64,
        name: []const u8,
        kind: proto.channel.Kind,
        privacy: proto.channel.Privacy,
    },
}),

insert_role: Query(
    \\INSERT INTO roles (update_uid, name, sort, prominent) VALUES
    \\  (?, 'Moderator', 2, true)
    \\;
, .{
    .kind = .exec,
    .args = struct { proto.Uid },
}),

insert_host_kv: Query(
    \\INSERT INTO host VALUES
    \\  (?, ?)
    \\;
, .{
    .kind = .exec,
    .args = struct { key: []const u8, value: Database.AnyArg },
}),

insert_message: Query(
    \\INSERT INTO messages
    \\    (uid, origin, created, update_uid, channel, kind, author, body)
    \\  VALUES
    \\    (?, ?, ?, ?, ?, ?, ?, ?)
    \\;
, .{
    .kind = .exec,
    .args = struct {
        uid: proto.message.Id,
        origin: u64,
        created: proto.Date,
        update_uid: ?proto.Uid,
        channel: proto.channel.Id,
        kind: awebo.Message.Kind,
        author: ?proto.user.Id,
        body: []const u8,
    },
}),

insert_message_or_ignore: Query(
    \\INSERT INTO messages
    \\    (uid, origin, created, update_uid, channel, kind, author, body)
    \\  VALUES
    \\    (?, ?, ?, ?, ?, ?, ?, ?)
    \\ON CONFLICT DO NOTHING;
, .{
    .kind = .exec,
    .args = struct {
        uid: proto.message.Id,
        origin: u64,
        created: proto.Date,
        update_uid: ?proto.Uid,
        channel: proto.channel.Id,
        kind: awebo.Message.Kind,
        author: ?proto.user.Id,
        body: []const u8,
    },
}),

delete_message: Query(
    "DELETE FROM messages WHERE uid = ?",
    .{ .kind = .exec, .args = struct { proto.message.Id } },
),

// client queries

upsert_host_kv: Query(
    \\INSERT INTO host(key, value) VALUES (?1, ?2)
    \\ON CONFLICT(key) DO UPDATE SET value = ?2
, .{
    .kind = .exec,
    .args = struct { key: []const u8, value: Database.AnyArg },
}),

upsert_user: Query(
    \\INSERT INTO users(id, created, update_uid, invited_by, power, handle, display_name, avatar)
    \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
    \\ON CONFLICT(id) DO UPDATE
    \\SET (created, update_uid, invited_by, power, handle, display_name, avatar)
    \\ = (?2, ?3, ?4, ?5, ?6, ?7, ?8)
    \\ON CONFLICT(handle) DO UPDATE
    \\SET (created, update_uid, invited_by, power, handle, display_name, avatar)
    \\ = (?2, ?3, ?4, ?5, ?6, ?7, ?8)
, .{
    .kind = .exec,
    .args = struct {
        id: proto.user.Id,
        created: proto.Date,
        update_uid: proto.Uid,
        invited_by: ?proto.user.Id,
        power: proto.user.Power,
        handle: []const u8,
        display_name: []const u8,
        avatar: ?[]const u8,
    },
}),

upsert_channel: Query(
    \\INSERT INTO channels(id, update_uid, section, sort, name, kind, privacy)
    \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
    \\ON CONFLICT(id) DO UPDATE
    \\SET (update_uid, section, sort, name, kind, privacy)
    \\ = (?2, ?3, ?4, ?5, ?6, ?7)
    \\ON CONFLICT(update_uid) DO UPDATE
    \\SET (update_uid, section, sort, name, kind, privacy)
    \\ = (?2, ?3, ?4, ?5, ?6, ?7)
, .{
    .kind = .exec,
    .args = struct {
        id: proto.channel.Id,
        update_uid: proto.Uid,
        section: ?u64,
        sort: u64,
        name: []const u8,
        kind: proto.channel.Kind,
        privacy: proto.channel.Privacy,
    },
}),

upsert_message: Query(
    \\INSERT INTO
    \\messages(uid, origin, created, update_uid, channel, kind, author, body, reactions)
    \\VALUES  (?1,  ?2,     ?3,      ?4,         ?5,      ?6,     ?7,   ?8,   ?9)
    \\ON CONFLICT(uid) DO UPDATE
    \\SET(origin, created, update_uid, channel, kind, author, body, reactions)
    \\ = (?2,     ?3,      ?4,         ?5,      ?6,   ?7,   ?8,   ?9)
    // \\ON CONFLICT(update_uid) DO UPDATE
    // \\SET(origin, created, update_uid, channel, author, body, reactions)
    // \\ = (?2,     ?3,      ?4,         ?5,      ?6,     ?7,   ?8)
, .{
    .kind = .exec,
    .args = struct {
        uid: proto.message.Id,
        origin: u64,
        created: proto.Date,
        update_uid: ?proto.Uid,
        channel: proto.channel.Id,
        kind: awebo.Message.Kind,
        author: proto.user.Id,
        body: []const u8,
        reactions: ?[]const u8 = null,
    },
}),

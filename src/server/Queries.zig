select_password: Query(
    \\SELECT hash FROM passwords WHERE handle = ?
, .{
    .kind = .row,
    .cols = struct { hash: []const u8 },
    .args = struct { handle: []const u8 },
}),

select_user_by_handle: Query(
    \\SELECT id, created, display_name, update_uid, power, invited_by, avatar FROM users
    \\WHERE handle = ?;
, .{
    .kind = .row,
    .cols = struct {
        id: proto.user.Id,
        created: proto.Date,
        display_name: []const u8,
        update_uid: proto.Uid,
        power: proto.user.Power,
        invited_by: ?proto.user.Id,
        avatar: []const u8,
    },
    .args = struct { handle: []const u8 },
}),

select_chat_history: @FieldType(Database.CommonQueries, "select_chat_history"),
select_chat_present: @FieldType(Database.CommonQueries, "select_chat_present"),

// select_user_permission: Query(
//     \\SELECT value FROM user_permissions
//     \\WHERE user = ?1 AND kind = ?2 AND key = ?3;
// , .{
//     .kind = .row,
//     .cols = struct { value: bool },
//     .args = struct {
//         user: proto.user.Id,
//         kind: awebo.permissions.Kind,
//         key: awebo.permissions.Server.Enum,
//     },
// }),

// select_role_permission: Query(
//     \\SELECT value FROM role_permissions
//     \\INNER JOIN user_roles ON user_roles.role == role_permissions.role
//     \\WHERE kind = ? AND key = ? AND user_roles.user = ?;
// , .{
//     .kind = .row,
//     .cols = struct { value: bool },
//     .args = struct {
//         user: proto.user.Id,
//         kind: awebo.permissions.Kind,
//         key: awebo.permissions.Server.Enum,
//     },
// }),

select_permission: Query(
    \\SELECT value
    \\FROM (
    \\  SELECT value FROM user_permissions
    \\    WHERE user = ?1 AND kind = ?2 AND key = ?3
    \\  UNION ALL
    \\  SELECT MIN(value) FROM role_permissions
    \\    INNER JOIN user_roles ON user_roles.role == role_permissions.role
    \\    WHERE kind = ? AND key = ? AND user_roles.user = ?
    \\) WHERE value IS NOT NULL LIMIT 1;
, .{
    .kind = .row,
    .cols = struct { value: bool },
    .args = struct {
        user: proto.user.Id,
        kind: awebo.permissions.Kind,
        key: awebo.permissions.Server.Enum,
    },
}),

select_updated_users: Query(
    \\SELECT
    \\  id,
    \\  created,
    \\  update_uid,
    \\  handle,
    \\  power,
    \\  invited_by,
    \\  display_name,
    \\  avatar
    \\FROM users
    \\WHERE update_uid >= ?1;
, .{
    .kind = .rows,
    .args = struct {
        updated_after: proto.Uid,
    },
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

search_messages: Query(
    \\SELECT
    \\  messages.channel,
    \\  messages.uid,
    \\  messages.origin,
    \\  messages.created,
    \\  messages.update_uid,
    \\  messages.author,
    \\  highlight(messages_search, 2, char(0x20) || char(0x0B), char(0x20) || char(0x0B))
    \\FROM messages_search
    \\INNER JOIN messages on messages_search.rowid = messages.uid
    \\LEFT JOIN users ON messages_search.author == users.id
    \\WHERE messages_search.body MATCH ?1
    \\ORDER BY messages.created DESC;
, .{
    .kind = .rows,
    .args = struct {
        query: []const u8,
    },
    .cols = struct {
        channel: proto.channel.Id,
        message_id: proto.message.Id,
        message_origin: u64,
        message_created: proto.Date,
        message_update_uid: ?proto.Uid,
        message_author: proto.user.Id,
        message_hl_text: []const u8,
    },
}),

const proto = @import("../proto.zig");
const awebo = @import("../awebo.zig");
const Database = awebo.Database;
const Query = Database.Query;

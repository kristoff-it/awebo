const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const proto = @import("../../../proto.zig");
const awebo = @import("../../../awebo.zig");
const Database = awebo.Database;
const Query = Database.Query;
const cli = @import("../../../cli.zig");

const log = std.log.scoped(.db);

const Queries = struct {
    update_password: Query(
        \\UPDATE passwords
        \\SET
        \\    updated = unixepoch(),
        \\    hash = ?2,
        \\    ip = ?3
        \\WHERE handle = (SELECT handle FROM users WHERE id = ?1);
    , .{
        .kind = .exec,
        .args = struct {
            id: proto.user.Id,
            hash: []const u8,
            ip: ?[]const u8,
        },
    }),
    update_user: Query(std.fmt.comptimePrint(
        \\UPDATE users 
        \\SET 
        \\    handle = COALESCE(?3, handle),
        \\    display_name = COALESCE(?4, display_name),
        \\    update_uid = ({s})
        \\WHERE id = ?1;
    , .{@FieldType(Database.CommonQueries, "select_max_uid").sql}), .{
        .kind = .exec,
        .args = struct {
            id: proto.user.Id,
            // update_uid: proto.Uid,
            handle: ?[]const u8,
            display_name: ?[]const u8,
        },
    }),
};

pub fn run(io: Io, gpa: Allocator, it: *std.process.Args.Iterator) void {
    const cmd: Command = .parse(it);

    const db: Database = .init(cmd.db_path, .read_write);
    defer db.close();

    const qs = db.initQueries(Queries);
    defer db.deinitQueries(Queries, &qs);

    db.conn.transaction() catch db.fatal(@src());

    if (cmd.password) |password| {
        var out: [4096]u8 = undefined;
        const hash = std.crypto.pwhash.argon2.strHash(password, .{
            .allocator = gpa,
            .params = .interactive_2id,
        }, &out, io) catch |err| {
            cli.fatal("unable to hash user password: {t}", .{err});
        };

        qs.update_password.run(@src(), db, .{
            .id = cmd.user_id,
            .hash = hash,
            .ip = null,
        });
    }

    qs.update_user.run(@src(), db, .{
        .id = cmd.user_id,
        // .update_uid = latest_uid + 1,
        .handle = cmd.handle,
        .display_name = cmd.display_name,
    });

    db.conn.commit() catch db.fatal(@src());
}

const Command = struct {
    user_id: proto.user.Id,
    db_path: [:0]const u8,

    /// Editing arguments, at least one must be specified
    handle: ?[]const u8,
    password: ?[]const u8,
    display_name: ?[]const u8,

    fn parse(it: *std.process.Args.Iterator) Command {
        var handle: ?[]const u8 = null;
        var password: ?[]const u8 = null;
        var display_name: ?[]const u8 = null;
        var db_path: ?[:0]const u8 = null;

        var args: cli.Args = .init(it);

        if (args.help()) exitHelp(0);
        const user_id = blk: {
            const str = args.next() orelse {
                std.debug.print("error: missing USER_ID for edit\n", .{});
                exitHelp(1);
            };
            break :blk std.fmt.parseInt(u32, str, 10) catch {
                cli.fatal("unable to parse user id as a number", .{});
            };
        };

        while (args.peek()) |current_arg| {
            if (args.help()) exitHelp(0);
            if (args.option("handle")) |handle_opt| {
                handle = handle_opt;
            } else if (args.option("password")) |password_opt| {
                password = password_opt;
            } else if (args.option("display-name")) |display_name_opt| {
                display_name = display_name_opt;
            } else if (args.option("db-path")) |db_path_opt| {
                db_path = db_path_opt;
            } else {
                cli.fatal("unknown argument '{s}'", .{current_arg});
            }
        }

        const cmd: Command = .{
            .user_id = @fromBackingInt(@intCast(user_id)),
            .handle = handle,
            .password = password,
            .display_name = display_name,
            .db_path = db_path orelse "awebo.db",
        };

        // at least one user editing argument must be specified
        inline for (@typeInfo(Command).@"struct".field_names[2..]) |f_name| {
            if (@field(cmd, f_name) != null) return cmd;
        }

        cli.fatal("at least one user editing argument must be specified", .{});
    }
};

fn exitHelp(status: u8) noreturn {
    std.debug.print(
        \\Usage: awebo-server user edit USER_ID EDIT_ARGS [OPTIONAL_ARGS]
        \\
        \\Edit a user.
        \\
        \\User edit arguments (at least one must be specified):
        \\  --handle HANDLE        Change the user's @handle (user will be logged out)
        \\  --password password    Change the user's password (user will be logged out)
        \\  --display-name         Change the user's display name
        \\
        \\Optional arguments:
        \\  --db-path DB_PATH    Path to the SQLite database to be used.
        \\                       Defaults to 'awebo.db'.
        \\  --help, -h           Show this menu and exit.
        \\
    , .{});

    std.process.exit(status);
}

test "user edit queries" {
    const _db: awebo.Database = .init(":memory:", .create);
    defer _db.close();
    _ = _db.initQueries(Queries);
}

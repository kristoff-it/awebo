//! Data structures representing the Awebo network protocol, alongside serialization and
//! deserialization routines for those data structures.
//!
//! TCP messages sent from the client to the server are of type `client.Packet`.
//!
//! TCP messages sent from the server to the client are of type `server.Packet`.
//!
//! UDP datagrams (sent in either direction) have a layout documented on `media.Header`.

pub const client = @import("proto/client.zig");
pub const server = @import("proto/server.zig");
pub const media = @import("proto/media.zig");

pub const user = @import("proto/user.zig");
pub const channel = @import("proto/channel.zig");
pub const message = @import("proto/message.zig");

pub const Uid = enum(u64) {
    _,
    /// Less than or equal to all other `proto.Uid` values.
    pub const min: Uid = @fromBackingInt(0);
    /// Greater than or equal to all other `proto.Uid` values.
    pub const max: Uid = @fromBackingInt(std.math.maxInt(u64));
    pub fn next(x: Uid) Uid {
        return @fromBackingInt(@backingInt(x) + 1);
    }
    pub fn compare(a: Uid, op: std.math.CompareOperator, b: Uid) bool {
        return std.math.compare(@backingInt(a), op, @backingInt(b));
    }
};

/// An awebo datetime is the number of seconds from the server epoch.
pub const Date = enum(u32) {
    epoch = 0,
    _,

    pub fn init(ts: Io.Timestamp, server_epoch: i64) Date {
        return @fromBackingInt(@intCast(ts.toSeconds() - server_epoch));
    }

    pub fn now(io: Io, server_epoch: i64) Date {
        const ts = Io.Clock.real.now(io);
        return .init(ts, server_epoch);
    }

    // pub fn toTimestamp(d: Date, server_epoch: i64) Io.Timestamp {
    //     const dd: i64 = @intCast(d);
    //     const unix_seconds = server_epoch + dd;
    //     return .fromNanoseconds(unix_seconds * std.time.ns_per_s);
    // }

    /// To be used in a call to 'print()' with a '{f}' placeholder.
    pub fn fmt(d: Date, tz: *const zeit.TimeZone, server_epoch: i64) Formatter {
        return .{
            .date = d,
            .server_epoch = server_epoch,
            .tz = tz,
        };
    }

    /// For debugging, see Date.fmt() for pretty printing.
    pub fn format(d: Date, w: *Io.Writer) !void {
        try w.print("Date({})", .{@backingInt(d)});
    }

    pub const Formatter = struct {
        server_epoch: i64,
        date: Date,
        tz: *const zeit.TimeZone,
        gofmt: []const u8 = "Jan 2 15:04:05 2006",

        pub fn format(f: Formatter, w: *Io.Writer) !void {
            const instant = zeit.instant(.{
                .unix_timestamp = f.server_epoch + @backingInt(f.date),
            }, f.tz);
            const time = instant.time();
            time.gofmt(w, f.gofmt) catch return error.WriteFailed;
        }
    };
};

const std = @import("std");
const Io = std.Io;

const zeit = @import("zeit");

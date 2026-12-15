//! This file is intentionally not exported from `proto`. It is intended to only be used through the
//! public APIs of `server.Packet` and `client.Packet`.

pub fn write(comptime T: type, val: T, w: *Io.Writer) (Io.Writer.Error || error{SliceTooBig})!void {
    switch (@typeInfo(T)) {
        else => comptime unreachable, // not supported
        .void => {},
        .bool => try w.writeByte(@intFromBool(val)),
        .int => |int| {
            const Extended = @Int(
                int.signedness,
                std.mem.alignForward(u16, int.bits, 8),
            );
            try w.writeInt(Extended, val, .little);
        },
        .@"enum" => |@"enum"| try write(@"enum".tag_type, @backingInt(val), w),
        .optional => |optional| {
            if (val) |payload| {
                try w.writeByte(1);
                try write(optional.child, payload, w);
            } else {
                try w.writeByte(0);
            }
        },
        .@"union" => |@"union"| {
            const Tag = @"union".tag_type.?;
            try write(Tag, val, w);
            switch (val) {
                inline else => |payload| try write(@TypeOf(payload), payload, w),
            }
        },
        .pointer => |pointer| switch (pointer.size) {
            .one => try write(pointer.child, val.*, w),
            .slice => comptime unreachable, // only supported as a struct field
            .many => comptime unreachable, // not supported
            .c => comptime unreachable, // not supported
        },
        .array => |array| for (&val) |elem| try write(array.child, elem, w),
        .@"struct" => |@"struct"| switch (@"struct".layout) {
            .@"packed" => try write(@"struct".backing_integer.?, @backingInt(val), w),
            .@"extern", .auto => {
                const slice_sizes = if (@hasDecl(T, "proto_slice_lens")) T.proto_slice_lens else .{};
                inline for (@"struct".field_names, @"struct".field_types) |field_name, FieldType| {
                    const is_slice_of: ?type = switch (@typeInfo(FieldType)) {
                        .pointer => |pointer| switch (pointer.size) {
                            .slice => pointer.child,
                            else => null,
                        },
                        else => null,
                    };
                    if (is_slice_of) |Elem| {
                        if (!@hasField(@TypeOf(slice_sizes), field_name)) {
                            @compileError(std.fmt.comptimePrint(
                                "missing \"proto_slice_lens\" entry for field {q}: {s}",
                                .{ field_name, @typeName(T) },
                            ));
                        }
                        const SliceLen: type = @field(slice_sizes, field_name);
                        const slice: FieldType = @field(val, field_name);
                        const slice_len = std.math.cast(SliceLen, slice.len) orelse {
                            return error.SliceTooBig;
                        };
                        try write(SliceLen, slice_len, w);
                        for (slice) |elem| {
                            try write(Elem, elem, w);
                        }
                    } else {
                        try write(FieldType, @field(val, field_name), w);
                    }
                }
            },
        },
    }
}

pub fn read(comptime T: type, arena: Allocator, r: *Io.Reader) (Allocator.Error || error{ ReadFailed, InvalidPacket })!T {
    return readInner(T, arena, r) catch |err| switch (err) {
        error.EndOfStream => return error.InvalidPacket,
        else => |e| return e,
    };
}

fn readInner(comptime T: type, arena: Allocator, r: *Io.Reader) (Allocator.Error || Io.Reader.Error || error{InvalidPacket})!T {
    return switch (@typeInfo(T)) {
        else => comptime unreachable, // not supported
        .void => {},
        .bool => switch (try r.takeByte()) {
            0 => false,
            1 => true,
            else => return error.InvalidPacket,
        },
        .int => |int| {
            const Extended = @Int(
                int.signedness,
                std.mem.alignForward(u16, int.bits, 8),
            );
            const extended = try r.takeInt(Extended, .little);
            return std.math.cast(T, extended) orelse return error.InvalidPacket;
        },
        .@"enum" => |@"enum"| {
            const tag = try readInner(@"enum".tag_type, arena, r);
            return std.enums.fromInt(T, tag) orelse return error.InvalidPacket;
        },
        .optional => |optional| switch (try r.takeByte()) {
            0 => null,
            1 => try readInner(optional.child, arena, r),
            else => return error.InvalidPacket,
        },
        .@"union" => |@"union"| switch (try readInner(@"union".tag_type.?, arena, r)) {
            inline else => |tag| @unionInit(
                T,
                @tagName(tag),
                try readInner(@FieldType(T, @tagName(tag)), arena, r),
            ),
        },
        .pointer => |pointer| switch (pointer.size) {
            .one => {
                const buf = try arena.create(pointer.child);
                buf.* = try readInner(pointer.child, arena, r);
                return buf;
            },
            .slice => comptime unreachable, // only supported as a struct field
            .many => comptime unreachable, // not supported
            .c => comptime unreachable, // not supported
        },
        .array => |array| {
            var result: T = undefined;
            for (&result) |*elem| {
                elem.* = try readInner(array.child, arena, r);
            }
            return result;
        },
        .@"struct" => |@"struct"| switch (@"struct".layout) {
            .@"packed" => @fromBackingInt(try readInner(@"struct".backing_integer.?, arena, r)),
            .@"extern", .auto => {
                var result: T = undefined;
                const slice_sizes = if (@hasDecl(T, "proto_slice_lens")) T.proto_slice_lens else .{};
                inline for (@"struct".field_names, @"struct".field_types) |field_name, FieldType| {
                    const is_slice_of: ?type = switch (@typeInfo(FieldType)) {
                        .pointer => |pointer| switch (pointer.size) {
                            .slice => pointer.child,
                            else => null,
                        },
                        else => null,
                    };
                    if (is_slice_of) |Elem| {
                        if (!@hasField(@TypeOf(slice_sizes), field_name)) {
                            @compileError(std.fmt.comptimePrint(
                                "missing \"proto_slice_lens\" entry for field {q}: {s}",
                                .{ field_name, @typeName(T) },
                            ));
                        }
                        const SliceLen: type = @field(slice_sizes, field_name);
                        const slice_len = try readInner(SliceLen, arena, r);
                        const slice = try arena.alloc(Elem, slice_len);
                        for (slice) |*elem| {
                            elem.* = try readInner(Elem, arena, r);
                        }
                        @field(result, field_name) = slice;
                    } else {
                        @field(result, field_name) = try readInner(FieldType, arena, r);
                    }
                }
                return result;
            },
        },
    };
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

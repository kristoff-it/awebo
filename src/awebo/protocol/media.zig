const context = @import("options").context;
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const awebo = @import("../../awebo.zig");

pub const StreamId = packed struct(u32) {
    client_id: awebo.protocol.client.Id,
    kind: StreamKind,

    pub const protocol = struct {};
    pub fn format(sid: StreamId, w: *Io.Writer) !void {
        try w.print("Stream({f}, {t})", .{ sid.client_id, sid.kind });
    }
};

pub const StreamKind = enum(u2) {
    voice = 0,
    camera = 1,
    screen = 2,
    reserved = 3,
};

pub const Format = struct {
    codec: Codec,
    config: Config,

    pub const Codec = enum(u8) {
        h264 = 0,
        hevc = 1,
        av1 = 2,
        ffv1 = 3,

        pub const protocol = struct {};
    };

    pub const protocol = struct {};
};

pub const Config = struct {
    width: u16,
    height: u16,
    fps: u8,

    pub const protocol = struct {};
};

/// Header attached to all UDP messages.
pub const Header = packed struct {
    //  0                   1                   2                   3
    //  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                       IP + UDP Header                         | 28
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                          User ID                  |  CSN  | S | 4 (StreamId)
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                    Packet Sequence Number                     | 4
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                                                               |
    // |              Packet-specific fields and data                  | 1256
    // |                                                               |
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+

    stream_id: StreamId,
    sequence: u32,

    comptime {
        std.debug.assert(@bitSizeOf(Header) == 64);
    }

    /// If there are not enough bytes to parse a Header,
    /// returns null, otherwise returns a header and a slice
    /// to the bytes after the header.
    pub fn parse(data: []u8) ?struct { Header, []u8 } {
        if (data.len < @sizeOf(Header)) return null;
        const header = read.packedStruct(Header, data.ptr);
        return .{ header, data[@sizeOf(Header)..] };
    }

    pub fn serialize(h: Header, dest: []u8) void {
        assert(dest.len > @sizeOf(Header));
        write.packedStruct(Header, dest.ptr, h);
    }
};

/// A open path request sends to the server the same nonce the client
/// received when first asking to join a call over TCP. Confirmation will
/// be sent by the server over TCP if the packet was received and the UDP
/// stream has been opened successfully. If the client doesn't receive such
/// confirmation after a short timeout, it should assume that the packet
/// was lost and send it again. The server should ignore duplicates and
/// spurious requests.
///
/// An open path request is marked by Packet Sequence Number set to 0.
/// Additionally an OpenStream packet must have S (StreamType) set to 0 (2
/// lowest bits of StreamId).
pub const OpenPath = packed struct {
    nonce: u64,

    //  0                   1                   2                   3
    //  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                       IP + UDP Header                         | 28
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                          User ID                  |  CID  | S | 4  (client id << 2)
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                    Packet Sequence Number                     | 4  (end of header)
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                            Nonce                              | 8
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+

    pub fn parse(body: []const u8) ?OpenPath {
        if (body.len != @sizeOf(OpenPath)) return null;
        return read.packedStruct(OpenPath, body.ptr);
    }

    pub inline fn serialize(
        client_id: awebo.protocol.client.Id,
        nonce: u64,
    ) [@sizeOf(Header) + @sizeOf(OpenPath)]u8 {
        const header: Header = .{
            .stream_id = .{
                .client_id = client_id,
                .kind = @fromBackingInt(@intCast(0)),
            },
            .sequence = 0,
        };

        const open: OpenPath = .{
            .nonce = nonce,
        };

        var out: [@sizeOf(Header) + @sizeOf(OpenPath)]u8 = undefined;
        write.packedStruct(Header, &out, header);
        write.packedStruct(OpenPath, out[@sizeOf(OpenPath)..].ptr, open);

        return out;
    }
};

/// A packet containing voice data.
/// Both Packet Sequence Number and Restart Sequence Number start at 1.
/// Contains Opus encoded data, usually smaller than 200 bytes.
pub const Voice = packed struct {
    restart: u32,

    //  0                   1                   2                   3
    //  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                           Header                              | 36
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                   Restart Sequence Number                     | 4
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                            Data                               |  1256
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+

    pub fn parse(body: []const u8) ?struct { Voice, []const u8 } {
        if (body.len < @sizeOf(Voice)) return null;
        return .{
            read.packedStruct(Voice, body.ptr),
            body[@sizeOf(Voice)..],
        };
    }

    pub fn serialize(
        out: []u8,
        stream_type: StreamKind,
        sequence: u32,
        restart: u32,
        data: []const u8,
    ) ![]const u8 {
        const header: Header = .{
            .stream_id = .{
                .client_id = undefined,
                .kind = stream_type,
            },
            .sequence = sequence,
        };

        const voice: Voice = .{
            .restart = restart,
        };

        const end = @sizeOf(Header) + @sizeOf(Voice) + data.len;
        assert(out.len >= end);

        write.packedStruct(Header, out.ptr, header);
        write.packedStruct(Voice, out.ptr + @sizeOf(Header), voice);
        @memcpy(out.ptr + @sizeOf(Header) + @sizeOf(Voice), data);

        return out[0..end];
    }
};

/// Represents a video packet from either the 'camera' or the 'screen' stream.
/// Since video produces big frames, a video packet can be split into multiple
/// chunks. Chunk sequence numbers start at the total number of chunks and
/// are decremented until reaching 0. Chunk ID 0 is always the last UDP packet
/// that makes up a Video packet.
pub const Video = packed struct {
    keyframe: bool,
    chunk_id: u15,
    unused: bool = false,
    total_chunks: u15,

    //  0                   1                   2                   3
    //  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                           Header                              | 36
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |K|          Chunk ID           |U|         Total Chunks        | 4
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                            Data                               |  1258
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+

    /// Number of bytes present in a full chunk.
    /// All chunks are full except the last one, which might be shorter.
    pub const data_per_chunk: usize = 1280 - (@sizeOf(Header) + @sizeOf(Video));

    pub fn parse(body: []u8) ?struct { Video, []u8 } {
        if (body.len < @sizeOf(Video)) return null;
        return .{
            read.packedStruct(Video, body.ptr),
            body[@sizeOf(Video)..],
        };
    }

    pub fn serialize(
        out: []u8,
        stream: StreamId,
        sequence: u32,
        chunk_id: @FieldType(Video, "chunk_id"),
        total_chunks: @FieldType(Video, "total_chunks"),
        keyframe: bool,
        data: []const u8,
    ) ![]const u8 {
        const header: Header = .{
            .stream_id = stream,
            .sequence = sequence,
        };

        const video: Video = .{
            .keyframe = @intFromBool(keyframe),
            .chunk_id = chunk_id,
            .total_chunks = total_chunks,
        };

        const end = @sizeOf(Header) + @sizeOf(Video) + data.len;
        assert(out.len >= end);

        write.packedStruct(Header, out.ptr, header);
        write.packedStruct(Video, out.ptr + @sizeOf(Header), video);
        @memcpy(out.ptr + @sizeOf(Header) + @sizeOf(Video), data);

        return out[0..end];
    }
};

/// Requests to resend one or more UDP packets that make up a Video packet.
/// Can be sent by both clients and server.
pub const ResendVideoChunk = packed struct {
    index: u16 = 0,
    count: u16,
    buf: []u8,

    //  0                   1                   2                   3
    //  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // |                                                               |
    // |                           Header                              | 36
    // |                                                               |
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
    // | 1 |    Number of Chunk IDs    | U |      Chunk ID...          | 2 + (2 * N), N up to 596.
    // +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+

    pub fn init(
        gpa: Allocator,
        stream: StreamId,
        sequence: u32,
        // Number of chunk ids that will be included in this request, must be <= 596
        count: u16,
    ) !ResendVideoChunk {
        assert(count > 0);
        assert(count <= 596);

        const bytes = try gpa.alloc(u8, @sizeOf(Header) + @sizeOf(u16) + count * @sizeOf(u15));

        const header: Header = .{
            .stream_id = stream,
            .sequence = sequence,
        };

        const count_and_flag: u16 = count | (1 << 16);

        @memcpy(bytes.ptr, std.mem.asBytes(&header));
        @memcpy(bytes.ptr + @sizeOf(Header), std.mem.asBytes(&count_and_flag));

        return .{ .count = count, .buf = bytes };
    }

    pub fn add(rvc: *ResendVideoChunk, chunk_id: u15) void {
        const offset = @sizeOf(Header) + @sizeOf(u16) + (rvc.index * @sizeOf(u15));
        @memcpy(rvc.buf.ptr + offset, std.mem.asBytes(&chunk_id));
        rvc.index += 1;
    }

    pub fn finalize(rvc: *const ResendVideoChunk) []const u8 {
        assert(rvc.index == rvc.count);
        return rvc.buf;
    }

    pub fn parse(body: []const u8) []align(1) const u15 {
        if (body.len < 4) return null;
        const count_and_flag: u16 = @bitCast(body[0..2]);
        const flag = count_and_flag & (1 << 16);
        assert(flag != 0);

        const count = count_and_flag - (1 << 16);
        if ((count * 2) != (body.len + 2)) return null; // count mismatch

        const ids: []align(1) u15 = std.mem.bytesAsSlice(u15, body[2..]);
        return ids;
    }
};

pub const read = struct {
    pub fn int(I: type, src: [*]const u8) I {
        return std.mem.readInt(I, @ptrCast(src), .little);
    }

    pub fn packedStruct(T: type, src: [*]const u8) T {
        assert(@typeInfo(T).@"struct".layout == .@"packed");
        return @bitCast(std.mem.readInt(@Int(.unsigned, @sizeOf(T) * 8), @ptrCast(src), .little));
    }
};

pub const write = struct {
    pub fn int(I: type, dest: [*]u8, value: I) void {
        std.mem.writeInt(I, @ptrCast(dest), value, .little);
    }

    pub fn packedStruct(T: type, dest: [*]u8, value: T) void {
        assert(@typeInfo(T).@"struct".layout == .@"packed");
        std.mem.writeInt(@Int(.unsigned, @sizeOf(T) * 8), @ptrCast(dest), @bitCast(value), .little);
    }
};

const Core = @This();

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.core);
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zeit = @import("zeit");
const cli = @import("../cli.zig");
const proto = @import("../proto.zig");
const Host = @import("Host.zig");
const Message = @import("Message.zig");

pub const network = @import("Core/network.zig");
pub const persistence = @import("Core/persistence.zig");

pub const ScreenCapture = @import("media/Screen.zig");
pub const WebcamCapture = @import("media/Webcam.zig");
pub const Audio = @import("media/Audio.zig");
pub const video = @import("media/video.zig");

io: Io,
gpa: Allocator,
/// `undefined` before `Core.run`.
arena: Allocator,
environ: *std.process.Environ.Map,
/// Set to true once data has been loaded from disk.
loaded: std.atomic.Value(bool) = .init(false),
command_queue: Io.Queue(Event),
refresh: *const RefreshFn,
start_time: Io.Timestamp,
cache_path: []const u8 = undefined,
tz: zeit.TimeZone,

/// Protects all the fields after this one.
mutex: Io.Mutex = .init,
hosts: std.ArrayList(Host),
/// Accessed with `Host.AddressAdapter`.
hosts_by_address: std.array_hash_map.Auto(void, void),
hosts_by_id: std.array_hash_map.Auto(Host.Id, void),
next_host_id: Host.Id,
active_host: ?Host.Id,
message_window: Message.Window = .{},

/// Keys and values are owned by `arena` (but the hash map itself is allocated in `gpa`).
cfg: std.StringHashMapUnmanaged([]const u8),

net_packet_buffers: NetPacketBuffers,

active_call: ActiveCall,

audio: Audio,
screen_capture: ScreenCapture = undefined,
webcam_capture: WebcamCapture = undefined,

error_messages: std.ArrayList([]const u8) = .empty,

search_messages: struct {
    mutex: Io.Mutex,
    arena: std.heap.ArenaAllocator.State,
    origin: ?u64,
    query: []const u8,
    results: ?[]const SearchResult,
},

channel_create: struct {
    mutex: Io.Mutex,
    /// If the request succeeds, this is reset to `.none`.
    status: union(enum) {
        none,
        pending: struct {
            host: Host.Id,
            origin: proto.client.OriginId,
        },
        rate_limit,
        no_permission,
        name_taken,
    },
},

host_add_error: ?Host.Connection.FailureReason,

outgoing_media_packet_ready: Io.Event,

next_packet_nonce: proto.client.OriginId,

pub const SearchResult = struct {
    channel: proto.channel.Id,
    id: proto.message.Id,
    created: proto.Date,
    author: proto.user.Id,
    preview: []const u8,
};

const NetPacketBuffers = struct {
    const capacity = 32;
    comptime {
        assert(std.math.isPowerOfTwo(capacity));
    }
    /// `capacity` must be a power of two so that we can use wrapping arithmetic on this type to
    /// create a ring buffer in the `buffers` field.
    const Index = @Int(.unsigned, std.math.log2(capacity));

    buffers: [capacity]std.heap.ArenaAllocator.State,
    available: Io.Semaphore,
    /// This value is truncated to an `Index` before use, so that a simple atomic increment can be
    /// used rather than requiring a cmpxchg loop.
    next_index: std.atomic.Value(usize),
};

pub const Device = @import("Device.zig");
pub const StringPool = @import("StringPool.zig");

pub const RefreshFn = fn (core: *Core, src: std.builtin.SourceLocation, id: ?u64) void;

pub fn getHost(core: *Core, id: Host.Id) ?*Host {
    const index = core.hosts_by_id.getIndex(id) orelse return null;
    return &core.hosts.items[index];
}
pub fn addHost(core: *Core, opts: Host.InitOptions) (Allocator.Error || error{DuplicateHost})!Host.Id {
    const gpa = core.gpa;

    try core.hosts_by_id.ensureUnusedCapacity(gpa, 1);
    try core.hosts.ensureUnusedCapacity(gpa, 1);
    const adapter: Host.AddressAdapter = .{ .hosts = core.hosts.items };
    const gop = try core.hosts_by_address.getOrPutAdapted(gpa, opts.address, adapter);
    if (gop.found_existing) return error.DuplicateHost;
    errdefer _ = core.hosts_by_address.pop().?;

    const host: Host = try .init(core, opts);
    errdefer comptime unreachable;

    const host_id = core.next_host_id;
    core.next_host_id = @fromBackingInt(@backingInt(host_id) + 1);

    assert(gop.index == core.hosts.items.len);
    core.hosts.appendAssumeCapacity(host);

    assert(gop.index == core.hosts_by_id.count());
    core.hosts_by_id.putAssumeCapacityNoClobber(host_id, {});

    core.hosts.items[gop.index].network_manager = core.io.concurrent(
        Core.network.runHostManager,
        .{ core, host_id },
    ) catch |err| switch (err) {
        error.ConcurrencyUnavailable => @panic("concurrency unavailable"),
    };

    return host_id;
}
fn removeHost(core: *Core, host_id: Host.Id) void {
    const active_call_in_this_host: bool = switch (core.active_call) {
        .none => false,
        .connecting => |*ac| ac.host_id == host_id,
        .connected => |*ac| ac.host_id == host_id,
    };
    if (active_call_in_this_host) {
        core.leaveAnyActiveCall();
    }

    const index = core.hosts_by_id.getIndex(host_id) orelse return;
    core.hosts.items[index].deinit(core);

    _ = core.hosts.swapRemove(index);
    core.hosts_by_id.swapRemoveAt(index);
    core.hosts_by_address.swapRemoveAt(index);
}

// This init function should be kept lightweight, we run it in the main thread
// and it blocks showing the initial spinner animation. Core.run will perform
// secondary initialization (eg starting audio) in a separate thread.
pub fn init(
    gpa: Allocator,
    io: Io,
    environ: *std.process.Environ.Map,
    refreshFn: *const RefreshFn,
    command_queue_buffer: []Event,
) !Core {
    return .{
        .gpa = gpa,
        .arena = undefined,
        .io = io,
        .environ = environ,
        .start_time = .now(io, .awake),
        .hosts = .empty,
        .hosts_by_address = .empty,
        .hosts_by_id = .empty,
        .next_host_id = @fromBackingInt(0),
        .active_host = null,
        .refresh = refreshFn,
        .command_queue = .init(command_queue_buffer),
        .tz = zeit.local(gpa, io, .{}) catch |err| {
            cli.fatal("unable to load local timezone: {t}", .{err});
        },
        .webcam_capture = undefined, // inited in Core.run
        .audio = undefined, // inited in Core.run
        .cfg = .empty,
        .net_packet_buffers = .{
            .buffers = @splat(.init),
            .available = .{ .permits = NetPacketBuffers.capacity },
            .next_index = .init(0),
        },
        .active_call = .none,
        .outgoing_media_packet_ready = .unset,
        .next_packet_nonce = 0,
        .search_messages = .{
            .mutex = .init,
            .arena = .init,
            .origin = null,
            .query = &.{},
            .results = null,
        },
        .channel_create = .{
            .mutex = .init,
            .status = .none,
        },
        .host_add_error = null,
    };
}

// Should only denit what is inited in init().
// Resources inited in Core.run should be deinited by Core.run.
pub fn deinit(core: *Core) void {
    const gpa = core.gpa;
    for (core.hosts.items) |*host| {
        host.deinit(core);
    }
    for (&core.net_packet_buffers.buffers) |packet_arena| {
        packet_arena.promote(gpa).deinit();
    }
    core.hosts.deinit(gpa);
    core.hosts_by_address.deinit(gpa);
    core.hosts_by_id.deinit(gpa);
    core.message_window.deinit(gpa);
    core.cfg.deinit(gpa);
    core.tz.deinit();
}

pub fn run(core: *Core) Io.Cancelable!void {
    const io = core.io;
    const gpa = core.gpa;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    core.arena = arena_state.allocator();

    log.debug("started", .{});
    defer log.debug("goodbye", .{});

    log.debug("starting audio support", .{});

    const capture_buf = core.arena.alloc(f32, 4096) catch oom();
    const playback_buf_left = core.arena.alloc(f32, 4096) catch oom();
    const playback_buf_right = core.arena.alloc(f32, 4096) catch oom();

    core.audio.init(gpa, capture_buf, .{ playback_buf_left, playback_buf_right });
    defer core.audio.deinit();

    log.debug("starting screen capture support", .{});
    core.screen_capture.init(core);
    defer core.screen_capture.deinit(core);

    log.debug("discovering camera devices", .{});
    core.webcam_capture.init(core);
    core.webcam_capture.discoverDevicesAndListen(core);
    defer core.webcam_capture.deinit(core);

    log.debug("load state and begin connecting to hosts", .{});
    persistence.load(core) catch return;
    // Default to showing an existing host instead of the "new host" UI if one exists.
    if (core.hosts.items.len > 0) {
        core.active_host = core.hosts_by_id.keys()[0];
    }

    // Done loading, we can now show the main application screen.
    core.loaded.store(true, .unordered);

    defer core.leaveAnyActiveCall();

    while (true) {
        const event = core.command_queue.getOne(io) catch return;
        switch (event) {
            .caller_speaking => |cs| {
                var locked = lockState(core);
                defer locked.unlock();
                switch (core.active_call) {
                    .none => {},
                    .connecting => {},
                    .connected => |*ac| {
                        if (cs.caller) |caller_id| {
                            const audio_stream = ac.voice_streams.get(caller_id) orelse continue;
                            audio_stream.speaking_last_ns = cs.time_ns;
                        } else {
                            ac.self_speaking_last_ns = cs.time_ns;
                        }
                    },
                }
            },
            .host_update => |hu| {
                var locked = lockState(core);
                defer locked.unlock();

                const host = core.getHost(hu.host_id) orelse continue;
                host.connection = hu.new_status;

                if (hu.new_status != .active) {
                    const active_call_in_this_host: bool = switch (core.active_call) {
                        .none => false,
                        .connecting => |*ac| ac.host_id == hu.host_id,
                        .connected => |*ac| ac.host_id == hu.host_id,
                    };
                    if (active_call_in_this_host) {
                        core.leaveAnyActiveCall();
                    }
                }

                if (host.initial_connection) {
                    switch (hu.new_status) {
                        .attempting => {},
                        .failed => |failed| {
                            core.host_add_error = failed.reason;
                            core.removeHost(hu.host_id);
                        },
                        .active => {
                            host.initial_connection = false;
                            try persistence.updateHosts(io, core.hosts.items);
                        },
                    }
                }
            },
            .net_packet => |np| {
                defer core.net_packet_buffers.available.post(io);
                // log.debug("from host {} got {any}", .{ np.host_id, np.packet });
                switch (np.packet) {
                    .authenticate_reply => unreachable, // handled by the network thread
                    .invite_info_reply => unreachable, // handled by the network thread
                    .ping => unreachable, // handled by the network thread

                    .host_sync => |*hs| hostSync(core, np.host_id, hs),
                    .chat_typing => |ct| chatTyping(core, np.host_id, ct),
                    .chat_message_new => |cms| chatMessageNew(core, np.host_id, cms),
                    .chat_history => |chg| chatHistory(core, np.host_id, chg),
                    .media_connection_details => |mcd| mediaConnectionDetails(core, np.host_id, mcd),
                    .callers_update => |cu| callersUpdate(core, np.host_id, cu),

                    .search_messages_reply => |smr| {
                        try core.search_messages.mutex.lock(io);
                        defer core.search_messages.mutex.unlock(io);

                        if (core.search_messages.origin == null or
                            core.search_messages.origin.? != smr.origin)
                        {
                            // These are not the results to our most recent query; ignore.
                            continue;
                        }

                        if (core.search_messages.results != null) {
                            log.warn("server sent duplicate search results", .{});
                            continue;
                        }

                        var search_arena_promoted = core.search_messages.arena.promote(gpa);
                        defer core.search_messages.arena = search_arena_promoted.state;

                        const search_arena = search_arena_promoted.allocator();

                        const results = search_arena.alloc(SearchResult, smr.results.len) catch oom();
                        for (results, smr.results) |*result, proto_result| {
                            result.* = .{
                                .channel = proto_result.channel,
                                .id = proto_result.preview.id,
                                .created = proto_result.preview.created,
                                .author = proto_result.preview.author,
                                .preview = search_arena.dupe(u8, proto_result.preview.text) catch oom(),
                            };
                        }
                        core.search_messages.results = results;
                    },
                    .client_request_reply => |crr| try core.handleRequestReply(np.host_id, crr),
                    .channel_update => |*update| core.channelUpdate(np.host_id, update),
                    .channel_delete => |channel_id| core.channelDelete(np.host_id, channel_id),
                }
            },
            .capture_failed => |kind| {
                var locked = lockState(core);
                defer locked.unlock();
                switch (core.active_call) {
                    .none, .connecting => {},
                    .connected => |*ac| switch (kind) {
                        .camera => {
                            const host = core.getHost(ac.host_id).?;
                            if (ac.sharing_camera != .off) {
                                core.webcam_capture.stopCapture(core);
                                ac.sharing_camera = .off;
                                try core.sendToHost(host, .{ .call_share_end = .{
                                    .kind = .camera,
                                } });
                            }
                            core.error_messages.append(
                                gpa,
                                "camera share was interrupted because of an error (see logs for more info)",
                            ) catch oom();
                        },
                        .screen => {
                            const host = core.getHost(ac.host_id).?;
                            if (ac.sharing_screen != .off) {
                                core.screen_capture.stopCapture(core);
                                ac.sharing_screen = .off;
                                try core.sendToHost(host, .{ .call_share_end = .{
                                    .kind = .screen,
                                } });
                            }
                            core.error_messages.append(
                                gpa,
                                "screen share was interrupted because of an error (see logs for more info)",
                            ) catch oom();
                        },
                    },
                }
            },
            .screen_share_begin => |screen_share| {
                var locked = lockState(core);
                defer locked.unlock();
                const ac = switch (core.active_call) {
                    .none, .connecting => continue,
                    .connected => |*ac| ac,
                };
                switch (ac.sharing_screen) {
                    .requesting_permission, .sharing => continue,
                    .off => {},
                }
                const host = core.getHost(ac.host_id).?;
                const stream_info = core.screen_capture.startCapture(
                    core,
                    screen_share.config,
                    screen_share.display_index,
                ) catch |err| switch (err) {
                    error.OutOfMemory => @panic("out of memory"),
                    error.ConcurrencyUnavailable => @panic("concurrency unavailable"),
                    error.EncoderInitFail => {
                        log.err("failed to start screen share: encoder initialization failed", .{});
                        core.error_messages.append(
                            gpa,
                            "screen share was interrupted due to an error (see logs for more info)",
                        ) catch |inner_err| switch (inner_err) {
                            error.OutOfMemory => @panic("out of memory"),
                        };
                        continue;
                    },
                };
                try core.sendToHost(host, .{ .call_share_begin = .{
                    .origin = now(core),
                    .kind = .screen,
                    .format = stream_info.format,
                    .extradata = stream_info.extradata,
                } });
                ac.sharing_screen = .requesting_permission;
            },
            .screen_share_end => {
                var locked = lockState(core);
                defer locked.unlock();
                const ac = switch (core.active_call) {
                    .none, .connecting => continue,
                    .connected => |*ac| ac,
                };
                switch (ac.sharing_screen) {
                    .off => continue,
                    .requesting_permission, .sharing => {},
                }
                core.screen_capture.stopCapture(core);
                ac.sharing_screen = .off;
                const host = core.getHost(ac.host_id).?;
                try core.sendToHost(host, .{ .call_share_end = .{
                    .kind = .screen,
                } });
            },
            .camera_share_begin => {
                var locked = lockState(core);
                defer locked.unlock();
                const ac = switch (core.active_call) {
                    .none, .connecting => continue,
                    .connected => |*ac| ac,
                };
                switch (ac.sharing_camera) {
                    .requesting_permission, .sharing => continue,
                    .off => {},
                }
                const host = core.getHost(ac.host_id).?;
                const stream_info = core.webcam_capture.startCapture(core) catch |err| switch (err) {
                    error.OutOfMemory => @panic("out of memory"),
                    error.ConcurrencyUnavailable => @panic("concurrency unavailable"),
                    error.EncoderInitFail => {
                        log.err("failed to start camera share: encoder initialization failed", .{});
                        core.error_messages.append(
                            gpa,
                            "screen share was interrupted due to an error (see logs for more info)",
                        ) catch |inner_err| switch (inner_err) {
                            error.OutOfMemory => @panic("out of memory"),
                        };
                        continue;
                    },
                };
                try core.sendToHost(host, .{ .call_share_begin = .{
                    .origin = now(core),
                    .kind = .camera,
                    .format = stream_info.format,
                    .extradata = stream_info.extradata,
                } });
                ac.sharing_camera = .requesting_permission;
            },
            .camera_share_end => {
                var locked = lockState(core);
                defer locked.unlock();
                const ac = switch (core.active_call) {
                    .none, .connecting => continue,
                    .connected => |*ac| ac,
                };
                switch (ac.sharing_camera) {
                    .off => continue,
                    .requesting_permission, .sharing => {},
                }
                core.webcam_capture.stopCapture(core);
                ac.sharing_camera = .off;
                const host = core.getHost(ac.host_id).?;
                try core.sendToHost(host, .{ .call_share_end = .{
                    .kind = .camera,
                } });
            },
            .share_session_join => |stream_id| {
                var locked = lockState(core);
                defer locked.unlock();
                const ac = switch (core.active_call) {
                    .none, .connecting => continue,
                    .connected => |*ac| ac,
                };
                if (ac.video_streams.contains(stream_id)) continue;
                const host = core.getHost(ac.host_id).?;
                const caller_info = host.getClientVoiceCall(stream_id.client_id) orelse continue;
                if (caller_info.channel != ac.channel_id) continue;
                switch (stream_id.kind) {
                    .reserved => unreachable,
                    .voice => unreachable,
                    .camera => if (!caller_info.sharing_camera) continue,
                    .screen => if (!caller_info.sharing_screen) continue,
                }
                try core.sendToHost(host, .{ .call_share_watch = .{
                    .origin = core.now(),
                    .stream = stream_id,
                    .action = .join,
                } });
            },
            .share_session_leave => |stream_id| {
                var locked = lockState(core);
                defer locked.unlock();
                const ac = switch (core.active_call) {
                    .none, .connecting => continue,
                    .connected => |*ac| ac,
                };
                const kv = ac.video_streams.fetchSwapRemove(stream_id) orelse continue;
                kv.value.destroy(gpa);
                const host = core.getHost(ac.host_id).?;
                try core.sendToHost(host, .{ .call_share_watch = .{
                    .origin = core.now(),
                    .stream = stream_id,
                    .action = .leave,
                } });
            },
            .delete_host => |host_id| {
                var locked = lockState(core);
                defer locked.unlock();
                core.removeHost(host_id);
                try persistence.updateHosts(io, core.hosts.items);
            },
        }

        core.refresh(core, @src(), null);
    }
}

pub const Event = union(enum) {
    host_update: struct {
        host_id: Host.Id,
        new_status: Host.Connection,
    },
    caller_speaking: CallerSpeaking,
    net_packet: NetPacket,
    capture_failed: enum { screen, camera },
    screen_share_begin: ScreenShareBegin,
    screen_share_end,
    camera_share_begin,
    camera_share_end,
    share_session_join: proto.media.StreamId,
    share_session_leave: proto.media.StreamId,
    delete_host: Host.Id,

    pub const NetPacket = struct {
        host_id: Host.Id,
        /// Never `.authenticate_reply` or `.invite_info_reply`.
        packet: proto.server.Packet,
    };

    pub const CallerSpeaking = struct {
        time_ns: u64,
        caller: ?proto.client.Id, // null means ourselves
    };

    pub const ScreenShareBegin = struct {
        config: proto.media.Config,
        display_index: ?u32,
    };
};

pub fn putEvent(core: *Core, event: Event) Io.Cancelable!void {
    core.command_queue.putOne(core.io, event) catch |err| switch (err) {
        error.Closed => unreachable, // we never close this queue
        else => |e| return e,
    };
}

fn hostSync(core: *Core, id: Host.Id, hs: *const proto.server.HostSync) void {
    var locked = lockState(core);
    defer locked.unlock();

    log.debug("host sync data: {f}", .{hs});

    if (core.getHost(id)) |host| {
        host.db.conn.transaction() catch host.db.fatal(@src());
        host.sync(core.gpa, hs) catch |err| switch (err) {
            error.OutOfMemory => oom(),
        };
        host.db.conn.commit() catch host.db.fatal(@src());
        host.connection.active.synced = true;
    } else {
        // Not considering this a programming error because it seems possible for
        // a message to be stuck in the queue while this host is being deleted by the user.
        log.debug("received update for host (id={}) that doesn't exist, dropping it", .{id});
    }
}

fn channelUpdate(core: *Core, host_id: Host.Id, update: *const proto.channel.Update) void {
    var locked = lockState(core);
    defer locked.unlock();
    const h = core.getHost(host_id) orelse return;
    h.addOrUpdateChannel(core.gpa, update) catch |err| switch (err) {
        error.OutOfMemory => oom(),
    };
}
fn channelDelete(core: *Core, host_id: Host.Id, channel_id: proto.channel.Id) void {
    var locked = lockState(core);
    defer locked.unlock();
    const h = core.getHost(host_id) orelse return;
    h.removeChannel(channel_id);
}
fn handleRequestReply(core: *Core, host_id: Host.Id, crr: proto.server.ClientRequestReply) Io.Cancelable!void {
    var locked = lockState(core);
    defer locked.unlock();

    log.debug("Reply(m: '{t}' orig: {} res: {t})", .{
        crr.request_tag,
        crr.origin,
        crr.result,
    });

    switch (crr.request_tag) {
        .channel_create => {
            try core.channel_create.mutex.lock(core.io);
            defer core.channel_create.mutex.unlock(core.io);

            switch (core.channel_create.status) {
                .pending => |pending| if (host_id == pending.host and
                    crr.origin == pending.origin)
                {
                    core.channel_create.status = switch (crr.result) {
                        .ok => .none,
                        .rate_limit => .rate_limit,
                        .no_permission => .no_permission,
                        .err => |err| switch (@as(
                            proto.client.ChannelCreate.Error,
                            @fromBackingInt(@intCast(err.code)),
                        )) {
                            .name_taken => .name_taken,
                        },
                    };
                },
                else => {},
            }
        },
        else => log.warn(
            "unhandled ClientRequestReply request tag '{t}'",
            .{crr.request_tag},
        ),
    }
}

fn chatTyping(core: *Core, host_id: Host.Id, ct: proto.server.ChatTyping) void {
    var locked = lockState(core);
    defer locked.unlock();
    const host = core.getHost(host_id) orelse return;
    host.startTyping(ct.uid, ct.channel, core.now());
}

fn chatMessageNew(core: *Core, host_id: Host.Id, cmn: proto.server.ChatMessageNew) void {
    var locked = lockState(core);
    defer locked.unlock();

    const host = core.getHost(host_id) orelse return;
    host.newMessage(&cmn);

    if (core.active_host != null and
        core.active_host.? == host_id and
        host.active_channel != null and
        host.active_channel.? == cmn.channel)
    {
        const chat = &host.getChannel(cmn.channel).?.per_kind.chat;
        chat.new_messages = true;
        if (chat.loaded_all_new_messages) {
            core.message_window.pushNew(core.gpa, .{
                .id = cmn.msg.id,
                .origin = cmn.msg.origin,
                .created = cmn.msg.created,
                .update_uid = cmn.msg.update_uid,
                .kind = .fromProto(cmn.msg.kind),
                .author = cmn.msg.author,
                .text = core.gpa.dupe(u8, cmn.msg.text) catch @panic("oom"),
            }) catch @panic("oom");
        }
    }
}

fn chatHistory(core: *Core, host_id: Host.Id, ch: proto.server.ChatHistory) void {
    const h = core.getHost(host_id) orelse return;
    const channel = h.getChannel(ch.channel) orelse {
        log.err("received a chat history message for a channel that doesn't exist", .{});
        return;
    };

    for (ch.history, 0..) |msg, idx| {
        log.debug("chatHistory channel ({}): saving history message {}", .{ ch.channel, msg });

        if (idx != Message.Window.window_size - 1) {
            h.qs.upsert_message.run(@src(), h.db, .{
                .uid = msg.id,
                .origin = msg.origin,
                .created = msg.created,
                .update_uid = msg.update_uid,
                .channel = ch.channel,
                .kind = .fromProto(msg.kind),
                .author = msg.author,
                .body = msg.text,
                .reactions = null,
            });
        } else {
            // We received a full chunk but we might have already
            // re-connected to another chunk, meaning that we don't
            // necessarily need to create a missing messages marker.

            log.debug("saving missing messages marker at uid = {}", .{msg.id});

            const kind: Message.Kind = if (ch.history[0].id.uid().compare(.gt, ch.history[1].id.uid()))
                .missing_messages_older
            else
                .missing_messages_newer;
            h.qs.insert_message_or_ignore.run(@src(), h.db, .{
                .uid = msg.id,
                .origin = msg.origin,
                .created = msg.created,
                .update_uid = msg.update_uid,
                .channel = ch.channel,
                .kind = kind,
                .author = msg.author,
                .body = msg.text,
            });
        }
    }

    channel.per_kind.chat.waiting_for_history = false;
}
fn callersUpdate(core: *Core, host_id: Host.Id, cu: proto.server.CallersUpdate) void {
    var locked = lockState(core);
    defer locked.unlock();

    const h = core.getHost(host_id) orelse return;

    core.updateActiveCall(host_id, &cu) catch |err| switch (err) {
        error.ConcurrencyUnavailable => @panic("concurrency unavailable"),
        error.OutOfMemory => @panic("out of memory"),
        error.Unexpected => @panic("unexpected"),

        error.DecoderInitFail => @panic("decoder init failure"),

        error.OpusBadArg,
        error.OpusBufferTooSmall,
        error.OpusInternalError,
        error.OpusInvalidPacket,
        error.OpusUnimplemented,
        error.OpusInvalidState,
        => @panic("unexpected opus error"),
    };

    switch (cu.action) {
        .join => |join| h.addToCall(.{
            .client = cu.id,
            .channel = join.voice,
            .muted = join.muted,
            .muted_server = join.muted_server,
            .deafened = join.deafened,
            .sharing_screen = null,
            .sharing_camera = null,
        }),
        .channel_move => @panic("TODO"),
        .audio => |audio| h.updateCallerAudio(.{
            .client = cu.id,
            .deafened = audio.deafened,
            .muted = audio.muted,
            .muted_server = audio.muted_server,
        }),
        .share_begin => |share| h.updateCallerVideo(.{
            .client = cu.id,
            .kind = share.kind,
            .format = share.format,
        }),
        .share_end => |kind| h.updateCallerVideo(.{
            .client = cu.id,
            .kind = kind,
            .format = null,
        }),
        .share_start_watching => |stream| h.startWatchingStream(core.gpa, .{
            .viewer = cu.id,
            .stream = stream,
        }) catch |err| switch (err) {
            error.OutOfMemory => @panic("out of memory"),
        },
        .share_self_start_watching => |start| h.startWatchingStream(core.gpa, .{
            .viewer = cu.id,
            .stream = start.stream_id,
        }) catch |err| switch (err) {
            error.OutOfMemory => @panic("out of memory"),
        },
        .share_stop_watching => |stream| h.stopWatchingStream(.{
            .viewer = cu.id,
            .stream = stream,
        }),
        .leave => h.removeFromCall(cu.id),
    }
}

fn mediaConnectionDetails(
    core: *Core,
    host_id: Host.Id,
    mcd: proto.server.MediaConnectionDetails,
) void {
    const io = core.io;

    var locked = lockState(core);
    defer locked.unlock();

    switch (core.active_call) {
        .none => {
            log.debug("ignoring media connection info because we are not trying to join a call", .{});
            return;
        },
        .connected => {
            log.debug("ignoring media connection info because we are already in a call", .{});
            return;
        },
        .connecting => |*connecting| {
            if (host_id != connecting.host_id or mcd.voice != connecting.channel_id) {
                log.debug("ignoring media connecting info for different voice channel", .{});
                return;
            }
            if (connecting.media_manager != null) {
                log.debug("ignoring media connection info because we already have a media manager", .{});
                return;
            }

            const host = core.getHost(connecting.host_id) orelse return;
            const host_client_id = host.activeClientId() orelse return;
            const host_tcp_addr = host.connection.active.conn.address; // the `activeClientId` call above checked that we're connected

            core.screen_capture.vc.packets.reset();
            core.webcam_capture.vc.packets.reset();
            core.audio.capture_packets.reset();

            connecting.media_manager = io.concurrent(network.runHostMediaManager, .{
                core,
                host_tcp_addr,
                host_client_id,
                mcd.nonce,
            }) catch |err| switch (err) {
                error.ConcurrencyUnavailable => @panic("no concurrency"),
            };
        },
    }
}

pub const Locked = struct {
    core: *Core,

    pub fn unlock(l: *Locked) void {
        const core = l.core;
        const io = core.io;
        core.mutex.unlock(io);
        l.* = undefined;
    }
};

pub fn lockStateCancelable(core: *Core) !Locked {
    const io = core.io;
    try core.mutex.lock(io);
    return .{ .core = core };
}

pub fn lockState(core: *Core) Locked {
    const io = core.io;
    core.mutex.lockUncancelable(io);
    return .{ .core = core };
}
pub const DeviceSelection = struct {
    device: ?Device,
};
pub const UpdateDevicesEvent = union(enum) {
    device_removed: Device,
    device_added: Device,
    device_name_changed: struct {
        old_name: StringPool.String,
        new_name: StringPool.String,
        token: StringPool.String,
    },
};

pub const ActiveCall = union(enum) {
    none,
    connecting: struct {
        host_id: Host.Id,
        channel_id: proto.channel.Id,
        media_manager: ?Io.Future(void),
    },
    connected: struct {
        host_id: Host.Id,
        channel_id: proto.channel.Id,

        sharing_camera: ShareStatus,
        sharing_screen: ShareStatus,

        self_speaking_last_ns: u64,
        voice_streams: std.array_hash_map.Auto(proto.client.Id, *Audio.Caller),
        video_streams: std.array_hash_map.Auto(proto.media.StreamId, *video.Stream),

        media_manager: Io.Future(void),
    },

    pub const ShareStatus = enum {
        off,
        requesting_permission,
        sharing,
    };
};
fn leaveAnyActiveCall(core: *Core) void {
    const io = core.io;
    const gpa = core.gpa;
    switch (core.active_call) {
        .none => {},
        .connecting => |*connecting| {
            if (connecting.media_manager) |*media_manager| {
                media_manager.cancel(io);
            }
            core.active_call = .none;
        },
        .connected => |*ac| {
            ac.media_manager.cancel(io);
            core.audio.callEnd();
            if (ac.sharing_camera != .off) core.webcam_capture.stopCapture(core);
            if (ac.sharing_screen != .off) core.screen_capture.stopCapture(core);
            for (ac.voice_streams.values()) |audio_stream| audio_stream.destroy();
            for (ac.video_streams.values()) |video_stream| video_stream.destroy(gpa);
            ac.voice_streams.deinit(gpa);
            ac.video_streams.deinit(gpa);
            core.active_call = .none;
        },
    }
}
fn updateActiveCall(core: *Core, host_id: Host.Id, packet: *const proto.server.CallersUpdate) !void {
    const gpa = core.gpa;

    const active_call = switch (core.active_call) {
        .none => return,

        // If we see ourselves join a call we are trying to connect to, that means we got our wish
        // and should update `core.active_call`!
        .connecting => |connecting| {
            const host = core.getHost(connecting.host_id).?; // the host must exist to try and join a call
            const self_client_id = host.activeClientId().?; // we must be connected to the host to try and join a call
            if (host_id == connecting.host_id and
                packet.id == self_client_id and
                connecting.media_manager != null and
                packet.action == .join and
                packet.action.join.voice == connecting.channel_id)
            {
                // Activate audio capture, which we know will not fail for missing
                // microphone permissions because callJoin esures it.
                core.audio.callBegin(self_client_id);

                const channel_id = connecting.channel_id;

                core.active_call = .{ .connected = .{
                    .host_id = connecting.host_id,
                    .channel_id = channel_id,
                    .sharing_camera = .off,
                    .sharing_screen = .off,
                    .self_speaking_last_ns = 0,
                    .voice_streams = .empty,
                    .video_streams = .empty,
                    .media_manager = connecting.media_manager.?,
                } };

                // Set up our voice streams for everyone already in the call.
                const voice_streams = &core.active_call.connected.voice_streams;
                var it = host.iterateCallers(channel_id);
                while (it.next(host)) |caller| {
                    const gop = try voice_streams.getOrPut(gpa, caller.client_id);
                    assert(!gop.found_existing); // `Host` should not contain duplicate clients
                    errdefer _ = voice_streams.pop().?;
                    gop.value_ptr.* = try .create(gpa, core);
                }
            }
            return;
        },

        // If this event relates to a call we are currently in, we may need to update some of the
        // active call state (e.g. stop watching a video stream that has stopped).
        .connected => |*ac| ac,
    };

    const host = core.getHost(active_call.host_id).?; // the host must exist to be in a call
    const self_client_id = host.activeClientId().?; // we must be connected to the host to be in a call

    switch (packet.action) {
        .share_begin => {},
        .audio => {},
        .share_start_watching => {},
        .share_stop_watching => {},

        // If the server allows us to watch a video stream, we need to begin streaming it.
        .share_self_start_watching => |start_watching| {
            if (packet.id != self_client_id) {
                log.warn("server sent 'share_self_start_watching' packet for different client", .{});
                return;
            }
            const kind: proto.media.StreamKind.Video = switch (start_watching.stream_id.kind) {
                .camera => .camera,
                .screen => .screen,
                .voice, .reserved => |kind| {
                    log.warn("server sent 'share_self_start_watching' packet with invalid stream kind '{t}'", .{kind});
                    return;
                },
            };
            const gop = try active_call.video_streams.getOrPut(gpa, start_watching.stream_id);
            if (!gop.found_existing) {
                errdefer _ = active_call.video_streams.pop().?;
                gop.value_ptr.* = try .create(
                    core,
                    kind,
                    start_watching.format,
                    start_watching.extradata,
                );
            }
        },

        // If a new voice stream is available, we need to begin streaming it.
        .join => |join| if (join.voice == active_call.channel_id and packet.id != self_client_id) {
            const gop = try active_call.voice_streams.getOrPut(gpa, packet.id);
            if (!gop.found_existing) {
                errdefer _ = active_call.voice_streams.pop().?;
                gop.value_ptr.* = try .create(gpa, core);
            }
        },

        // If an audio or video stream ends, we need to stop streaming it.
        .share_end => |kind| {
            if (active_call.video_streams.fetchSwapRemove(.{
                .client_id = packet.id,
                .kind = kind.toStreamKind(),
            })) |kv| {
                kv.value.destroy(gpa);
            }
        },
        .leave => if (packet.id == self_client_id) {
            // We were removed!
            core.leaveAnyActiveCall();
        } else {
            // Stop listening to voice stream
            if (active_call.voice_streams.fetchSwapRemove(packet.id)) |kv| {
                kv.value.detachAndDestroy(&core.audio);
            }
            // Stop watching camera stream
            if (active_call.video_streams.fetchSwapRemove(.{
                .client_id = packet.id,
                .kind = .camera,
            })) |kv| {
                kv.value.destroy(gpa);
            }
            // Stop watching screen stream
            if (active_call.video_streams.fetchSwapRemove(.{
                .client_id = packet.id,
                .kind = .screen,
            })) |kv| {
                kv.value.destroy(gpa);
            }
        },

        .channel_move => @panic("TODO"), // this is like 'leave' and 'join' combined
    }
}

pub fn chatHistoryGet(
    core: *Core,
    host: *Host,
    channel_id: proto.channel.Id,
    from_uid: proto.Uid,
    direction: proto.client.ChatHistoryGet.Direction,
) Io.Cancelable!void {
    try core.sendToHost(host, .{ .chat_history_get = .{
        .chat_channel = channel_id,
        .origin = 0,
        .direction = direction,
        .from_uid = from_uid,
    } });
}

pub fn chatTypingNotify(core: *Core, host_id: Host.Id, channel_id: proto.channel.Id) !void {
    const host = core.getHost(host_id) orelse return;
    // Throttle to 2 seconds
    const throttle = 2 * std.time.ns_per_s;
    const timestamp = core.now();
    if (host.last_sent_typing) |last_typing_timestamp| {
        if (timestamp -% last_typing_timestamp <= throttle) return;
    }
    host.last_sent_typing = timestamp;

    try core.sendToHost(host, .{ .chat_typing_notify = .{
        .channel = channel_id,
    } });
}

/// On error return, the message was not scheduled for sending and should be
/// left untouched in the UI text input element, letting the user know that
/// more resources must be freed in order to be able to complete the operation.
pub fn messageSend(core: *Core, host_id: Host.Id, channel_id: proto.channel.Id, text: []const u8) !void {
    const gpa = core.gpa;
    const host = core.getHost(host_id) orelse return;
    const origin = core.now();
    try core.sendToHost(host, .{ .chat_message_send = .{
        .origin = origin,
        .channel = channel_id,
        .text = text,
    } });
    try host.addPendingMessage(gpa, channel_id, origin, text);
    host.last_sent_typing = null;

    if (core.active_host != null and
        core.active_host.? == host_id and
        host.active_channel != null and
        host.active_channel.? == channel_id)
    {
        // Ensure we automatically scroll down to the pending message preview if necessary.
        const chat = &host.getChannel(channel_id).?.per_kind.chat;
        chat.new_messages = true;
    }
}

pub fn callJoin(
    core: *Core,
    host_id: Host.Id,
    voice_id: proto.channel.Id,
) !Core.Audio.CapturePermission {
    // We ensure now that we can use the microphone but the actual audio
    // activation will happen once we receve MediaConnectionDetails from
    // the host.
    const permission = core.audio.ensureCapturePermission();
    if (permission != .granted) return permission;

    const host = core.getHost(host_id) orelse return .granted;

    log.debug("call join: '{}'", .{voice_id});

    try core.callLeave();

    try core.sendToHost(host, .{ .call_join = .{
        .voice = voice_id,
        .origin = core.now(),
        .muted = core.audio.capture_mute_state == .muted,
        .deafened = core.audio.playback_mute_state == .muted,
    } });

    assert(core.active_call == .none);
    core.active_call = .{ .connecting = .{
        .host_id = host_id,
        .channel_id = voice_id,
        .media_manager = null,
    } };
    return .granted;
}

pub fn callSetMute(core: *Core, new_state: Audio.DeviceMuteState) Io.Cancelable!void {
    const host_id: Host.Id = switch (core.active_call) {
        .none, .connecting => return,
        .connected => |*ac| ac.host_id,
    };
    const transition = core.audio.setCaptureMute(new_state) catch {
        log.debug("unable to toggle capture mute state", .{});
        return;
    };
    if (transition) {
        const host = core.getHost(host_id) orelse return;
        try core.sendToHost(host, .{ .call_update = .{
            .muted = new_state == .muted,
            .deafened = false,
        } });
        core.refresh(core, @src(), 0);
    }
}

pub fn callLeave(core: *Core) !void {
    const host_id: Host.Id = switch (core.active_call) {
        .none => return,
        .connecting => |*ac| ac.host_id,
        .connected => |*ac| ac.host_id,
    };
    if (core.getHost(host_id)) |host| {
        try core.sendToHost(host, .call_leave);
    }
    core.leaveAnyActiveCall();
    assert(core.active_call == .none);
}

pub fn now(core: *Core) u64 {
    const io = core.io;
    const n = Io.Clock.awake.now(io);
    return @intCast(core.start_time.durationTo(n).toNanoseconds());
}

pub fn newPacketNonce(core: *Core) proto.client.OriginId {
    const nonce = core.next_packet_nonce;
    core.next_packet_nonce += 1;
    return nonce;
}

/// Called from TCP network threads. Acquires a buffer from `net_packet_buffers` to hold an incoming
/// packet. The caller is responsible for promoting the arena state, clearing its old contents, and
/// saving the new arena state to the pointer (which must be done *before* submitting the packet).
pub fn nextPacketBuffer(core: *Core) Io.Cancelable!*std.heap.ArenaAllocator.State {
    try core.net_packet_buffers.available.wait(core.io);
    const index: NetPacketBuffers.Index = @truncate(
        core.net_packet_buffers.next_index.fetchAdd(1, .monotonic),
    );
    return &core.net_packet_buffers.buffers[index];
}

pub fn sendToHost(core: *Core, host: *Host, packet: proto.client.Packet) Io.Cancelable!void {
    var aw: Io.Writer.Allocating = .init(core.gpa);
    defer aw.deinit();
    packet.write(&aw.writer) catch |err| switch (err) {
        error.WriteFailed => oom(),
        error.SliceTooBig => @panic("tried to serialize invalid packet"),
    };
    const slice = aw.toOwnedSlice() catch |err| switch (err) {
        error.OutOfMemory => oom(),
    };
    log.debug("queueing {d} bytes to send to server", .{slice.len});
    host.connection.active.conn.write_queue.putOne(core.io, slice) catch |err| switch (err) {
        error.Closed => unreachable, // we never close this queue
        else => |e| return e,
    };
}

fn oom() noreturn {
    @panic("oom");
}

test {
    _ = Audio;
}

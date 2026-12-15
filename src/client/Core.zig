const Core = @This();

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.core);
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zeit = @import("zeit");
const cli = @import("../cli.zig");
const awebo = @import("../awebo.zig");
const proto = @import("../proto.zig");
const Host = awebo.Host;
const HostId = awebo.Host.ClientOnly.Id;
const Channel = awebo.Channel;
const Chat = Channel.Chat;
const Voice = Channel.Voice;
const network = @import("Core/network.zig");
const persistence = @import("Core/persistence.zig");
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
/// Set to an error message when the core logic encounters an unrecoverable error.
/// The application should show an error dialog and shutdown when this happens.
failure: UnrecoverableFailure = .none,
hosts: Hosts = .{},
active_host: awebo.Host.ClientOnly.Id = 0,
message_window: awebo.Channel.Chat.MessageWindow = .{},

/// Keys and values are owned by `arena` (but the hash map itself is allocated in `gpa`).
cfg: std.StringHashMapUnmanaged([]const u8),

net_packet_buffers: NetPacketBuffers,

active_call: ?ActiveCall = null,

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

outgoing_media_packet_ready: Io.Event,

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

pub const ui = @import("Core/ui.zig");
pub const Device = @import("Device.zig");
pub const StringPool = @import("StringPool.zig");

pub const RefreshFn = fn (core: *Core, src: std.builtin.SourceLocation, id: ?u64) void;

pub const UnrecoverableFailure = union(enum) {
    none,
    audio_process_init: anyerror,
    db_load: anyerror,
};

pub const Hosts = struct {
    last_id: u32 = 0,
    items: std.AutoArrayHashMapUnmanaged(Host.ClientOnly.Id, Host) = .{},
    identities: std.StringHashMapUnmanaged(Host.ClientOnly.Id) = .{},

    pub fn get(hosts: @This(), id: Host.ClientOnly.Id) ?*Host {
        return hosts.items.getPtr(id);
    }

    pub fn add(
        hosts: *@This(),
        core: *Core,
        identity: []const u8,
        username: []const u8,
        password: []const u8,
        save: bool,
    ) error{ DuplicateHost, OutOfMemory }!*Host {
        const gpa = core.gpa;
        const io = core.io;
        const index_gop = try hosts.identities.getOrPut(gpa, identity);
        if (index_gop.found_existing) return error.DuplicateHost;
        errdefer _ = hosts.identities.remove(identity);

        hosts.last_id += 1;
        index_gop.value_ptr.* = hosts.last_id;

        const gop = try hosts.items.getOrPutValue(gpa, hosts.last_id, .{
            .client = .{
                .identity = identity,
                .host_id = hosts.last_id,
                .username = username,
                .password = password,
            },
        });

        // We gained a new server, let's update our persisted data.
        if (save) persistence.updateHosts(io, hosts.items.values()) catch |err| {
            log.err("error while saving config: {t}", .{err});
        };
        return gop.value_ptr;
    }
};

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
        .outgoing_media_packet_ready = .unset,
        .search_messages = .{
            .mutex = .init,
            .arena = .init,
            .origin = null,
            .query = &.{},
            .results = null,
        },
    };
}

// Should only denit what is inited in init().
// Resources inited in Core.run should be deinited by Core.run.
pub fn deinit(core: *Core) void {
    const gpa = core.gpa;
    for (&core.net_packet_buffers.buffers) |packet_arena| {
        packet_arena.promote(gpa).deinit();
    }
    for (core.hosts.items.values()) |*host| {
        host.deinit(gpa);
    }
    core.hosts.identities.deinit(gpa);
    core.hosts.items.deinit(gpa);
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
    var first_connect_group: Io.Group = .init;
    defer first_connect_group.cancel(io);
    {
        persistence.load(core) catch return;
        const hosts = core.hosts.items.values();
        for (hosts) |h| first_connect_group.async(io, network.runHostManager, .{
            core,
            .{
                .connect = .{
                    .host_id = h.client.host_id,
                    .max_uid = h.client.max_uid,
                },
            },
            h.client.identity,
            h.client.username,
            h.client.password,
        });
    }

    // Done loading, we can now show the main application screen.
    core.loaded.store(true, .unordered);

    defer {
        if (core.active_call) |*ac| {
            ac.disconnectAndDeinit(core);
            core.active_call = null;
        }
    }

    while (true) {
        const event = core.command_queue.getOne(io) catch return;
        switch (event) {
            .caller_speaking => |cs| {
                var locked = lockState(core);
                defer locked.unlock();
                const ac = &(core.active_call orelse continue);
                const caller_id = cs.caller orelse ac.caller_id orelse continue;
                const caller = ac.callers.get(caller_id) orelse continue;
                caller.audio.speaking_last_ns = cs.time_ns;
            },
            .host_update => |hu| {
                var locked = lockState(core);
                defer locked.unlock();
                const host = core.hosts.get(hu.host_id).?;
                host.client.status = hu.new_status;
            },
            .net_packet => |np| {
                defer core.net_packet_buffers.available.post(io);
                // log.debug("from host {} got {any}", .{ np.host_id, np.packet });
                switch (np.packet) {
                    .authenticate_reply => unreachable, // handled by the network thread
                    .invite_info_reply => unreachable, // handled by the network thread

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
                    .client_request_reply => |crr| core.handleRequestReply(crr),
                    .channels_update => |cu| core.channelsUpdate(cu),
                }
            },
            .capture_failed => |kind| {
                if (core.active_call) |*ac| {
                    switch (kind) {
                        .screen => {
                            if (ac.screen != .off) ac.screenshareEnd(core) catch oom();
                            core.error_messages.append(
                                gpa,
                                "screen share was interrupted because of an error (see logs for more info)",
                            ) catch oom();
                        },
                        .camera => {
                            if (ac.camera != .off) ac.cameraShareEnd(core) catch oom();
                            core.error_messages.append(
                                gpa,
                                "camera share was interrupted because of an error (see logs for more info)",
                            ) catch oom();
                        },
                    }
                }
            },
        }

        core.refresh(core, @src(), null);
    }
}

pub const Event = union(enum) {
    host_update: struct {
        host_id: awebo.Host.ClientOnly.Id,
        new_status: awebo.Host.ClientOnly.Status,
    },
    caller_speaking: CallerSpeaking,
    net_packet: NetPacket,
    capture_failed: enum { screen, camera },

    pub const NetPacket = struct {
        host_id: awebo.Host.ClientOnly.Id,
        /// Never `.authenticate_reply` or `.invite_info_reply`.
        packet: proto.server.Packet,
    };

    pub const CallerSpeaking = struct {
        time_ns: u64,
        caller: ?proto.client.Id, // null means ourselves
    };
};

pub fn putEvent(core: *Core, event: Event) error{ Canceled, Closed }!void {
    return core.command_queue.putOne(core.io, event);
}

fn hostSync(core: *Core, id: HostId, hs: *const proto.server.HostSync) void {
    var locked = lockState(core);
    defer locked.unlock();

    log.debug("host sync data: {f}", .{hs});

    if (core.hosts.get(id)) |host| {
        const db = host.client.db;
        db.conn.transaction() catch db.fatal(@src());
        host.sync(core.gpa, hs);
        db.conn.commit() catch db.fatal(@src());
    } else {
        // Not considering this a programming error because it seems possible for
        // a message to be stuck in the queue while this host is being deleted by the user.
        log.debug("received update for host (id={}) that doesn't exist, dropping it", .{id});
    }
}

fn channelsUpdate(core: *Core, cu: proto.server.ChannelsUpdate) void {
    const gpa = core.gpa;

    var locked = lockState(core);
    defer locked.unlock();

    const h = core.hosts.get(1).?;
    switch (cu.op) {
        .create => {
            for (cu.channels) |channel| {
                h.client.qs.upsert_channel.run(@src(), h.client.db, .{
                    .id = channel.id,
                    .update_uid = channel.update_uid,
                    .section = null,
                    .sort = 0,
                    .name = channel.name,
                    .kind = channel.kind,
                    .privacy = channel.privacy,
                });
                h.channels.set(gpa, .{
                    .id = channel.id,
                    .name = gpa.dupe(u8, channel.name) catch |err| switch (err) {
                        error.OutOfMemory => oom(),
                    },
                    .update_uid = channel.update_uid,
                    .privacy = channel.privacy,
                    .kind = switch (channel.kind) {
                        .chat => .{ .chat = .{} },
                        .voice => .{ .voice = .{} },
                    },
                }) catch |err| switch (err) {
                    error.OutOfMemory => oom(),
                };
            }
        },
        .delete => {},
    }
}
fn handleRequestReply(core: *Core, crr: proto.server.ClientRequestReply) void {
    var locked = lockState(core);
    defer locked.unlock();

    log.debug("Reply(m: '{t}' orig: {} res: {t})", .{
        crr.request_tag,
        crr.origin,
        crr.result,
    });

    switch (crr.request_tag) {
        .channel_create => {
            const h = core.hosts.get(1).?;

            if (h.client.pending_requests.get(crr.origin)) |status| {
                const new: ui.ChannelCreate.Status.Enum = switch (crr.result) {
                    .ok => .ok,
                    .rate_limit => .rate_limit,
                    .no_permission => .no_permission,
                    .err => |err| @fromBackingInt(@intCast(err.code)),
                };

                @atomicStore(u8, status, @backingInt(new), .release);
            }
        },
        else => log.warn(
            "unhandled ClientRequestReply request tag '{t}'",
            .{crr.request_tag},
        ),
    }
}

fn chatTyping(core: *Core, host_id: HostId, ct: proto.server.ChatTyping) void {
    var locked = lockState(core);
    defer locked.unlock();

    const h = core.hosts.get(host_id).?;
    const u = h.users.get(ct.uid).?;
    const c = &h.channels.get(ct.channel).?.kind.chat;

    _ = c.client.typing.orderedRemove(u.id);
    c.client.typing.putNoClobber(core.gpa, u.id, core.now()) catch oom();
}

fn chatMessageNew(core: *Core, host_id: HostId, cmn: proto.server.ChatMessageNew) void {
    var locked = lockState(core);
    defer locked.unlock();

    const h = core.hosts.get(host_id).?;
    const channel = h.channels.get(cmn.channel).?;
    const chat = &channel.kind.chat;
    const u = h.users.get(cmn.msg.author).?;

    const db = h.client.db;
    const new = cmn.msg;
    h.client.qs.insert_message.run(@src(), db, .{
        .uid = new.id,
        .origin = new.origin,
        .created = new.created,
        .update_uid = new.update_uid,
        .channel = cmn.channel,
        .kind = .fromProto(new.kind),
        .author = new.author,
        .body = new.text,
    });
    _ = chat.client.typing.orderedRemove(u.id);

    if (cmn.origin != 0) {
        if (chat.client.pending_messages.orderedRemove(cmn.origin)) {
            core.refresh(core, @src(), 0);
        }
    }

    if (host_id == core.active_host) {
        if (h.client.active_channel) |ac| {
            if (ac == channel.id) {
                chat.client.new_messages = true;
                if (chat.client.loaded_all_new_messages) {
                    core.message_window.pushNew(core.gpa, .{
                        .id = new.id,
                        .origin = new.origin,
                        .created = new.created,
                        .update_uid = new.update_uid,
                        .kind = .fromProto(new.kind),
                        .author = new.author,
                        .text = core.gpa.dupe(u8, new.text) catch @panic("oom"),
                    }) catch @panic("oom");
                }
            }
        }
    }
}

fn chatHistory(core: *Core, host_id: HostId, ch: proto.server.ChatHistory) void {
    const h = core.hosts.get(host_id).?;
    const channel = h.channels.get(ch.channel) orelse {
        log.err("received a chat history message for a channel that doesn't exist", .{});
        return;
    };

    for (ch.history, 0..) |msg, idx| {
        log.debug("chatHistory channel ({}): saving history message {}", .{ ch.channel, msg });

        if (idx != awebo.Channel.window_size - 1) {
            h.client.qs.upsert_message.run(@src(), h.client.db, .{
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

            const kind: awebo.Message.Kind = if (ch.history[0].id.uid().compare(.gt, ch.history[1].id.uid()))
                .missing_messages_older
            else
                .missing_messages_newer;
            h.client.qs.insert_message_or_ignore.run(@src(), h.client.db, .{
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

    channel.kind.chat.client.state = .ready;
    if (ch.history.len < awebo.Channel.window_size) {
        channel.kind.chat.client.fetched_all_old_messages = true;
    }
}
fn callersUpdate(core: *Core, host_id: HostId, cu: proto.server.CallersUpdate) void {
    var locked = lockState(core);
    defer locked.unlock();

    const h = core.hosts.get(host_id).?;

    if (core.active_call) |*ac| ac.callersUpdate(core, h, cu);

    switch (cu.action) {
        .join => |join| {
            h.client.callers.set(core.gpa, .{
                .id = cu.id,
                .voice = join.voice,
                .state = .{
                    .muted = join.muted,
                    .muted_server = join.muted_server,
                    .deafened = join.deafened,
                    .watching = .empty,
                    .share = .{ .screen = null, .camera = null },
                },
            }) catch oom();
        },
        .channel_move => unreachable, //TODO
        .audio => |audio| {
            const caller = h.client.callers.get(cu.id) orelse return;
            caller.state.deafened = audio.deafened;
            caller.state.muted = audio.muted;
            caller.state.muted_server = audio.muted_server;
        },
        .share_begin => |share| h.client.callers.addStream(
            .{
                .client_id = cu.id,
                .kind = switch (share.kind) {
                    .screen => .screen,
                    .camera => .camera,
                },
            },
            share.format,
        ),
        .share_watch_join => |swj| h.client.callers.addViewer(
            core.gpa,
            cu.id,
            swj.stream,
        ) catch oom(),
        .share_watch_leave => |swl| h.client.callers.removeViewer(
            cu.id,
            swl.stream,
        ),
        .share_end => |kind| h.client.callers.removeStream(.{
            .client_id = cu.id,
            .kind = switch (kind) {
                .screen => .screen,
                .camera => .camera,
            },
        }),
        .leave => {
            h.client.callers.remove(cu.id) catch oom();
        },
    }
}

fn mediaConnectionDetails(
    core: *Core,
    host_id: HostId,
    mcd: proto.server.MediaConnectionDetails,
) void {
    const io = core.io;

    var locked = lockState(core);
    defer locked.unlock();

    // Only trust the server if we have expressed the intent to join a call.
    // The intent is represented by having a non-null core.active_call.
    const ac = &(core.active_call orelse {
        log.debug(
            "ignoring media connection info as we don't want to be in a call anymore",
            .{},
        );
        return;
    });

    // Only trust the server if the call is in the host and channel we want to join.
    if (ac.host_id != host_id or ac.voice_id != mcd.voice) {
        log.debug(
            "ignoring info for channel we don't care about",
            .{},
        );
        return;
    }

    // Ignore the message if the user has already decided to quit the call.
    if (ac.status.updateCompare(core, @src(), .intent, .connecting) != .intent) {
        log.debug(
            "ignoring media connection info, already connected or quit",
            .{},
        );
    }

    // Reaching this point means:
    // - We have an active intent to be in a call.
    // - The right server has given us MCD for the right channel.
    // - The active_call has successfully transitioned state to 'connecting'.

    const host = core.hosts.get(host_id).?;
    if (host.client.callers.getVoiceRoom(ac.voice_id)) |callers| {
        for (callers) |c| {
            const gop = ac.callers.getOrPut(core.gpa, c) catch oom();
            if (!gop.found_existing) {
                gop.value_ptr.* = .{
                    .audio = Audio.Caller.create(core.gpa, core) catch oom(),
                    .screen = null,
                };
            }
        }
    }

    core.screen_capture.vc.packets.reset();
    core.webcam_capture.vc.packets.reset();
    core.audio.capture_packets.reset();

    // Activate audio streams, which we know will not fail for missing
    // microphone permissions because callJoin esures it.
    core.audio.callBegin();
    ac.manager_future = io.concurrent(network.runHostMediaManager, .{
        core,
        host.client.status.synced,
        host.client.id,
        mcd.nonce,
    }) catch @panic("no concurrency");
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

pub const ActiveCall = struct {
    host_id: Host.ClientOnly.Id,
    voice_id: proto.channel.Id,
    caller_id: ?proto.client.Id,
    status: Status,
    manager_future: ?Io.Future(void),
    callers: std.array_hash_map.Auto(proto.client.Id, Caller),

    /// The user has pressed the mute button and expressed the intent of
    /// staying muted. The server might apply server-side mute but, once
    /// that ends, this variable is the source of truth for whether to
    /// unmute the audio interface or not.
    ///
    /// Lastly, the audio interface also has a muted state but that
    /// represents the state of the audio device, not the user intent. For
    /// example when we are affected by server side mute the audio
    /// interface will be set to muted as well, but this variable will be
    /// still set to `unmuted`, which should result in the audio device
    /// becoming unmuted once server mute ends.
    muted: Audio.DeviceMuteState,
    screen: ShareStatus,
    camera: ShareStatus,

    pub const Caller = struct {
        audio: *Audio.Caller,
        screen: ?*video.Stream = null,
        camera: ?*video.Stream = null,
    };

    pub const ShareStatus = enum {
        off,
        requesting_permission,
        sharing,
    };

    pub const Status = ui.AtomicEnum(true, .intent, &.{
        .connecting,
        .connected,
        .disconnected,
    }, &.{.quit});

    pub fn getVoice(ac: *const ActiveCall, core: *Core) *Voice {
        return core.hosts.get(ac.host_id).?.shared.voices.get(ac.voice_id).?;
    }

    pub fn screenshareBegin(
        ac: *ActiveCall,
        core: *Core,
        config: proto.media.Config,
        display_index: ?u32,
    ) !void {
        assert(ac.screen == .off);
        const format = try core.screen_capture.startCapture(core, config, display_index);

        const host = core.hosts.get(ac.host_id).?;

        try core.sendToHost(host, .{ .call_share_begin = .{
            .origin = now(core),
            .format = format,
            .kind = .screen,
        } });

        ac.screen = .requesting_permission;
    }

    pub fn screenCaptureServerReply(ac: *ActiveCall, core: *Core, ok: bool) void {
        if (true) @panic("todo");
        if (ac.screen != .requesting_permission) {
            // We are not trying to start a screenshare, ignore.
            return;
        }

        if (ok) {
            ac.screen = .sharing;
            core.screen_capture.send.store(true, .unordered);
        } else {
            @panic("TODO");
        }
    }

    pub fn screenshareEnd(ac: *ActiveCall, core: *Core) !void {
        assert(ac.screen != .off);
        core.screen_capture.stopCapture(core);
        ac.screen = .off;

        const host = core.hosts.get(ac.host_id).?;
        try core.sendToHost(host, .{ .call_share_end = .{
            .kind = .screen,
        } });
    }

    pub fn cameraShareBegin(ac: *ActiveCall, core: *Core) !void {
        assert(ac.camera == .off);
        const format = try core.webcam_capture.startCapture(core);

        const host = core.hosts.get(ac.host_id).?;
        try core.sendToHost(host, .{ .call_share_begin = .{
            .origin = now(core),
            .format = format,
            .kind = .camera,
        } });
        ac.camera = .requesting_permission;
    }

    pub fn cameraShareServerReply(ac: *ActiveCall, core: *Core, ok: bool) void {
        if (true) @panic("todo");
        if (ac.camera != .requesting_permission) {
            // We are not trying to start a camera share, ignore.
            return;
        }

        if (ok) {
            ac.camera = .sharing;
            core.webcam_capture.send.store(true, .unordered);
        } else {
            @panic("TODO");
        }
    }

    pub fn cameraShareEnd(ac: *ActiveCall, core: *Core) !void {
        assert(ac.camera != .off);
        core.webcam_capture.stopCapture(core);
        ac.camera = .off;

        const host = core.hosts.get(ac.host_id).?;
        try core.sendToHost(host, .{ .call_share_end = .{
            .kind = .camera,
        } });
    }

    pub fn shareSessionJoin(
        ac: *ActiveCall,
        core: *Core,
        id: proto.client.Id,
        kind: proto.media.StreamKind,
        format: proto.media.Format,
    ) !void {
        const streamer = ac.callers.getPtr(id).?;

        switch (kind) {
            else => unreachable,
            .screen => {
                assert(streamer.screen == null);
                streamer.screen = try .create(core, .screen, format);
            },
            .camera => {
                assert(streamer.camera == null);
                streamer.camera = try .create(core, .camera, format);
            },
        }

        const host = core.hosts.get(ac.host_id).?;
        try core.sendToHost(host, .{ .call_share_watch = .{
            .origin = now(core),
            .stream = .{ .client_id = id, .kind = kind },
            .action = .join,
        } });
    }

    pub fn shareSessionLeave(
        ac: *ActiveCall,
        core: *Core,
        caller: *Caller,
        id: proto.client.Id,
        kind: proto.media.StreamKind,
    ) !void {
        switch (kind) {
            else => unreachable,
            .screen => {
                caller.screen.?.destroy(core.gpa);
                caller.screen = null;
            },
            .camera => {
                caller.camera.?.destroy(core.gpa);
                caller.camera = null;
            },
        }
        const host = core.hosts.get(ac.host_id).?;
        try core.sendToHost(host, .{ .call_share_watch = .{
            .origin = now(core),
            .stream = .{ .client_id = id, .kind = kind },
            .action = .leave,
        } });
    }

    pub fn callersUpdate(
        ac: *ActiveCall,
        core: *Core,
        h: *Host,
        cu: proto.server.CallersUpdate,
    ) void {
        // We don't deinit CU because we transfer ownership of the only allocated field
        // defer cu.deinit();

        switch (cu.action) {
            .join => {
                // if we see ourselves join, we know we're in
                if (cu.id == h.client.id) {
                    ac.caller_id = cu.id;
                    _ = ac.status.updateCompare(core, @src(), .connecting, .connected);
                }

                const entry = ac.callers.getOrPut(core.gpa, cu.id) catch oom();
                assert(!entry.found_existing);
                entry.value_ptr.* = .{
                    .audio = Audio.Caller.create(core.gpa, core) catch oom(),
                };
            },
            .channel_move => unreachable, // TODO
            .share_begin => {},
            .share_watch_join => {},
            .share_watch_leave => {},
            .share_end => |kind| {
                log.debug("share end user: {f}", .{cu.id});
                if (ac.callers.getPtr(cu.id)) |caller| {
                    switch (kind) {
                        .screen => {
                            if (caller.screen) |s| {
                                s.destroy(core.gpa);
                                caller.screen = null;
                            }
                        },
                        .camera => {
                            if (caller.camera) |c| {
                                c.destroy(core.gpa);
                                caller.camera = null;
                            }
                        },
                    }
                }
            },
            .audio => {}, // TODO
            .leave => {
                if (ac.callers.fetchSwapRemove(cu.id)) |entry| {
                    entry.value.audio.detatchAndDestroy(&core.audio);
                    if (entry.value.screen) |vs| vs.destroy(core.gpa);
                    if (entry.value.camera) |vs| vs.destroy(core.gpa);
                }
            },
        }
    }

    pub fn disconnectAndDeinit(ac: *ActiveCall, core: *Core) void {
        const io = core.io;
        core.audio.callEnd();

        if (ac.screen != .off) core.screen_capture.stopCapture(core);
        if (ac.camera != .off) core.webcam_capture.stopCapture(core);

        log.debug("stopped capturing, cleaning up futures", .{});
        log.debug("push future done", .{});
        if (ac.manager_future) |*manager_future| manager_future.cancel(io);
        log.debug("manager future done", .{});
        for (ac.callers.values()) |caller| {
            caller.audio.destroy();
            if (caller.screen) |vs| vs.destroy(core.gpa);
            if (caller.camera) |vs| vs.destroy(core.gpa);
        }
        ac.callers.deinit(core.gpa);
    }
};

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

pub fn chatTypingNotify(core: *Core, h: *Host, c: *Channel) !void {
    // Throttle to 2 seconds
    const throttle = 2 * std.time.ns_per_s;
    const timestamp = core.now();
    if (timestamp -% h.client.last_sent_typing <= throttle) return;
    h.client.last_sent_typing = timestamp;

    switch (h.client.status) {
        .synced => {},
        else => return, // do nothing if we're not synced
    }

    try core.sendToHost(h, .{ .chat_typing_notify = .{
        .channel = c.id,
    } });
}

/// On error return, the message was not scheduled for sending and should be
/// left untouched in the UI text input element, letting the user know that
/// more resources must be freed in order to be able to complete the operation.
pub fn messageSend(core: *Core, h: *Host, c: *Channel, text: []const u8) !void {
    const gpa = core.gpa;
    const cms: proto.client.ChatMessageSend = .{
        .origin = core.now(),
        .channel = c.id,
        .text = text,
    };
    try core.sendToHost(h, .{ .chat_message_send = cms });
    try c.kind.chat.client.pending_messages.putNoClobber(gpa, cms.origin, cms);
}

pub fn channelCreate(core: *Core, cmd: *ui.ChannelCreate) !void {
    const gpa = core.gpa;
    try core.sendToHost(cmd.host, .{ .channel_create = .{
        .kind = .chat,
        .name = cmd.name,
        .origin = cmd.origin,
    } });
    try cmd.host.client.pending_requests.put(gpa, cmd.origin, @ptrCast(&cmd.status.impl.raw));
}

/// Returns a future representing the frist connection attempt.
pub fn hostJoin(
    core: *Core,
    identity: []const u8,
    username: []const u8,
    password: []const u8,
    fcs: *ui.FirstConnectionStatus,
) !Io.Future(error{Canceled}!void) {
    const io = core.io;
    if (core.hosts.identities.contains(identity)) return error.Duplicate;
    return io.concurrent(network.runHostManager, .{
        core,
        .{ .join = fcs },
        identity,
        username,
        password,
    });
}

pub fn callJoin(
    core: *Core,
    host_id: HostId,
    voice_id: proto.channel.Id,
) !Core.Audio.CapturePermission {
    // We ensure now that we can use the microphone but the actual audio
    // activation will happen once we receve MediaConnectionDetails from
    // the host.
    const permission = core.audio.ensureCapturePermission();
    if (permission != .granted) return permission;

    const host = core.hosts.get(host_id).?;

    log.debug("call join: '{}'", .{voice_id});

    if (core.active_call) |*ac| ac.disconnectAndDeinit(core);

    try core.sendToHost(host, .{ .call_join = .{
        .voice = voice_id,
        .origin = core.now(),
        .muted = core.audio.capture_mute_state == .muted,
        .deafened = core.audio.playback_mute_state == .muted,
    } });

    assert(core.active_call == null);
    core.active_call = .{
        .host_id = host_id,
        .voice_id = voice_id,
        .caller_id = null,
        .status = .{},
        .manager_future = null,
        .callers = .empty,
        .muted = .unmuted,
        .screen = .off,
        .camera = .off,
    };
    return .granted;
}

pub fn callSetMute(core: *Core, new_state: Audio.DeviceMuteState) Io.Cancelable!void {
    const ac = &(core.active_call orelse return);
    const transition = core.audio.setCaptureMute(new_state) catch {
        log.debug("unable to toggle capture mute state", .{});
        return;
    };
    ac.muted = new_state;
    if (transition) {
        const host = core.hosts.get(ac.host_id).?;
        try core.sendToHost(host, .{ .call_update = .{
            .muted = new_state == .muted,
            .deafened = false,
        } });
        core.refresh(core, @src(), 0);
    }
}

pub fn callLeave(core: *Core) !void {
    const ac = &(core.active_call orelse return);
    const host_id = ac.host_id;
    ac.disconnectAndDeinit(core);
    core.active_call = null;

    const host = core.hosts.get(host_id).?;
    try core.sendToHost(host, .call_leave);
}

pub fn now(core: *Core) u64 {
    const io = core.io;
    const n = Io.Clock.awake.now(io);
    return @intCast(core.start_time.durationTo(n).toNanoseconds());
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
    host.client.status.synced.tcp.queue.putOne(core.io, slice) catch |err| switch (err) {
        error.Closed => unreachable, // we never close this queue
        else => |e| return e,
    };
}

fn oom() noreturn {
    @panic("oom");
}

test {
    _ = awebo;
    _ = Audio;
}

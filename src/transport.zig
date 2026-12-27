//! TCP listener, connection workers, buffer pool and file transfers.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const Xdr = @import("xdr.zig");
const Rpc = @import("rpc.zig");
const Nfs4 = @import("nfs/protocol.zig");
const log = @import("log.zig").log;

/// Answer one RPC record into `w`: the reply header, then the procedure's result.
pub fn answer(server: *Nfs4.Server, record: []u8, w: *Xdr.Writer, conn: *Connection) !?Nfs4.Trailer {
    const call = Rpc.parseCall(record) catch |err| switch (err) {
        error.RpcVersion => {
            const xid = std.mem.readInt(u32, record[0..4], .big);
            log("call {x}: RPC version is not 2 -> denied", .{xid});
            try Rpc.denied(w, xid, .rpc_mismatch);
            return null;
        },
        else => return err,
    };

    if (call.prog != Nfs4.program) {
        log("call {x}: program {d} -> prog_unavail", .{ call.xid, call.prog });
        try Rpc.accepted(w, call.xid, .prog_unavail);
    } else if (call.vers != Nfs4.version) {
        log("call {x}: NFS version {d} -> prog_mismatch, we speak 4", .{ call.xid, call.vers });
        try Rpc.accepted(w, call.xid, .prog_mismatch);
        try w.word(Nfs4.version);
        try w.word(Nfs4.version);
    } else switch (@as(Nfs4.Proc, @fromBackingInt(@intCast(call.proc)))) {
        .null => {
            log("NULL", .{});
            try Rpc.accepted(w, call.xid, .success);
        },
        .compound => {
            try Rpc.accepted(w, call.xid, .success);
            const before = w.pos;
            return server.compound(call, w, conn) catch |err| switch (err) {
                error.Truncated, error.BadLength => {
                    log("  arguments did not decode ({t}) -> garbage_args", .{err});
                    w.pos = before - 4;
                    try w.word(@backingInt(Rpc.AcceptStat.garbage_args));
                    return null;
                },
                else => return err,
            };
        },
        _ => {
            log("call {x}: procedure {d} -> proc_unavail", .{ call.xid, call.proc });
            try Rpc.accepted(w, call.xid, .proc_unavail);
        },
    }
    return null;
}

/// The stack of each Io thread, the workers that answer compounds
/// included. The server's tables (1024 opens, 64 client records of
/// about 260 KB each: a session's 64 reply slots) are walked through
/// pointers; a copy of one by value does not fit here in a Debug build.
pub const worker_stack = 1 << 20;

/// Request-and-reply buffers shared by every connection, `count` in all. A
/// worker holds one while a request that outgrows the connection's own
/// buffer arrives, while it is answered, and while a long reply leaves (Part
/// 4, exercise 4). No client gets them all: a connection leaves two, and the
/// connections of one address together leave one, so that a client that
/// stalls holds up neither its own other connections nor anyone else's.
pub const Pool = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    slots: []Slot,
    waiting: std.DoublyLinkedList = .{},

    const Slot = struct { buf: []u8, holder: ?*const Connection = null };
    const Waiter = struct { conn: *const Connection, buf: []u8 = undefined, ready: Io.Event = .unset, node: std.DoublyLinkedList.Node = .{} };

    /// The buffers for BUFFERS 0: every worker of one connection can have
    /// one, and the two it has to leave are still there.
    pub fn default(workers: u32) u32 {
        return workers +| 2;
    }

    pub fn init(server: *const Nfs4.Server, count: u32) !*Pool {
        const each = server.limits.max_request + server.limits.max_response;
        const p = try std.heap.page_allocator.create(Pool);
        const slab = try std.heap.page_allocator.alloc(u8, count * each);
        p.* = .{ .io = server.io, .slots = try std.heap.page_allocator.alloc(Slot, count) };
        for (p.slots, 0..) |*slot, i| slot.* = .{ .buf = slab[i * each ..][0..each] };
        return p;
    }

    /// A buffer for this connection, waiting in turn for one it may have.
    pub fn take(p: *Pool, conn: *const Connection) []u8 {
        p.mutex.lockUncancelable(p.io);
        if (p.grant(conn)) |buf| {
            p.mutex.unlock(p.io);
            return buf;
        }
        var me: Waiter = .{ .conn = conn };
        p.waiting.append(&me.node);
        p.mutex.unlock(p.io);
        me.ready.waitUncancelable(p.io);
        return me.buf;
    }

    /// Give a buffer back, to the first in the queue that may have it.
    pub fn give(p: *Pool, buf: []u8) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        for (p.slots) |*slot| {
            if (slot.buf.ptr == buf.ptr) slot.holder = null;
        }
        var next = p.waiting.first;
        while (next) |node| {
            next = node.next;
            const w: *Waiter = @fieldParentPtr("node", node);
            w.buf = p.grant(w.conn) orelse continue;
            p.waiting.remove(node);
            w.ready.set(p.io);
        }
    }

    fn grant(p: *Pool, conn: *const Connection) ?[]u8 {
        var free: ?*Slot = null;
        var own: usize = 0;
        var address: usize = 0;
        for (p.slots) |*slot| {
            const holder = slot.holder orelse {
                free = slot;
                continue;
            };
            own += @intFromBool(holder == conn);
            address += @intFromBool(holder == conn or sameHost(holder.peer, conn.peer));
        }
        const slot = free orelse return null;
        if (own >= @max(1, p.slots.len -| 2) or address >= @max(1, p.slots.len -| 1)) return null;
        slot.holder = conn;
        return slot.buf;
    }

    fn sameHost(a: ?Io.net.IpAddress, b: ?Io.net.IpAddress) bool {
        const x = a orelse return false;
        const y = b orelse return false;
        return x == .ip4 and y == .ip4 and std.mem.eql(u8, &x.ip4.bytes, &y.ip4.bytes);
    }
};

/// Seconds without a byte moved before a connection that holds a shared
/// buffer is closed; two or three times that when the calls that wait sent
/// something first, since the socket times calls and not bytes. It outlasts the pauses TCP makes on a poor Wi-Fi link
/// (its sixth retry in a row comes after 6 to 13 s); the client connects
/// again and repeats what was not answered.
const patience = 10;

/// The connection's two directions, as std's Stream.Reader and Writer but with
/// SO_RCVTIMEO and SO_SNDTIMEO set, whose EAGAIN std takes for a bug.
pub const Reader = struct {
    interface: Io.Reader,
    fd: std.posix.fd_t,
    /// A shared buffer is waiting for the bytes.
    holding: bool = false,

    fn init(fd: std.posix.fd_t, buffer: []u8) Reader {
        return .{ .fd = fd, .interface = .{ .vtable = &.{ .stream = stream, .readVec = readVec }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(in: *Io.Reader, out: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        var data: [1][]u8 = .{limit.slice(try out.writableSliceGreedy(1))};
        const n = try readVec(in, &data);
        out.advance(n);
        return n;
    }

    fn readVec(in: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *Reader = @alignCast(@fieldParentPtr("interface", in));
        var iov: [4]std.posix.iovec = undefined;
        const count, const size = try in.writableVectorPosix(&iov, data);
        while (true) {
            const rc = std.posix.system.readv(r.fd, &iov, @intCast(count));
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    if (n == 0) return error.EndOfStream;
                    if (n <= size) return n;
                    in.end += n - size;
                    return size;
                },
                .INTR => {},
                .AGAIN => {
                    if (r.holding) {
                        log("no byte of a request came for {d} s -> closing the connection", .{patience});
                        return error.ReadFailed;
                    }
                    // Idle: sleep until there is something, not until the next timeout.
                    var fds = [1]std.posix.pollfd{.{ .fd = r.fd, .events = std.posix.POLL.IN, .revents = 0 }};
                    _ = std.posix.poll(&fds, -1) catch return error.ReadFailed;
                },
                else => |e| {
                    log("receive: {t}", .{e});
                    return error.ReadFailed;
                },
            }
        }
    }
};

pub const Writer = struct {
    interface: Io.Writer,
    fd: std.posix.fd_t,
    /// Pending callbacks and workers holding a shared reply buffer.
    holding: std.atomic.Value(u32) = .init(0),

    fn init(fd: std.posix.fd_t, buffer: []u8) Writer {
        return .{ .fd = fd, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(out: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const w: *Writer = @alignCast(@fieldParentPtr("interface", out));
        var iov: [4]std.posix.iovec_const = undefined;
        iov[0] = .{ .base = out.buffer.ptr, .len = out.end };
        var n: usize = 1;
        for (data, 1..) |bytes, i| {
            if (n == iov.len or (i == data.len and splat == 0)) break;
            iov[n] = .{ .base = bytes.ptr, .len = bytes.len };
            n += 1;
        }
        const msg: std.posix.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = @intCast(n), .control = null, .controllen = 0, .flags = 0 };
        while (true) {
            const rc = std.posix.system.sendmsg(w.fd, &msg, std.posix.MSG.NOSIGNAL);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return out.consume(@intCast(rc)),
                .INTR => {},
                .AGAIN => w.stalled() catch return error.WriteFailed,
                else => |e| {
                    log("send: {t}", .{e});
                    return error.WriteFailed;
                },
            }
        }
    }

    /// Nothing left for `patience`. A client may take its time over a reply
    /// that only its own workers wait for, but not over a shared buffer or callback.
    fn stalled(w: *Writer) error{Stalled}!void {
        if (w.holding.load(.monotonic) == 0) return;
        log("no byte of a reply left for {d} s -> closing the connection", .{patience});
        return error.Stalled;
    }
};

/// One TCP connection: a reader and a writer, each behind a mutex, and the
/// workers that take turns reading the next record and answer it in buffers
/// of their own.
pub const Connection = struct {
    io: Io,
    server: *Nfs4.Server,
    pool: *Pool,
    stream: Io.net.Stream,
    peer: ?Io.net.IpAddress = null,
    reader: Reader,
    writer: Writer,
    read_mutex: Io.Mutex = .init,
    write_mutex: Io.Mutex = .init,
    /// Set when a callback waits to be written, or the connection is closing (delegations.sendCalls).
    calls: Io.Event = .unset,
    closing: std.atomic.Value(bool) = .init(false),
    read_buf: [4096]u8 = undefined,
    write_buf: [4096]u8 = undefined,

    pub fn worker(c: *Connection, id: u32) void {
        @import("log.zig").worker_id = id;
        var short: [4096]u8 = undefined;
        while (true) {
            c.read_mutex.lockUncancelable(c.io);
            // Only the worker holding read_mutex waits for the pool, and
            // the holders of buffers never wait for it.
            c.awaitRecord() catch |err| {
                c.read_mutex.unlock(c.io);
                return c.fail(err);
            };
            const buf = c.pool.take(c);
            var held = true;
            defer if (held) c.pool.give(buf);
            const in_buf = buf[0..c.server.limits.max_request];
            const out_buf = buf[c.server.limits.max_request..];
            c.reader.holding = true;
            const got = Rpc.readRecord(&c.reader.interface, in_buf);
            c.reader.holding = false;
            c.read_mutex.unlock(c.io);
            const record = got catch |err| return c.fail(err);
            if (record.len >= 8 and std.mem.readInt(u32, record[4..8], .big) == @backingInt(Rpc.MsgType.reply)) {
                c.server.callbackReply(c, record);
                continue;
            }
            var w: Xdr.Writer = .{ .buf = out_buf };
            const trailer = answer(c.server, record, &w, c) catch |err| return c.fail(err);
            defer if (trailer) |t| t.file.close(c.io);
            var body = w.written();
            // A short reply, which is all of a bulk READ but the file's own
            // bytes, leaves from here, so that a client slow to take it keeps
            // no shared buffer from the others.
            if (body.len <= short.len and has_sendfile) {
                @memcpy(short[0..body.len], body);
                body = short[0..body.len];
                c.pool.give(buf);
                held = false;
            }
            if (held) _ = c.writer.holding.fetchAdd(1, .monotonic);
            defer if (held) {
                _ = c.writer.holding.fetchSub(1, .monotonic);
            };
            c.write_mutex.lockUncancelable(c.io);
            defer c.write_mutex.unlock(c.io);
            c.send(body, if (held) w.room() else &.{}, trailer) catch |err| return c.fail(err);
        }
    }

    /// Wait for the next record in the connection's own buffer, with no
    /// shared one held: for all of a short record, for the start of a long
    /// one. An idle client, or one that stops in the middle of a small
    /// request, then holds nothing another connection could need.
    fn awaitRecord(c: *Connection) !void {
        const in = &c.reader.interface;
        const mark = std.mem.readInt(u32, (try in.peek(4))[0..4], .big);
        const whole: usize = 4 + @as(usize, mark & 0x7fff_ffff);
        const last = mark & 0x8000_0000 != 0;
        _ = try in.peek(if (last and whole <= in.buffer.len) whole else @min(whole, 5));
    }

    /// Count a callback before acquiring the mutex so a stalled short
    /// reply ahead of it is subject to the same deadline.
    pub fn sendCallback(c: *Connection, record: []const u8) !void {
        _ = c.writer.holding.fetchAdd(1, .monotonic);
        defer _ = c.writer.holding.fetchSub(1, .monotonic);
        c.write_mutex.lockUncancelable(c.io);
        defer c.write_mutex.unlock(c.io);
        try Rpc.writeRecord(&c.writer.interface, record);
    }

    /// One reply: the record mark counts the body and the trailer, the body
    /// goes out from the buffer, and the file's bytes go out behind it, by
    /// sendfile on Linux and Darwin and through `room` everywhere else. A file that
    /// shrank since READ measured it cannot give the record the bytes the
    /// reply promised: the record is abandoned and the connection closed, and
    /// the client's retry measures the file again.
    pub fn send(c: *Connection, body: []const u8, room: []u8, trailer: ?Nfs4.Trailer) !void {
        const out = &c.writer.interface;
        const t = trailer orelse return Rpc.writeRecord(out, body);
        const pad = (4 - t.count % 4) % 4;
        var mark: [4]u8 = undefined;
        std.mem.writeInt(u32, &mark, 0x8000_0000 | @as(u32, @intCast(body.len + t.count + pad)), .big);
        const sent = if (builtin.os.tag == .linux) blk: {
            try out.writeAll(&mark);
            try out.writeAll(body);
            try out.flush();
            break :blk try c.sendfile(t);
        } else if (builtin.os.tag.isDarwin()) blk: {
            try out.flush();
            break :blk try c.sendfileDarwin(&mark, body, t);
        } else blk: {
            try out.writeAll(&mark);
            try out.writeAll(body);
            try out.flush();
            break :blk try c.copy(t, room);
        };
        if (sent < t.count) {
            log("  the file gave {d} of the {d} bytes READ promised at offset {d} -> closing the connection", .{ sent, t.count, t.offset });
            // The reply was never delivered whole and was not cached, so the same
            // sequence id arriving again is a new request, not a replay: READ runs again.
            if (t.slot) |slot| c.server.forgetSlot(t.session, slot);
            return error.FileShrank;
        }
        try out.splatByteAll(0, pad);
        try out.flush();
    }

    /// sendfile(2): the kernel moves the file's pages to the socket itself.
    /// On 32-bit ARM the syscall is sendfile64, which std picks for us.
    /// READ gives a trailer only for bytes the file has, so its offset fits off_t.
    pub fn sendfile(c: *Connection, t: Nfs4.Trailer) !usize {
        var offset: std.os.linux.off_t = @intCast(t.offset);
        var sent: usize = 0;
        while (sent < t.count) {
            const rc = std.os.linux.sendfile(c.stream.socket.handle, t.file.handle, &offset, t.count - sent);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => {
                    try c.writer.stalled();
                    continue;
                },
                else => |e| {
                    log("sendfile: {t}", .{e});
                    return error.SendfileFailed;
                },
            }
            if (rc == 0) break;
            sent += rc;
        }
        return sent;
    }

    /// Darwin's sendfile(2): the record mark and the body are the call's
    /// header vector, so a READ is one system call (Part 5, exercise 1). `len`
    /// goes in as the bytes of file wanted and comes back as the bytes sent
    /// *including* the header, so the header's share is taken off first. A
    /// blocking socket sends everything unless a signal or SO_SNDTIMEO ends the
    /// call, and `len` still says how far it got. Returns the file bytes sent.
    pub fn sendfileDarwin(c: *Connection, mark: []const u8, body: []const u8, t: Nfs4.Trailer) !usize {
        const hdr_len = mark.len + body.len;
        var hdr_done: usize = 0;
        var sent: usize = 0;
        while (hdr_done < hdr_len or sent < t.count) {
            var iov: [2]std.c.iovec_const = undefined;
            var n: c_int = 0;
            if (hdr_done < mark.len) {
                iov[0] = .{ .base = mark.ptr + hdr_done, .len = mark.len - hdr_done };
                n = 1;
            }
            const body_done = hdr_done -| mark.len;
            if (body_done < body.len) {
                iov[@intCast(n)] = .{ .base = body.ptr + body_done, .len = body.len - body_done };
                n += 1;
            }
            var hdtr: std.c.sf_hdtr = .{ .headers = &iov, .hdr_cnt = n, .trailers = null, .trl_cnt = 0 };
            var len: std.c.off_t = @intCast(t.count - sent);
            const rc = std.c.sendfile(t.file.handle, c.stream.socket.handle, @intCast(t.offset + sent), &len, if (n > 0) &hdtr else null, 0);
            if (rc != 0) switch (std.posix.errno(rc)) {
                .INTR => {},
                .AGAIN => if (len == 0) try c.writer.stalled(),
                else => |e| {
                    log("sendfile: {t}", .{e});
                    return error.SendfileFailed;
                },
            };
            var got: usize = @intCast(len);
            const h = @min(got, hdr_len - hdr_done);
            hdr_done += h;
            got -= h;
            sent += got;
            // The file ended early only if a call that had nothing left of the
            // header to send moved no file bytes. A call that finishes a large
            // header (a megabyte of READ results ahead of a trailer) may stop
            // right there and send the file on the next one.
            if (rc == 0 and got == 0 and h == 0) break;
        }
        return sent;
    }

    /// Part 4's path, one `room`-sized piece at a time.
    pub fn copy(c: *Connection, t: Nfs4.Trailer, room: []u8) !usize {
        var sent: usize = 0;
        while (sent < t.count) {
            const n = try t.file.readPositionalAll(c.io, room[0..@min(room.len, t.count - sent)], t.offset + sent);
            if (n == 0) break;
            try c.writer.interface.writeAll(room[0..n]);
            sent += n;
        }
        return sent;
    }

    /// End the connection for every worker: shutting the socket down makes
    /// the one that is reading see the end of the stream.
    pub fn fail(c: *Connection, err: anyerror) void {
        if (err != error.EndOfStream) log("connection error: {t}", .{err});
        c.stream.shutdown(c.io, .both) catch {};
        c.closing.store(true, .release);
        c.calls.set(c.io);
    }
};

const has_sendfile = builtin.os.tag == .linux or builtin.os.tag.isDarwin();

/// The options of every accepted socket.
fn tune(fd: std.posix.fd_t) void {
    const posix = std.posix;
    const set = struct {
        fn set(s: posix.fd_t, level: i32, name: u32, value: anytype) void {
            _ = posix.system.setsockopt(s, level, name, std.mem.asBytes(&value), @sizeOf(@TypeOf(value)));
        }
    }.set;
    // Without this, a reply whose data goes out in a second write behind its
    // header waits for the client's acknowledgement of the first, which Linux
    // delays by up to 40 ms; nfsd's svc_tcp_init sets it on every socket.
    set(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, @as(c_int, 1));
    // A client that vanished without a word gives its connection back after 5
    // minutes of silence and 4 probes, 7 minutes in all.
    set(fd, posix.SOL.SOCKET, posix.SO.KEEPALIVE, @as(c_int, 1));
    set(fd, posix.IPPROTO.TCP, if (builtin.os.tag == .linux) posix.TCP.KEEPIDLE else posix.TCP.KEEPALIVE, @as(c_int, 300));
    set(fd, posix.IPPROTO.TCP, posix.TCP.KEEPINTVL, @as(c_int, 30));
    set(fd, posix.IPPROTO.TCP, posix.TCP.KEEPCNT, @as(c_int, 4));
    // struct timeval as the kernel of each target takes it: two longs.
    set(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, [2]c_long{ patience, 0 });
    set(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, [2]c_long{ patience, 0 });
}

pub fn connection(io: Io, server: *Nfs4.Server, pool: *Pool, stream: Io.net.Stream, workers: u32) void {
    var c: Connection = .{ .io = io, .server = server, .pool = pool, .stream = stream, .peer = stream.socket.address, .reader = undefined, .writer = undefined };
    c.reader = .init(stream.socket.handle, &c.read_buf);
    c.writer = .init(stream.socket.handle, &c.write_buf);
    tune(stream.socket.handle);
    var group: Io.Group = .init;
    var id: u32 = 1;
    while (id <= workers) : (id += 1) {
        group.concurrent(io, Connection.worker, .{ &c, id }) catch |err| {
            log("worker {d} not started: {t}", .{ id, err });
            break;
        };
    }
    // this thread has nothing else to do while they run
    if (Nfs4.delegations and id > 1) server.sendCalls(&c);
    group.await(io) catch {};
    server.hold();
    server.forget(&c);
    server.release();
    stream.close(io);
    log("connection closed", .{});
}

/// The next connection. What passes is waited out: descriptors or memory
/// that ran out come back when a client leaves, and those already connected
/// are served meanwhile. The log says so every 10 s at most. One caller only.
pub fn accept(io: Io, listener: *Io.net.Server) !Io.net.Stream {
    const said = struct {
        var at: ?Io.Timestamp = null;
    };
    while (true) return listener.accept(io) catch |err| {
        switch (err) {
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources, error.ConnectionAborted, error.ProtocolFailure, error.NetworkDown => {},
            else => return err,
        }
        const now: Io.Timestamp = .now(io, .awake);
        if (said.at == null or said.at.?.durationTo(now).nanoseconds >= 10 * std.time.ns_per_s) {
            log("accept: {t}; trying again", .{err});
            said.at = now;
        }
        // These concern one connection, and the next can be there already.
        if (err != error.ConnectionAborted and err != error.ProtocolFailure) io.sleep(.fromMilliseconds(100), .awake) catch {};
        continue;
    };
}

/// Part 1's listener, with SO_REUSEADDR and without SO_REUSEPORT. Zig's
/// `reuse_address` sets both. REUSEADDR alone lets a restarted barge bind the
/// port while the connections the old one had are in TIME_WAIT; a second barge
/// on a port one is listening on still gets AddressInUse.
pub fn listen(addr: Io.net.IpAddress) !Io.net.Server {
    const posix = std.posix;
    const cloexec = if (builtin.os.tag == .linux) posix.SOCK.CLOEXEC else 0;
    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM | cloexec, posix.IPPROTO.TCP);
    if (posix.errno(rc) != .SUCCESS) return posix.unexpectedErrno(posix.errno(rc));
    const fd: posix.fd_t = @intCast(rc);
    errdefer _ = posix.system.close(fd);
    const one: c_int = 1;
    if (posix.errno(posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int))) != .SUCCESS)
        return error.OptionUnsupported;
    var sa: posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, addr.getPort()), .addr = 0 }; // 0.0.0.0
    switch (posix.errno(posix.system.bind(fd, @ptrCast(&sa), @sizeOf(posix.sockaddr.in)))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => |err| return posix.unexpectedErrno(err),
    }
    switch (posix.errno(posix.system.listen(fd, Io.net.default_kernel_backlog))) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }
    return .{ .socket = .{ .handle = fd, .address = addr }, .options = {} };
}

test "a connection leaves two shared buffers and an address one, and a buffer goes to the first that may have it" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var bufs: [5][1]u8 = undefined;
    var slots: [5]Pool.Slot = undefined;
    for (&slots, &bufs) |*slot, *buf| slot.* = .{ .buf = buf };
    var pool: Pool = .{ .io = io, .slots = &slots };
    var conns: [4]Connection = undefined;
    for (&conns, [_]u8{ 1, 1, 2, 3 }) |*c, host| c.peer = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, host }, .port = 0 } };
    const a, const same, const other, const third = .{ &conns[0], &conns[1], &conns[2], &conns[3] };
    const first = pool.grant(a).?;
    for (0..2) |_| try std.testing.expect(pool.grant(a) != null);
    try std.testing.expectEqual(null, pool.grant(a));
    try std.testing.expect(pool.grant(same) != null);
    try std.testing.expectEqual(null, pool.grant(same));
    const last = pool.grant(other).?;
    try std.testing.expectEqual(null, pool.grant(third));

    var waiters: [3]Pool.Waiter = .{ .{ .conn = same }, .{ .conn = third }, .{ .conn = a } };
    for (&waiters) |*w| pool.waiting.append(&w.node);
    pool.give(last); // the first address has its four: past it, to the third
    try std.testing.expect(!waiters[0].ready.isSet() and waiters[1].ready.isSet() and !waiters[2].ready.isSet());
    try std.testing.expectEqual(last.ptr, waiters[1].buf.ptr);
    pool.give(first);
    try std.testing.expect(waiters[0].ready.isSet() and !waiters[2].ready.isSet());

    pool.slots = slots[0..1]; // with BUFFERS 1 there is nothing to leave
    slots[0].holder = null;
    try std.testing.expect(pool.grant(a) != null);
}

test "a callback without a pool buffer times out on a stalled socket" {
    const Socket = struct {
        fn timeout(out: *Io.Writer, _: []const []const u8, _: usize) Io.Writer.Error!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", out));
            w.stalled() catch return error.WriteFailed;
            unreachable; // a callback must never retry indefinitely
        }
    };
    var c: Connection = .{ .io = std.testing.io, .server = undefined, .pool = undefined, .stream = undefined, .reader = undefined, .writer = undefined };
    c.writer = .init(-1, &c.write_buf);
    c.writer.interface.vtable = &.{ .drain = Socket.timeout };
    try c.writer.stalled();
    try std.testing.expectError(error.WriteFailed, c.sendCallback("recall"));
    try c.writer.stalled();
}

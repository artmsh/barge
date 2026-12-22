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

/// Request-and-reply buffers shared by every connection: one queue of free
/// buffers, `count` in all. A worker takes one for the length of a request
/// (Part 4, exercise 4).
pub const Pool = struct {
    queue: Io.Queue([]u8),
    slots: [][]u8,
    slab: []u8,

    pub fn init(server: *const Nfs4.Server, count: u32) !*Pool {
        // 16 spare bytes: the result that replaces an operation whose reply did not fit (nfsd's COMPOUND_ERR_SLACK_SPACE)
        const each = server.limits.max_request + server.limits.max_response + 16;
        const p = try std.heap.page_allocator.create(Pool);
        p.slab = try std.heap.page_allocator.alloc(u8, count * each);
        p.slots = try std.heap.page_allocator.alloc([]u8, count);
        p.queue = .init(p.slots);
        for (0..count) |i| p.queue.putOneUncancelable(server.io, p.slab[i * each ..][0..each]) catch unreachable;
        return p;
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
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    read_mutex: Io.Mutex = .init,
    write_mutex: Io.Mutex = .init,
    /// Set when a callback waits to be written, or the connection is closing (delegations.sendCalls).
    calls: Io.Event = .unset,
    closing: std.atomic.Value(bool) = .init(false),
    read_buf: [4096]u8 = undefined,
    write_buf: [4096]u8 = undefined,

    pub fn worker(c: *Connection, id: u32) void {
        @import("log.zig").worker_id = id;
        while (true) {
            c.read_mutex.lockUncancelable(c.io);
            // Wait for the next record's first byte holding no buffer: an
            // idle worker must not sit on one while another connection
            // starves. Only the worker holding read_mutex waits for the
            // pool, and the holders of buffers never wait for it.
            _ = c.reader.interface.peekByte() catch |err| {
                c.read_mutex.unlock(c.io);
                return c.fail(err);
            };
            const buf = c.pool.queue.getOneUncancelable(c.io) catch {
                c.read_mutex.unlock(c.io);
                return;
            };
            defer c.pool.queue.putOneUncancelable(c.io, buf) catch {};
            const in_buf = buf[0..c.server.limits.max_request];
            const out_buf = buf[c.server.limits.max_request..];
            const record = Rpc.readRecord(&c.reader.interface, in_buf) catch |err| {
                c.read_mutex.unlock(c.io);
                return c.fail(err);
            };
            c.read_mutex.unlock(c.io);
            if (record.len >= 8 and std.mem.readInt(u32, record[4..8], .big) == @backingInt(Rpc.MsgType.reply)) {
                c.server.callbackReply(c, record);
                continue;
            }
            var w: Xdr.Writer = .{ .buf = out_buf };
            const trailer = answer(c.server, record, &w, c) catch |err| return c.fail(err);
            defer if (trailer) |t| t.file.close(c.io);
            c.write_mutex.lockUncancelable(c.io);
            defer c.write_mutex.unlock(c.io);
            c.send(w.written(), w.room(), trailer) catch |err| return c.fail(err);
        }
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
    pub fn sendfile(c: *Connection, t: Nfs4.Trailer) !usize {
        var offset: std.os.linux.off_t = @intCast(t.offset);
        var sent: usize = 0;
        while (sent < t.count) {
            const rc = std.os.linux.sendfile(c.stream.socket.handle, t.file.handle, &offset, t.count - sent);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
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
    /// blocking socket sends everything unless a signal interrupts it, in
    /// which case `len` still says how far it got. Returns the file bytes sent.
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
                .INTR, .AGAIN => {},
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

pub fn connection(io: Io, server: *Nfs4.Server, pool: *Pool, stream: Io.net.Stream, workers: u32) void {
    var c: Connection = .{ .io = io, .server = server, .pool = pool, .stream = stream, .peer = stream.socket.address, .reader = undefined, .writer = undefined };
    c.reader = stream.reader(io, &c.read_buf);
    c.writer = stream.writer(io, &c.write_buf);
    // Without this, a reply whose data goes out in a second write behind its
    // header waits for the client's acknowledgement of the first, which Linux
    // delays by up to 40 ms; nfsd's svc_tcp_init sets it on every socket.
    const one: c_int = 1;
    _ = std.posix.system.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one), @sizeOf(c_int));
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

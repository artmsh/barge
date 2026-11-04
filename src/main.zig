const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

// ---------------------------------------------------------------- XDR

const Xdr = struct {
    const Error = error{ Truncated, NoSpace, BadLength };

    const Reader = struct {
        buf: []const u8,
        pos: usize = 0,

        fn remaining(r: *const Reader) usize {
            return r.buf.len - r.pos;
        }

        fn fixed(r: *Reader, n: usize) Error![]const u8 {
            if (r.remaining() < n) return error.Truncated;
            const out = r.buf[r.pos .. r.pos + n];
            r.pos += n;
            return out;
        }

        fn word(r: *Reader) Error!u32 {
            return std.mem.readInt(u32, (try r.fixed(4))[0..4], .big);
        }

        fn hyper(r: *Reader) Error!u64 {
            return std.mem.readInt(u64, (try r.fixed(8))[0..8], .big);
        }

        fn boolean(r: *Reader) Error!bool {
            return (try r.word()) != 0;
        }

        /// Variable-length opaque: a length word, the bytes, then zero
        /// padding up to the next multiple of four.
        fn bytes(r: *Reader) Error![]const u8 {
            const len = try r.word();
            const out = try r.fixed(len);
            _ = try r.fixed(padding(len));
            return out;
        }
    };

    const Writer = struct {
        buf: []u8,
        pos: usize = 0,

        fn written(w: *const Writer) []u8 {
            return w.buf[0..w.pos];
        }

        fn fixed(w: *Writer, data: []const u8) Error!void {
            if (w.buf.len - w.pos < data.len) return error.NoSpace;
            @memcpy(w.buf[w.pos .. w.pos + data.len], data);
            w.pos += data.len;
        }

        fn word(w: *Writer, v: u32) Error!void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .big);
            try w.fixed(&b);
        }

        fn hyper(w: *Writer, v: u64) Error!void {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, v, .big);
            try w.fixed(&b);
        }

        fn bytes(w: *Writer, data: []const u8) Error!void {
            try w.word(@intCast(data.len));
            try w.fixed(data);
            const zeros = [4]u8{ 0, 0, 0, 0 };
            try w.fixed(zeros[0..padding(data.len)]);
        }

        /// The unwritten remainder of the buffer, for data that is read
        /// straight into the reply instead of through a copy.
        fn room(w: *Writer) []u8 {
            return w.buf[w.pos..];
        }

        /// Commit `n` bytes placed in `room` as the body of an opaque, padded.
        fn advance(w: *Writer, n: usize) Error!void {
            w.pos += n;
            const zeros = [4]u8{ 0, 0, 0, 0 };
            try w.fixed(zeros[0..padding(n)]);
        }

        /// Reserve a word now, fill it in later.
        fn hole(w: *Writer) Error!usize {
            const at = w.pos;
            try w.word(0);
            return at;
        }

        fn patch(w: *Writer, at: usize, v: u32) void {
            std.mem.writeInt(u32, w.buf[at..][0..4], v, .big);
        }
    };

    fn padding(len: usize) usize {
        return (4 - (len % 4)) % 4;
    }
};

// ---------------------------------------------------------------- ONC RPC

const Rpc = struct {
    const version = 2;

    const MsgType = enum(u32) { call = 0, reply = 1 };
    const ReplyStat = enum(u32) { accepted = 0, denied = 1 };
    const AcceptStat = enum(u32) { success = 0, prog_unavail = 1, prog_mismatch = 2, proc_unavail = 3, garbage_args = 4, system_err = 5 };
    const RejectStat = enum(u32) { rpc_mismatch = 0, auth_error = 1 };
    const AuthFlavor = enum(u32) { none = 0, sys = 1, _ };

    const Cred = struct {
        flavor: AuthFlavor,
        uid: u32 = 0,
        gid: u32 = 0,
        gids: u32 = 0,
        machine: []const u8 = "",
    };

    const Call = struct {
        xid: u32,
        prog: u32,
        vers: u32,
        proc: u32,
        cred: Cred,
        /// Everything after the verifier: the procedure's own arguments.
        args: []const u8,
    };

    const Error = error{ RpcVersion, BadCall, RecordTooBig, EndOfStream } || Xdr.Error || Io.Reader.Error;

    /// One RPC message is one record; a record is one or more fragments,
    /// each a four-byte mark (last-fragment bit, 31-bit length) then data.
    fn readRecord(in: *Io.Reader, buf: []u8) Error![]u8 {
        var total: usize = 0;
        while (true) {
            const mark = in.takeInt(u32, .big) catch |err| switch (err) {
                error.EndOfStream => return if (total == 0) error.EndOfStream else error.Truncated,
                else => |e| return e,
            };
            const len: usize = mark & 0x7fff_ffff;
            if (total + len > buf.len) return error.RecordTooBig;
            try in.readSliceAll(buf[total .. total + len]);
            total += len;
            if (mark & 0x8000_0000 != 0) return buf[0..total];
        }
    }

    fn writeRecord(out: *Io.Writer, body: []const u8) !void {
        var mark: [4]u8 = undefined;
        std.mem.writeInt(u32, &mark, 0x8000_0000 | @as(u32, @intCast(body.len)), .big);
        try out.writeAll(&mark);
        try out.writeAll(body);
        try out.flush();
    }

    fn parseCall(record: []const u8) Error!Call {
        var r: Xdr.Reader = .{ .buf = record };
        const xid = try r.word();
        if (try r.word() != @backingInt(MsgType.call)) return error.BadCall;
        if (try r.word() != version) return error.RpcVersion;
        const prog = try r.word();
        const vers = try r.word();
        const proc = try r.word();
        const cred = try parseCred(&r);
        _ = try r.word(); // verifier flavor
        _ = try r.bytes(); // verifier body
        return .{ .xid = xid, .prog = prog, .vers = vers, .proc = proc, .cred = cred, .args = record[r.pos..] };
    }

    fn parseCred(r: *Xdr.Reader) Error!Cred {
        const flavor: AuthFlavor = @fromBackingInt(@intCast(try r.word()));
        const body = try r.bytes();
        if (flavor != .sys) return .{ .flavor = flavor };
        var c: Xdr.Reader = .{ .buf = body };
        _ = try c.word(); // stamp
        const machine = try c.bytes();
        const uid = try c.word();
        const gid = try c.word();
        const gids = try c.word();
        return .{ .flavor = flavor, .uid = uid, .gid = gid, .gids = gids, .machine = machine };
    }

    /// REPLY, MSG_ACCEPTED, a null verifier, then the accept status.
    fn accepted(w: *Xdr.Writer, xid: u32, stat: AcceptStat) Xdr.Error!void {
        try w.word(xid);
        try w.word(@backingInt(MsgType.reply));
        try w.word(@backingInt(ReplyStat.accepted));
        try w.word(@backingInt(AuthFlavor.none));
        try w.word(0);
        try w.word(@backingInt(stat));
    }

    fn denied(w: *Xdr.Writer, xid: u32, stat: RejectStat) Xdr.Error!void {
        try w.word(xid);
        try w.word(@backingInt(MsgType.reply));
        try w.word(@backingInt(ReplyStat.denied));
        try w.word(@backingInt(stat));
        if (stat == .rpc_mismatch) {
            try w.word(version);
            try w.word(version);
        }
    }
};

// ---------------------------------------------------------------- NFSv4.1

const Nfs4 = struct {
    const program = 100003;
    const version = 4;
    const minor = 1;

    const Proc = enum(u32) { null = 0, compound = 1, _ };

    const Op = enum(u32) {
        access = 3,
        close = 4,
        commit = 5,
        create = 6,
        delegpurge = 7,
        delegreturn = 8,
        getattr = 9,
        getfh = 10,
        link = 11,
        lock = 12,
        lockt = 13,
        locku = 14,
        lookup = 15,
        lookupp = 16,
        nverify = 17,
        open = 18,
        openattr = 19,
        open_confirm = 20,
        open_downgrade = 21,
        putfh = 22,
        putpubfh = 23,
        putrootfh = 24,
        read = 25,
        readdir = 26,
        readlink = 27,
        remove = 28,
        rename = 29,
        renew = 30,
        restorefh = 31,
        savefh = 32,
        secinfo = 33,
        setattr = 34,
        setclientid = 35,
        setclientid_confirm = 36,
        verify = 37,
        write = 38,
        release_lockowner = 39,
        backchannel_ctl = 40,
        bind_conn_to_session = 41,
        exchange_id = 42,
        create_session = 43,
        destroy_session = 44,
        free_stateid = 45,
        get_dir_delegation = 46,
        getdeviceinfo = 47,
        getdevicelist = 48,
        layoutcommit = 49,
        layoutget = 50,
        layoutreturn = 51,
        secinfo_no_name = 52,
        sequence = 53,
        set_ssv = 54,
        test_stateid = 55,
        want_delegation = 56,
        destroy_clientid = 57,
        reclaim_complete = 58,
        illegal = 10044,
        _,
    };

    const Status = enum(u32) {
        ok = 0,
        noent = 2,
        access = 13,
        notdir = 20,
        isdir = 21,
        inval = 22,
        rofs = 30,
        nametoolong = 63,
        stale = 70,
        badhandle = 10001,
        bad_cookie = 10003,
        notsupp = 10004,
        toosmall = 10005,
        serverfault = 10006,
        delay = 10008,
        resource = 10018,
        nofilehandle = 10020,
        minor_vers_mismatch = 10021,
        stale_clientid = 10022,
        stale_stateid = 10023,
        bad_stateid = 10025,
        not_same = 10027,
        symlink = 10029,
        restorefh = 10030,
        badxdr = 10036,
        op_illegal = 10044,
        badsession = 10052,
        badslot = 10053,
        seq_misordered = 10063,
        sequence_pos = 10064,
        rep_too_big_to_cache = 10067,
        retry_uncached_rep = 10068,
        too_many_ops = 10070,
        op_not_in_session = 10071,
        seq_false_retry = 10076,
        clientid_busy = 10074,
        wrong_type = 10083,
    };

    const exchgid_flag_use_non_pnfs: u32 = 0x0001_0000;
    const create_session_flag_conn_back_chan: u32 = 0x0000_0002;
    /// The most a reply the client asks to have cached may be; ca_maxresponsesize_cached is granted no higher.
    const reply_cache_bytes = 4096;

    const ChannelAttrs = struct {
        headerpadsize: u32,
        maxrequestsize: u32,
        maxresponsesize: u32,
        maxresponsesize_cached: u32,
        maxoperations: u32,
        maxrequests: u32,
        rdma_ird: ?u32,

        fn read(r: *Xdr.Reader) !ChannelAttrs {
            var a: ChannelAttrs = undefined;
            a.headerpadsize = try r.word();
            a.maxrequestsize = try r.word();
            a.maxresponsesize = try r.word();
            a.maxresponsesize_cached = try r.word();
            a.maxoperations = try r.word();
            a.maxrequests = try r.word();
            const n = try r.word();
            if (n > 1) return error.BadLength;
            a.rdma_ird = if (n == 1) try r.word() else null;
            return a;
        }

        fn write(a: ChannelAttrs, w: *Xdr.Writer) !void {
            try w.word(a.headerpadsize);
            try w.word(a.maxrequestsize);
            try w.word(a.maxresponsesize);
            try w.word(a.maxresponsesize_cached);
            try w.word(a.maxoperations);
            try w.word(a.maxrequests);
            if (a.rdma_ird) |ird| {
                try w.word(1);
                try w.word(ird);
            } else try w.word(0);
        }
    };

    /// What this server will grant on a fore channel, whatever is asked.
    /// The data of a READ that the connection sends after the reply, straight
    /// from the file to the socket, instead of through the reply buffer.
    const Trailer = struct {
        file: Io.File,
        offset: u64,
        count: u32,
        /// The slot the READ ran on, so a reply that cannot be finished can be taken back.
        slot: ?u32 = null,
        session: [16]u8 = undefined,
    };

    const Limits = struct {
        max_request: u32 = (1 << 20) + 4096,
        max_response: u32 = (1 << 20) + 4096,
        max_cached: u32 = reply_cache_bytes,
        max_ops: u32 = 32,
        slots: u32 = 64,
    };

    const Server = struct {
        limits: Limits = .{},
        boot: u64,
        io: Io,
        export_dir: Export,
        next_clientid: u64 = 1,
        clients: [max_clients]?Client = @splat(null),
        opens: [max_opens]?Open = @splat(null),
        next_gen: u32 = 1,
        mutex: Io.Mutex = .init,

        /// One client the server knows: the owner it named in EXCHANGE_ID,
        /// the client id it was given, the sequence number its next
        /// CREATE_SESSION must carry, and its session, if it has made one.
        const Client = struct {
            verifier: [8]u8,
            owner: [max_owner]u8,
            owner_len: u8,
            clientid: u64,
            create_seq: u32,
            session: ?Session = null,

            fn ownedBy(c: *const Client, owner: []const u8) bool {
                return std.mem.eql(u8, c.owner[0..c.owner_len], owner);
            }
        };
        const max_clients = 8;
        const max_owner = 128;

        /// One session: its id, what CREATE_SESSION granted it, the flags and
        /// back channel it answered with, kept for a retry, and its slots.
        const Session = struct {
            id: [16]u8,
            granted: ChannelAttrs,
            csr_flags: u32,
            back_attrs: ChannelAttrs,
            slots: [max_slots]Slot = @splat(.{}),
        };

        /// One slot of the session's reply cache: the last sequence id seen on
        /// it, whether that request is still running, and its reply. The reply
        /// may be the cache size plus the 8-byte result of the operation that
        /// did not fit (§2.10.6.4).
        const Slot = struct {
            seq: u32 = 0,
            /// Hash of the arguments of the request that owns `seq`: a retry
            /// must match it (§2.10.6.1.3.1).
            hash: u64 = 0,
            state: enum { idle, busy, done } = .idle,
            len: u32 = 0,
            reply: [reply_cache_bytes + 8]u8 = undefined,
        };
        const max_slots = 64;

        /// One OPEN the server has granted and not yet seen CLOSEd.
        /// `seqid` counts the OPENs of this (owner, file) pair that share the slot (§8.2.2).
        const Open = struct {
            fh: Export.Fh,
            gen: u32,
            access: u32,
            /// Opened by the first OPEN, shared by repeats, reused by READ, closed by CLOSE.
            file: Io.File,
            seqid: u32 = 1,
            clientid: u64 = 0,
            owner_len: u8 = 0,
            owner: [max_owner]u8 = undefined,
            /// false when the owner string was too long to keep: such an open is never merged.
            keyed: bool = false,
            /// READs using `file` right now, outside the lock. CLOSE does not
            /// close `file` under them: it marks the open closed, and the last
            /// reader out closes the file and frees the slot.
            readers: u32 = 0,
            closed: bool = false,

            fn sameOwner(o: *const Open, clientid: u64, owner: []const u8) bool {
                return o.keyed and o.clientid == clientid and std.mem.eql(u8, o.owner[0..o.owner_len], owner);
            }
        };
        const max_opens = 64;

        /// What a compound carries from its SEQUENCE to its end: the slot it
        /// runs on, whether the client asked for the whole reply to be kept,
        /// and where in the reply the SEQUENCE result ends.
        const Sequenced = struct {
            body_at: usize,
            count_at: usize,
            sessionid: [16]u8 = undefined,
            slot: ?u32 = null,
            cachethis: bool = false,
            replayed: bool = false,
            seq_end: usize = 0,
            second_op: ?Op = null,
            last_op: bool = false,
            trailer: ?Trailer = null,
        };

        fn compound(s: *Server, call: Rpc.Call, w: *Xdr.Writer) !?Trailer {
            var r: Xdr.Reader = .{ .buf = call.args };
            const tag = try r.bytes();
            const minorversion = try r.word();
            const nops = try r.word();
            log("COMPOUND \"{s}\" minor {d}, {d} op{s}", .{ tag, minorversion, nops, if (nops == 1) "" else "s" });

            const status_at = try w.hole();
            try w.bytes(tag);
            const count_at = try w.hole();

            if (minorversion != minor) {
                w.patch(status_at, @backingInt(Status.minor_vers_mismatch));
                return null;
            }

            var seq: Sequenced = .{ .body_at = status_at, .count_at = count_at };
            var done: u32 = 0;
            var status: Status = .ok;
            var current: ?Export.Fh = null;
            var saved: ?Export.Fh = null;
            while (done < nops and status == .ok) : (done += 1) {
                const op: Op = @fromBackingInt(@intCast(try r.word()));
                if (done == 0 and !startsCompound(op)) {
                    try w.word(@backingInt(op));
                    status = .op_not_in_session;
                    try w.word(@backingInt(status));
                    log("  {t} first, without a SEQUENCE -> {t}", .{ op, status });
                    done += 1;
                    break;
                }
                if (done == 1) seq.second_op = op;
                const op_at = w.pos;
                seq.last_op = done + 1 == nops;
                status = if (op == .sequence) try s.sequenceOp(&r, w, &seq, done, nops) else try s.operation(op, &r, w, &current, &saved, &seq);
                if (seq.replayed) return null;
                if (seq.cachethis and w.pos - seq.body_at > reply_cache_bytes) {
                    // §2.10.6.4: a reply the client asked to have cached has to fit the cache.
                    w.pos = op_at;
                    status = try result(w, op, .rep_too_big_to_cache);
                    log("  {t} reply would not fit the {d}-byte cache -> {t}", .{ op, reply_cache_bytes, status });
                }
            }
            w.patch(status_at, @backingInt(status));
            w.patch(count_at, done);
            if (seq.slot) |slot| try s.remember(seq.sessionid, slot, &seq, w.written()[seq.body_at..]);
            return seq.trailer;
        }

        fn startsCompound(op: Op) bool {
            return switch (op) {
                .sequence, .exchange_id, .create_session, .destroy_session, .destroy_clientid, .bind_conn_to_session => true,
                else => false,
            };
        }

        /// Every result starts with the opcode and the status; a successful
        /// result continues with its body. Each handler writes all three.
        /// The operations that change the client, session or open state run
        /// one at a time; the rest only read the export, and run together.
        fn changesState(op: Op) bool {
            return switch (op) {
                .exchange_id, .create_session, .destroy_session, .destroy_clientid, .open, .close => true,
                else => false,
            };
        }

        fn operation(s: *Server, op: Op, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, saved: *?Export.Fh, seq: *Sequenced) !Status {
            const guarded = changesState(op);
            if (guarded) s.hold();
            defer if (guarded) s.release();
            switch (op) {
                .exchange_id => return s.exchangeId(r, w),
                .create_session => return s.createSession(r, w),
                .putrootfh => {
                    current.* = Export.Fh.root;
                    log("  PUTROOTFH", .{});
                    return result(w, op, .ok);
                },
                .putfh => {
                    const raw = try r.bytes();
                    const fh = s.export_dir.resolve(s.io, raw) catch |err| {
                        log("  PUTFH {d} bytes -> {t}", .{ raw.len, err });
                        return result(w, op, if (err == error.Stale) .stale else .badhandle);
                    };
                    log("  PUTFH \"{s}\"", .{fh.path()});
                    current.* = fh;
                    return result(w, op, .ok);
                },
                .getfh => {
                    const fh = current.* orelse return result(w, op, .nofilehandle);
                    const h = s.export_dir.handle(fh) catch |err| {
                        log("  GETFH \"{s}\" -> {t}", .{ fh.path(), err });
                        return result(w, op, if (err == error.NameTooLong) .nametoolong else .stale);
                    };
                    _ = try result(w, op, .ok);
                    try w.bytes(h.bytes());
                    return .ok;
                },
                .lookup => {
                    const name = try r.bytes();
                    const dir = current.* orelse return result(w, op, .nofilehandle);
                    if (name.len == 0) return result(w, op, .inval);
                    const child = dir.child(name) catch |err| {
                        const st: Status = switch (err) {
                            error.NameTooLong => .nametoolong,
                            error.BadName => .noent,
                        };
                        log("  LOOKUP \"{s}\" -> {t}", .{ name, st });
                        return result(w, op, st);
                    };
                    // §18.13.3: the current filehandle must be a directory. Without
                    // this check "/link/x" is resolved by fstatat, which follows
                    // "link" as an intermediate component, out of the export.
                    const dst = s.export_dir.stat(s.io, dir) catch return result(w, op, .noent);
                    if (dst.kind != .directory) {
                        const bad: Status = if (dst.kind == .symlink) .symlink else .notdir;
                        log("  LOOKUP \"{s}\" in \"{s}\" -> {t}", .{ name, dir.path(), bad });
                        return result(w, op, bad);
                    }
                    _ = s.export_dir.stat(s.io, child) catch |err| {
                        log("  LOOKUP \"{s}\" -> {t}", .{ name, err });
                        return result(w, op, .noent);
                    };
                    // GETFH or the filehandle attribute comes next, so a path
                    // that no handle can hold is refused here, not there.
                    _ = s.export_dir.handle(child) catch |err| {
                        log("  LOOKUP \"{s}\" handle -> {t}", .{ name, err });
                        return result(w, op, if (err == error.NameTooLong) .nametoolong else .noent);
                    };
                    log("  LOOKUP \"{s}\" -> \"{s}\"", .{ name, child.path() });
                    current.* = child;
                    return result(w, op, .ok);
                },
                .lookupp => {
                    const fh = current.* orelse return result(w, op, .nofilehandle);
                    const parent = fh.parent() orelse {
                        log("  LOOKUPP at the root -> noent", .{});
                        return result(w, op, .noent);
                    };
                    log("  LOOKUPP -> \"{s}\"", .{parent.path()});
                    current.* = parent;
                    return result(w, op, .ok);
                },
                .savefh => {
                    const fh = current.* orelse return result(w, op, .nofilehandle);
                    saved.* = fh;
                    log("  SAVEFH \"{s}\"", .{fh.path()});
                    return result(w, op, .ok);
                },
                .restorefh => {
                    const fh = saved.* orelse return result(w, op, .restorefh);
                    current.* = fh;
                    log("  RESTOREFH \"{s}\"", .{fh.path()});
                    return result(w, op, .ok);
                },
                .open => return s.open(r, w, current),
                .close => return s.close(r, w, current.*),
                .read => return s.read(r, w, current.*, seq),
                .readlink => {
                    const fh = current.* orelse return result(w, op, .nofilehandle);
                    const st = s.export_dir.stat(s.io, fh) catch return result(w, op, .noent);
                    switch (st.kind) {
                        .symlink => {},
                        .directory => return result(w, op, .isdir),
                        else => return result(w, op, .wrong_type),
                    }
                    var buf: [Export.link_max]u8 = undefined;
                    const target = s.export_dir.readlink(fh, &buf) catch |err| {
                        log("  READLINK \"{s}\" -> {t}", .{ fh.path(), err });
                        return result(w, op, switch (err) {
                            error.NameTooLong => .nametoolong,
                            error.NoEnt => .noent,
                            error.Access => .access,
                            error.Inval => .wrong_type, // replaced between the stat and now
                            error.Io => .serverfault,
                        });
                    };
                    // The text is the client's to interpret (§18.24.4). The server
                    // never follows it, so a target that leaves the export costs
                    // nothing here; it is logged because it is worth seeing.
                    log("  READLINK \"{s}\" -> \"{s}\"{s}", .{
                        fh.path(), target, if (Export.escapes(fh.depth() - 1, target)) " (leaves the export)" else "",
                    });
                    _ = try result(w, op, .ok);
                    try w.bytes(target);
                    return .ok;
                },
                .getattr => return s.getattr(r, w, current.*),
                .access => return s.accessOp(r, w, current.*),
                .readdir => return s.readdir(r, w, current.*),
                .secinfo_no_name => {
                    const style = try r.word();
                    if (current.* == null) return result(w, op, .nofilehandle);
                    log("  SECINFO_NO_NAME style {d} -> AUTH_SYS only", .{style});
                    _ = try result(w, op, .ok);
                    try w.word(1); // one flavor follows
                    try w.word(@backingInt(Rpc.AuthFlavor.sys));
                    current.* = null; // consumed on success, per the spec
                    return .ok;
                },
                .reclaim_complete => {
                    const one_fs = try r.boolean();
                    log("  RECLAIM_COMPLETE one_fs={}", .{one_fs});
                    return result(w, op, .ok);
                },
                .destroy_session => {
                    const sid = try r.fixed(16);
                    for (&s.clients) |*entry| {
                        if (entry.*) |*c| if (c.session) |*session| if (std.mem.eql(u8, &session.id, sid)) {
                            log("  DESTROY_SESSION {x} of clientid {x}", .{ sid[0..4], c.clientid });
                            c.session = null;
                            return result(w, op, .ok);
                        };
                    }
                    log("  DESTROY_SESSION {x}, which no client has -> badsession", .{sid[0..4]});
                    return result(w, op, .badsession);
                },

                .destroy_clientid => {
                    const id = try r.hyper();
                    for (&s.clients) |*entry| {
                        if (entry.*) |*c| if (c.clientid == id) {
                            if (c.session != null) {
                                // §18.50.3: a client with a session is not done yet
                                log("  DESTROY_CLIENTID {x} with a session -> clientid_busy", .{id});
                                return result(w, op, .clientid_busy);
                            }
                            log("  DESTROY_CLIENTID {x}", .{id});
                            entry.* = null;
                            return result(w, op, .ok);
                        };
                    }
                    log("  DESTROY_CLIENTID {x}, unknown -> stale_clientid", .{id});
                    return result(w, op, .stale_clientid);
                },
                _ => {
                    log("  op {d} is not an NFSv4.1 operation -> op_illegal", .{@backingInt(op)});
                    return result(w, .illegal, .op_illegal);
                },
                else => {
                    log("  {t} -> notsupp, compound stops here", .{op});
                    return result(w, op, .notsupp);
                },
            }
        }

        fn result(w: *Xdr.Writer, op: Op, status: Status) !Status {
            try w.word(@backingInt(op));
            try w.word(@backingInt(status));
            return status;
        }

        /// The client that named this owner in EXCHANGE_ID, if any.
        fn findOwner(s: *Server, owner: []const u8) ?*Client {
            for (&s.clients) |*entry| {
                if (entry.*) |*c| if (c.ownedBy(owner)) return c;
            }
            return null;
        }

        fn findClient(s: *Server, clientid: u64) ?*Client {
            for (&s.clients) |*entry| {
                if (entry.*) |*c| if (c.clientid == clientid) return c;
            }
            return null;
        }

        /// The session with this id, whichever client owns it.
        fn findSession(s: *Server, sessionid: []const u8) ?*Session {
            for (&s.clients) |*entry| {
                if (entry.*) |*c| if (c.session) |*session| if (std.mem.eql(u8, &session.id, sessionid)) return session;
            }
            return null;
        }

        fn exchangeId(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer) !Status {
            const verifier = try r.fixed(8);
            const ownerid = try r.bytes();
            const flags = try r.word();
            const state_protect = try r.word();
            if (state_protect != 0) return error.StateProtectUnsupported;
            const n_impl = try r.word();
            if (n_impl > 1) return error.BadLength;
            var domain: []const u8 = "";
            var name: []const u8 = "";
            if (n_impl == 1) {
                domain = try r.bytes();
                name = try r.bytes();
                _ = try r.hyper(); // nii_date seconds
                _ = try r.word(); // nii_date nseconds
            }
            log("  EXCHANGE_ID verifier {x} owner {d} bytes flags 0x{x:0>8}", .{ verifier, ownerid.len, flags });
            log("    client says it is {s} \"{s}\"", .{ domain, std.mem.trimEnd(u8, name, "\x00") });

            if (ownerid.len > max_owner) return result(w, .exchange_id, .resource);
            const client: *Client = if (s.findOwner(ownerid)) |c| c else blk: {
                // §18.35.4 case 1, a new owner: a record and a client id for it
                const free = for (&s.clients) |*entry| {
                    if (entry.* == null) break entry;
                } else {
                    log("    all {d} client records in use -> resource", .{max_clients});
                    return result(w, .exchange_id, .resource);
                };
                free.* = .{ .verifier = @splat(0), .owner = undefined, .owner_len = @intCast(ownerid.len), .clientid = 0, .create_seq = 1 };
                const record = &free.*.?;
                @memcpy(record.owner[0..ownerid.len], ownerid);
                break :blk record;
            };
            if (std.mem.eql(u8, &client.verifier, verifier)) {
                // §18.35.4 case 2: the same client asking again gets the same answer
                log("    known owner, same verifier -> clientid {x} again", .{client.clientid});
            } else {
                // §18.35.4 case 5, or the new record above: a fresh client id, and whatever
                // session the owner had is gone with the instance that made it
                @memcpy(&client.verifier, verifier);
                client.clientid = (s.boot << 32) | s.next_clientid;
                s.next_clientid += 1;
                client.create_seq = 1;
                client.session = null;
                log("    client record {d}: clientid {x}", .{ (@intFromPtr(client) - @intFromPtr(&s.clients)) / @sizeOf(?Client), client.clientid });
            }
            const clientid = client.clientid;

            _ = try result(w, .exchange_id, .ok);
            try w.hyper(clientid);
            try w.word(client.create_seq); // eir_sequenceid: what the next CREATE_SESSION must carry
            try w.word(exchgid_flag_use_non_pnfs);
            try w.word(0); // SP4_NONE
            try w.hyper(0); // so_minor_id
            try w.bytes("barge");
            try w.bytes("barge");
            try w.word(1);
            try w.bytes("github.com");
            try w.bytes("barge 0.1");
            try w.hyper(0);
            try w.word(0);
            return .ok;
        }

        fn createSession(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer) !Status {
            const clientid = try r.hyper();
            const seq = try r.word();
            const flags = try r.word();
            const fore = try ChannelAttrs.read(r);
            const back = try ChannelAttrs.read(r);
            const cb_program = try r.word();
            const n_sec = try r.word();
            var i: u32 = 0;
            while (i < n_sec) : (i += 1) {
                const flavor: Rpc.AuthFlavor = @fromBackingInt(@intCast(try r.word()));
                switch (flavor) {
                    .none => {},
                    .sys => {
                        _ = try r.word();
                        const machine = try r.bytes();
                        const uid = try r.word();
                        const gid = try r.word();
                        const gids = try r.word();
                        var g: u32 = 0;
                        while (g < gids) : (g += 1) _ = try r.word();
                        log("    callback credentials: AUTH_SYS uid {d} gid {d} from \"{s}\"", .{ uid, gid, machine });
                    },
                    _ => return error.CallbackSecurityUnsupported,
                }
            }
            log("  CREATE_SESSION clientid {x} seq {d} flags 0x{x} cb_program 0x{x}", .{ clientid, seq, flags, cb_program });
            log("    asked:   request {d} response {d} cached {d} ops {d} slots {d}", .{ fore.maxrequestsize, fore.maxresponsesize, fore.maxresponsesize_cached, fore.maxoperations, fore.maxrequests });

            const client = s.findClient(clientid) orelse {
                log("    no client with that id -> stale_clientid", .{});
                return result(w, .create_session, .stale_clientid);
            };
            if (seq +% 1 == client.create_seq) {
                // §18.36.4: the previous CREATE_SESSION again; the session it made still stands
                if (client.session) |*session| {
                    log("    CREATE_SESSION seq {d} again -> session {x} again", .{ seq, session.id[0..4] });
                    _ = try result(w, .create_session, .ok);
                    try w.fixed(&session.id);
                    try w.word(seq);
                    try w.word(session.csr_flags);
                    try session.granted.write(w);
                    try session.back_attrs.write(w);
                    return .ok;
                }
            }
            if (seq != client.create_seq) {
                log("    CREATE_SESSION seq {d}, expected {d} -> seq_misordered", .{ seq, client.create_seq });
                return result(w, .create_session, .seq_misordered);
            }

            const granted: ChannelAttrs = .{
                .headerpadsize = 0,
                .maxrequestsize = @min(fore.maxrequestsize, s.limits.max_request),
                .maxresponsesize = @min(fore.maxresponsesize, s.limits.max_response),
                .maxresponsesize_cached = @min(fore.maxresponsesize_cached, s.limits.max_cached),
                .maxoperations = @min(fore.maxoperations, s.limits.max_ops),
                .maxrequests = @min(fore.maxrequests, s.limits.slots),
                .rdma_ird = null,
            };
            log("    granted: request {d} response {d} cached {d} ops {d} slots {d}", .{ granted.maxrequestsize, granted.maxresponsesize, granted.maxresponsesize_cached, granted.maxoperations, granted.maxrequests });

            var sessionid: [16]u8 = undefined;
            std.mem.writeInt(u64, sessionid[0..8], clientid, .big);
            std.mem.writeInt(u64, sessionid[8..16], seq, .big);
            client.session = .{ .id = sessionid, .granted = granted, .csr_flags = flags & ~create_session_flag_conn_back_chan & ~@as(u32, 1), .back_attrs = back };
            client.create_seq = seq + 1;

            _ = try result(w, .create_session, .ok);
            try w.fixed(&sessionid);
            try w.word(seq);
            try w.word(flags & ~create_session_flag_conn_back_chan & ~@as(u32, 1));
            try granted.write(w);
            try back.write(w);
            return .ok;
        }

        fn getattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
            const requested = try Attrs.readBitmap(r);
            const fh = current orelse return result(w, .getattr, .nofilehandle);
            const st = s.export_dir.stat(s.io, fh) catch |err| {
                log("  GETATTR \"{s}\" -> {t}", .{ fh.path(), err });
                return result(w, .getattr, .noent);
            };
            const fs = s.export_dir.statfs() catch |err| {
                log("  GETATTR \"{s}\" statfs -> {t}", .{ fh.path(), err });
                return result(w, .getattr, .serverfault);
            };
            const h: Export.Handle = if (requested.has(19)) s.export_dir.handle(fh) catch |err| {
                log("  GETATTR \"{s}\" handle -> {t}", .{ fh.path(), err });
                return result(w, .getattr, if (err == error.NameTooLong) .nametoolong else .noent);
            } else .{};
            _ = try result(w, .getattr, .ok);
            const written = try Attrs.write(w, requested, h.bytes(), st, fs, s.limits);
            log("  GETATTR \"{s}\": {d} of {d} requested attributes", .{ fh.path(), written, requested.count() });
            return .ok;
        }

        fn accessOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
            const asked = try r.word();
            const fh = current orelse return result(w, .access, .nofilehandle);
            const st = s.export_dir.stat(s.io, fh) catch return result(w, .access, .noent);
            // Read-only by construction: nothing past READ, LOOKUP and EXECUTE is
            // ever granted, and those follow the mode's r and x bits, any class.
            var rights: u32 = 0;
            if (st.mode & 0o444 != 0) rights |= Attrs.access_read;
            if (st.mode & 0o111 != 0) rights |= if (st.kind == .directory) Attrs.access_lookup else Attrs.access_execute;
            const granted = asked & rights;
            log("  ACCESS \"{s}\" asked 0x{x:0>2} -> 0x{x:0>2}", .{ fh.path(), asked, granted });
            _ = try result(w, .access, .ok);
            try w.word(asked & Attrs.access_all);
            try w.word(granted);
            return .ok;
        }

        fn readdir(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
            const cookie = try r.hyper();
            const cookieverf = try r.fixed(8);
            const dircount = try r.word();
            const maxcount = try r.word();
            const requested = try Attrs.readBitmap(r);
            const fh = current orelse return result(w, .readdir, .nofilehandle);
            if (cookie == 1 or cookie == 2) return result(w, .readdir, .bad_cookie);
            log("  READDIR \"{s}\" from cookie {d}, dircount {d} maxcount {d}", .{ fh.path(), cookie, dircount, maxcount });

            var dir = s.export_dir.open(s.io, fh) catch |err| {
                log("    -> {t}", .{err});
                return result(w, .readdir, if (err == error.NotDir) .notdir else .noent);
            };
            defer dir.close(s.io);

            // Cookies are positions, so they mean something only while the
            // directory has the mtime they were handed out under. RFC 8881
            // 18.23.3: cookieverf is zero on cookie 0, and on any other cookie
            // a verifier that is no longer valid gets NFS4ERR_NOT_SAME.
            const dst = s.export_dir.stat(s.io, fh) catch return result(w, .readdir, .noent);
            const verf = Export.verifier(dst);
            if (cookie != 0 and !std.mem.eql(u8, cookieverf, &verf)) {
                log("    cookieverf {x} is not {x}: the directory changed -> not_same", .{ cookieverf, verf });
                return result(w, .readdir, .not_same);
            }

            const fs = s.export_dir.statfs() catch |err| {
                log("  READDIR \"{s}\" statfs -> {t}", .{ fh.path(), err });
                return result(w, .readdir, .serverfault);
            };

            const start = w.pos;
            _ = try result(w, .readdir, .ok);
            try w.fixed(&verf);
            var it = dir.iterate();
            var position: u64 = 3; // 0 starts over; 1 and 2 are reserved by the spec
            var listed: u32 = 0;
            var eof = true;
            var child = fh; // each entry rewrites only what follows the directory's path
            while (try it.next(s.io)) |entry| : (position += 1) {
                if (position <= cookie) continue;
                const mark = w.pos;
                const failed: ?Status = entry: {
                    child.len = fh.len;
                    child.push(entry.name) catch |err| switch (err) {
                        error.NameTooLong => break :entry .nametoolong,
                        error.BadName => continue, // the iterator never returns one
                    };
                    // NoEnt and NotDir: the entry, or a directory on the way to
                    // it, is gone since the directory was read.
                    const st = s.export_dir.stat(s.io, child) catch |err| switch (err) {
                        error.NoEnt, error.NotDir => continue,
                        error.Access => break :entry .access,
                        else => break :entry .serverfault,
                    };
                    const h: Export.Handle = if (requested.has(19)) s.export_dir.handle(child) catch |err| switch (err) {
                        error.NoEnt, error.NotDir => continue,
                        error.NameTooLong => break :entry .nametoolong,
                        error.Access => break :entry .access,
                        else => break :entry .serverfault,
                    } else .{};
                    try w.word(1); // another entry follows
                    try w.hyper(position);
                    try w.bytes(entry.name);
                    _ = try Attrs.write(w, requested, h.bytes(), st, fs, s.limits);
                    break :entry null;
                };
                if (failed) |status| {
                    // RFC 8881 §18.23.3: an entry whose attributes cannot be had is
                    // listed with the error in rdattr_error, if the client asked
                    // for that attribute; if not, the whole READDIR fails. Leaving
                    // the entry out would tell the client that the name is not there.
                    if (!requested.has(11)) {
                        // With an error READDIR may return (§15.2), which
                        // NAMETOOLONG is not.
                        const whole: Status = if (status == .nametoolong) .serverfault else status;
                        log("    \"{s}\" -> {t}, READDIR fails with {t}", .{ entry.name, status, whole });
                        w.pos = start;
                        return result(w, .readdir, whole);
                    }
                    log("    \"{s}\" -> {t} in rdattr_error", .{ entry.name, status });
                    try w.word(1);
                    try w.hyper(position);
                    try w.bytes(entry.name);
                    try Attrs.writeError(w, status);
                }
                if (w.pos - start > maxcount) {
                    w.pos = mark;
                    eof = false;
                    if (listed == 0) {
                        w.pos = start;
                        return result(w, .readdir, .toosmall);
                    }
                    break;
                }
                listed += 1;
            }
            try w.word(0); // no more entries
            try w.word(@intFromBool(eof));
            log("    {d} entries, eof={}", .{ listed, eof });
            return .ok;
        }

        const Stateid = struct { seqid: u32, other: [12]u8 };

        fn readStateid(r: *Xdr.Reader) !Stateid {
            const seqid = try r.word();
            var sid: Stateid = .{ .seqid = seqid, .other = undefined };
            @memcpy(&sid.other, try r.fixed(12));
            return sid;
        }

        /// A stateid's "other" field is ours to define: the server's boot
        /// time, the slot in `opens`, and that slot's generation, so a
        /// stateid from a previous run or a closed open is recognised as such.
        fn writeStateid(s: *Server, w: *Xdr.Writer, slot: usize) !void {
            try w.word(s.opens[slot].?.seqid); // one at creation, +1 per repeated OPEN by the same owner
            try w.word(@truncate(s.boot));
            try w.word(@intCast(slot));
            try w.word(s.opens[slot].?.gen);
        }

        /// RFC 8881 §15.1.5.2: a stateid from before the last restart is
        /// NFS4ERR_STALE_STATEID, "the server has restarted"; one from this
        /// run that names nothing (closed, wrong file, bad slot) is BAD_STATEID.
        const StateidError = error{ Stale, Bad };

        fn lookupOpen(s: *Server, sid: Stateid, fh: Export.Fh) StateidError!usize {
            const boot = std.mem.readInt(u32, sid.other[0..4], .big);
            const slot = std.mem.readInt(u32, sid.other[4..8], .big);
            const gen = std.mem.readInt(u32, sid.other[8..12], .big);
            if (boot != @as(u32, @truncate(s.boot))) return error.Stale;
            if (slot >= max_opens) return error.Bad;
            const o = s.opens[slot] orelse return error.Bad;
            if (o.closed) return error.Bad;
            if (o.gen != gen or !std.mem.eql(u8, o.fh.path(), fh.path())) return error.Bad;
            return slot;
        }

        fn stateidStatus(err: StateidError) Status {
            return switch (err) {
                error.Stale => .stale_stateid,
                error.Bad => .bad_stateid,
            };
        }

        fn open(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh) !Status {
            _ = try r.word(); // seqid: "MAY have any value, and the server MUST ignore" it
            const share_access = try r.word();
            const share_deny = try r.word();
            const owner_clientid = try r.hyper();
            const owner = try r.bytes();
            const opentype = try r.word();
            const start = current.* orelse return result(w, .open, .nofilehandle);
            if (opentype != 0) { // OPEN4_CREATE
                log("  OPEN with create -> rofs", .{});
                return result(w, .open, .rofs);
            }
            const claim = try r.word();
            const fh: Export.Fh = switch (claim) {
                0 => blk: { // CLAIM_NULL: a name in the current directory
                    const name = try r.bytes();
                    if (name.len == 0) return result(w, .open, .inval);
                    break :blk start.child(name) catch |err|
                        return result(w, .open, if (err == error.NameTooLong) .nametoolong else .noent);
                },
                4 => start, // CLAIM_FH: the current filehandle is the file itself
                else => {
                    log("  OPEN claim {d} -> notsupp", .{claim});
                    return result(w, .open, .notsupp);
                },
            };
            if (share_access & 0x2 != 0) { // OPEN4_SHARE_ACCESS_WRITE
                log("  OPEN \"{s}\" for write -> rofs", .{fh.path()});
                return result(w, .open, .rofs);
            }
            const st = s.export_dir.stat(s.io, fh) catch return result(w, .open, .noent);
            _ = s.export_dir.handle(fh) catch |err|
                return result(w, .open, if (err == error.NameTooLong) .nametoolong else .noent);
            switch (st.kind) {
                .file => {},
                .directory => return result(w, .open, .isdir),
                .symlink => return result(w, .open, .symlink),
                .other => return result(w, .open, .wrong_type),
            }
            if (st.mode & 0o444 == 0) return result(w, .open, .access);
            const dir_st = s.export_dir.stat(s.io, fh.parent() orelse Export.Fh.root) catch return result(w, .open, .noent);
            // §8.2.2: the same open-owner opening the same file again is one set
            // of locks, so the same `other` comes back with `seqid` one higher.
            // The descriptor lives as long as the slot: OPEN pays the openat, every
            // READ on this stateid reuses it, CLOSE gives it back.
            const slot = s.findOpen(fh, owner_clientid, owner) orelse blk: {
                var file = s.export_dir.openFile(s.io, fh) catch |err| {
                    log("  OPEN \"{s}\" -> {t}", .{ fh.path(), err });
                    return result(w, .open, if (err == error.Access) .access else .noent);
                };
                break :blk s.allocOpen(fh, share_access, file, owner_clientid, owner) orelse {
                    file.close(s.io);
                    log("  OPEN \"{s}\": all {d} open slots in use -> resource", .{ fh.path(), max_opens });
                    return result(w, .open, .resource);
                };
            };
            const o = &s.opens[slot].?;
            o.access |= share_access & 0x3;
            log("  OPEN \"{s}\" claim {d} access 0x{x} deny {d} owner {x}/{d} bytes -> slot {d} seqid {d}", .{ fh.path(), claim, share_access, share_deny, owner_clientid, owner.len, slot, o.seqid });
            current.* = fh;
            _ = try result(w, .open, .ok);
            try s.writeStateid(w, slot);
            try w.word(1); // change_info4.atomic
            try w.hyper(dir_st.change()); // before
            try w.hyper(dir_st.change()); // after: a read-only directory did not change
            try w.word(0); // rflags
            try w.word(0); // attrset: an empty bitmap, nothing was created
            try w.word(0); // OPEN_DELEGATE_NONE
            return .ok;
        }

        /// The slot already held by this owner for this file, with its seqid bumped.
        fn findOpen(s: *Server, fh: Export.Fh, clientid: u64, owner: []const u8) ?usize {
            for (&s.opens, 0..) |*slot, i| {
                const o = &(slot.* orelse continue);
                if (o.closed) continue;
                if (!o.sameOwner(clientid, owner) or !std.mem.eql(u8, o.fh.path(), fh.path())) continue;
                o.seqid +%= 1;
                if (o.seqid == 0) o.seqid = 1; // §8.2.2: wraps past zero
                return i;
            }
            return null;
        }

        fn allocOpen(s: *Server, fh: Export.Fh, access: u32, file: Io.File, clientid: u64, owner: []const u8) ?usize {
            for (&s.opens, 0..) |*slot, i| {
                if (slot.* != null) continue;
                slot.* = .{ .fh = fh, .gen = s.next_gen, .access = access, .file = file, .clientid = clientid };
                if (owner.len <= max_owner) {
                    @memcpy(slot.*.?.owner[0..owner.len], owner);
                    slot.*.?.owner_len = @intCast(owner.len);
                    slot.*.?.keyed = true;
                }
                s.next_gen += 1;
                return i;
            }
            return null;
        }

        /// Close the open's file and free its slot. Called with the lock held,
        /// once the open is closed and no READ is using its file.
        fn freeOpen(s: *Server, slot: usize) void {
            s.opens[slot].?.file.close(s.io);
            s.opens[slot] = null;
        }

        /// A READ is done with the open's file: the last one out after a CLOSE frees it.
        fn releaseOpen(s: *Server, slot: usize) void {
            s.hold();
            defer s.release();
            const o = &s.opens[slot].?;
            o.readers -= 1;
            if (o.closed and o.readers == 0) s.freeOpen(slot);
        }

        fn close(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
            _ = try r.word(); // seqid, ignored like OPEN's
            const sid = try readStateid(r);
            const fh = current orelse return result(w, .close, .nofilehandle);
            const slot = s.lookupOpen(sid, fh) catch |err| {
                log("  CLOSE \"{s}\" with a stateid that is not ours -> {t}", .{ fh.path(), stateidStatus(err) });
                return result(w, .close, stateidStatus(err));
            };
            const o = &s.opens[slot].?;
            o.closed = true;
            log("  CLOSE \"{s}\" slot {d}{s}", .{ fh.path(), slot, if (o.readers > 0) " (file closed by the last READ still using it)" else "" });
            if (o.readers == 0) s.freeOpen(slot);
            _ = try result(w, .close, .ok);
            // §18.2.4: the returned stateid is deprecated, and the server SHOULD
            // hand back the invalid special stateid so any use of it fails.
            try w.word(0xffff_ffff);
            try w.fixed(&[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            return .ok;
        }

        /// A descriptor the trailer owns: a duplicate of the one the open holds,
        /// so the bytes are the open's file even if the name has been replaced.
        fn trailerFile(file: Io.File) !Io.File {
            if (builtin.os.tag == .linux) {
                const rc = std.os.linux.dup(file.handle);
                if (std.posix.errno(rc) != .SUCCESS) return error.DupFailed;
                return .{ .handle = @intCast(rc), .flags = file.flags };
            }
            const fd = std.c.dup(file.handle);
            if (fd < 0) return error.DupFailed;
            return .{ .handle = fd, .flags = file.flags };
        }

        fn read(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
            const sid = try readStateid(r);
            const offset = try r.hyper();
            const asked = try r.word();
            const fh = current orelse return result(w, .read, .nofilehandle);
            const anonymous = sid.seqid == 0 and std.mem.allEqual(u8, &sid.other, 0);
            const bypass = sid.seqid == 0xffff_ffff and std.mem.allEqual(u8, &sid.other, 0xff);
            const slot: ?usize = if (anonymous or bypass) null else blk: {
                s.hold();
                defer s.release();
                const i = s.lookupOpen(sid, fh) catch |err| {
                    log("  READ \"{s}\" with a stateid that is not ours -> {t}", .{ fh.path(), stateidStatus(err) });
                    return result(w, .read, stateidStatus(err));
                };
                // The pread below runs outside the lock: hold the file open
                // until it is done, whatever CLOSE does meanwhile.
                s.opens[i].?.readers += 1;
                break :blk i;
            };
            defer if (slot) |i| s.releaseOpen(i);
            const st = s.export_dir.stat(s.io, fh) catch return result(w, .read, .noent);
            switch (st.kind) {
                .file => {},
                .directory => return result(w, .read, .isdir),
                .symlink => return result(w, .read, .symlink),
                .other => return result(w, .read, .wrong_type),
            }
            const count: u32 = @min(asked, s.limits.max_response - 4096);
            // An open stateid carries its descriptor; the anonymous and bypass
            // stateids have none and open the file for this one READ.
            var one_shot: ?Io.File = null;
            defer if (one_shot) |f| f.close(s.io);
            const file = if (slot) |i| s.opens[i].?.file else blk: {
                one_shot = s.export_dir.openFile(s.io, fh) catch |err| {
                    log("  READ \"{s}\" -> {t}", .{ fh.path(), err });
                    return result(w, .read, if (err == error.Access) .access else .noent);
                };
                break :blk one_shot.?;
            };
            if (seq.last_op and !seq.cachethis) {
                // The reply ends with this operation and nobody will ask for it
                // again, so the bytes need not pass through the buffer at all.
                // The trailer owns its descriptor: the open slot's may be closed
                // by a CLOSE while the connection is still sending, and the
                // name may by then belong to another file.
                const have: u32 = @intCast(@min(count, st.size -| offset));
                const eof = offset + have >= st.size;
                const tfile = if (one_shot) |f| blk: {
                    one_shot = null;
                    break :blk f;
                } else trailerFile(file) catch |err| {
                    log("  READ \"{s}\" -> {t}", .{ fh.path(), err });
                    return result(w, .read, .serverfault);
                };
                _ = try result(w, .read, .ok);
                try w.word(@intFromBool(eof));
                try w.word(have);
                seq.trailer = .{ .file = tfile, .offset = offset, .count = have, .slot = seq.slot, .session = seq.sessionid };
                log("  READ \"{s}\" offset {d} count {d} -> {d} bytes from the file, eof={}", .{ fh.path(), offset, asked, have, eof });
                return .ok;
            }
            _ = try result(w, .read, .ok);
            const eof_at = try w.hole();
            const len_at = try w.hole();
            const room = w.room();
            if (room.len < count + 3) return error.NoSpace;
            const n = try file.readPositionalAll(s.io, room[0..count], offset);
            try w.advance(n);
            const eof = offset + n >= st.size;
            w.patch(eof_at, @intFromBool(eof));
            w.patch(len_at, @intCast(n));
            log("  READ \"{s}\" offset {d} count {d} -> {d} bytes, eof={}", .{ fh.path(), offset, asked, n, eof });
            return .ok;
        }

        /// RFC 8881 §18.36.3 (ca_maxoperations) and §15.1.3.11: more operations than
        /// the session's fore channel granted is NFS4ERR_TOO_MANY_OPS, returned
        /// as the SEQUENCE result (the session is only known here) with nothing run.
        fn sequenceOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, seq: *Sequenced, position: u32, nops: u32) !Status {
            const sessionid = try r.fixed(16);
            const sequenceid = try r.word();
            const slotid = try r.word();
            const highest = try r.word();
            const cachethis = try r.boolean();
            if (position != 0) {
                log("  SEQUENCE at position {d} -> sequence_pos", .{position});
                return result(w, .sequence, .sequence_pos);
            }
            s.hold();
            defer s.release();
            const session = s.findSession(sessionid) orelse {
                log("  SEQUENCE for session {x}, which no client has -> badsession", .{sessionid[0..4]});
                return result(w, .sequence, .badsession);
            };
            const granted = session.granted;
            if (slotid >= granted.maxrequests) {
                log("  SEQUENCE slot {d} of {d} granted -> badslot", .{ slotid, granted.maxrequests });
                return result(w, .sequence, .badslot);
            }
            const slot = &session.slots[slotid];
            if (nops > granted.maxoperations) {
                log("  SEQUENCE: {d} ops, session allows {d} -> too_many_ops", .{ nops, granted.maxoperations });
                return result(w, .sequence, .too_many_ops);
            }
            // The whole COMPOUND argument; hash, seq and state are read and written under the same lock.
            const hash = std.hash.Wyhash.hash(0, r.buf);
            if (slot.state != .idle and sequenceid == slot.seq and hash != slot.hash) {
                // §2.10.6.1.3.1: same slot, same sequence id, different request: not a retry.
                log("  SEQUENCE slot {d} seq {d} again with other arguments -> seq_false_retry", .{ slotid, sequenceid });
                return result(w, .sequence, .seq_false_retry);
            }
            if (slot.state == .busy) {
                // §2.10.6.2: the request on this slot is still running; the answer is "ask again"
                log("  SEQUENCE slot {d} seq {d} while seq {d} is still running -> delay", .{ slotid, sequenceid, slot.seq });
                return result(w, .sequence, .delay);
            }
            if (slot.state == .done and sequenceid == slot.seq) {
                log("  SEQUENCE slot {d} seq {d} again -> {d} cached bytes", .{ slotid, sequenceid, slot.len });
                w.pos = seq.body_at;
                try w.fixed(slot.reply[0..slot.len]);
                seq.replayed = true;
                return .ok;
            }
            if (sequenceid != slot.seq +% 1) {
                log("  SEQUENCE slot {d} seq {d} after seq {d} -> seq_misordered", .{ slotid, sequenceid, slot.seq });
                return result(w, .sequence, .seq_misordered);
            }
            slot.seq = sequenceid;
            slot.hash = hash;
            slot.state = .busy;
            slot.len = 0;
            @memcpy(&seq.sessionid, sessionid);
            seq.slot = slotid;
            seq.cachethis = cachethis;
            log("  SEQUENCE slot {d}/{d} seq {d} cachethis={}", .{ slotid, highest, sequenceid, cachethis });
            _ = try result(w, .sequence, .ok);
            try w.fixed(sessionid);
            try w.word(sequenceid);
            try w.word(slotid);
            try w.word(granted.maxrequests - 1);
            try w.word(granted.maxrequests - 1);
            try w.word(0); // sr_status_flags
            seq.seq_end = w.pos;
            return .ok;
        }

        /// The compound is done: keep its reply in the slot, whole if the
        /// client asked for that, otherwise as the SEQUENCE result followed by
        /// the second operation answering NFS4ERR_RETRY_UNCACHED_REP (§2.10.6.1.3).
        fn remember(s: *Server, sessionid: [16]u8, slotid: u32, seq: *const Sequenced, body: []const u8) !void {
            s.hold();
            defer s.release();
            // The session may have been destroyed while the compound ran; then there is nothing to keep it in.
            const session = s.findSession(&sessionid) orelse return;
            const slot = &session.slots[slotid];
            var cw: Xdr.Writer = .{ .buf = &slot.reply };
            if (seq.cachethis or seq.second_op == null) {
                try cw.fixed(body);
            } else {
                try cw.fixed(body[0 .. seq.seq_end - seq.body_at]);
                _ = try result(&cw, seq.second_op.?, .retry_uncached_rep);
                cw.patch(0, @backingInt(Status.retry_uncached_rep));
                cw.patch(seq.count_at - seq.body_at, 2);
            }
            slot.len = @intCast(cw.pos);
            slot.state = .done;
        }

        /// The reply on `slotid` was never delivered whole and was not cached
        /// (the READ ended the compound without cachethis), so the same sequence
        /// id arriving again is a new request, not a replay: READ runs again.
        fn unanswer(s: *Server, sessionid: [16]u8, slotid: u32) void {
            s.hold();
            defer s.release();
            const session = s.findSession(&sessionid) orelse return;
            session.slots[slotid].seq -%= 1;
        }

        fn hold(s: *Server) void {
            s.mutex.lockUncancelable(s.io);
        }

        fn release(s: *Server) void {
            s.mutex.unlock(s.io);
        }
    };
};

// ---------------------------------------------------------------- the daemon

/// Which worker a log line comes from: 0 is the thread that accepts
/// connections, 1 and up are the workers of a connection.
threadlocal var worker_id: u32 = 0;

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[{d}] " ++ fmt ++ "\n", .{worker_id} ++ args);
}

/// Answer one RPC record into `w`: the reply header, then the procedure's result.
fn answer(server: *Nfs4.Server, record: []u8, w: *Xdr.Writer) !?Nfs4.Trailer {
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
            return server.compound(call, w) catch |err| switch (err) {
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

/// Request-and-reply buffers shared by every connection: one queue of free
/// buffers, `count` in all. A worker takes one for the length of a request.
const Pool = struct {
    queue: Io.Queue([]u8),
    slots: [][]u8,
    slab: []u8,

    fn init(server: *const Nfs4.Server, count: u32) !*Pool {
        const each = server.limits.max_request + server.limits.max_response;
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
const Connection = struct {
    io: Io,
    server: *Nfs4.Server,
    pool: *Pool,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    read_mutex: Io.Mutex = .init,
    write_mutex: Io.Mutex = .init,
    read_buf: [4096]u8 = undefined,
    write_buf: [4096]u8 = undefined,

    fn worker(c: *Connection, id: u32) void {
        worker_id = id;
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
            var w: Xdr.Writer = .{ .buf = out_buf };
            const trailer = answer(c.server, record, &w) catch |err| return c.fail(err);
            defer if (trailer) |t| t.file.close(c.io);
            c.write_mutex.lockUncancelable(c.io);
            defer c.write_mutex.unlock(c.io);
            c.send(w.written(), w.room(), trailer) catch |err| return c.fail(err);
        }
    }

    /// One reply: the record mark counts the body and the trailer, the body
    /// goes out from the buffer, and the file's bytes go out behind it, by
    /// sendfile on Linux and Darwin and through `room` everywhere else. A file
    /// that shrank since READ measured it cannot finish the record it promised:
    /// the connection ends and the client sends the READ again.
    fn send(c: *Connection, body: []const u8, room: []u8, trailer: ?Nfs4.Trailer) !void {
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
            // The record mark promised t.count bytes and the file shrank under
            // sendfile. Zeros would be bytes the file never had, and §18.22.4 lets a
            // READ come back short, but this record cannot. End the connection with
            // the record unfinished and let the client send the READ again.
            log("  READ: the file gave {d} of the {d} bytes it promised at offset {d} -> closing the connection", .{ sent, t.count, t.offset });
            if (t.slot) |slot| c.server.unanswer(t.session, slot);
            return error.FileShrank;
        }
        try out.splatByteAll(0, pad);
        try out.flush();
    }

    /// sendfile(2): the kernel moves the file's pages to the socket itself.
    /// On 32-bit ARM the syscall is sendfile64, which std picks for us.
    fn sendfile(c: *Connection, t: Nfs4.Trailer) !usize {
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
    /// header vector, so a READ is one system call. `len` goes in as the
    /// bytes of file wanted and comes back as the bytes sent *including* the
    /// header, so the header's share is taken off first. A blocking socket
    /// sends everything unless a signal interrupts it, in which case `len`
    /// still says how far it got. Returns the file bytes sent.
    fn sendfileDarwin(c: *Connection, mark: []const u8, body: []const u8, t: Nfs4.Trailer) !usize {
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
            if (rc == 0 and got == 0 and hdr_done == hdr_len) break; // the file ended early
        }
        return sent;
    }

    /// Part 4's path, one `room`-sized piece at a time.
    fn copy(c: *Connection, t: Nfs4.Trailer, room: []u8) !usize {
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
    fn fail(c: *Connection, err: anyerror) void {
        if (err != error.EndOfStream) log("connection error: {t}", .{err});
        c.stream.shutdown(c.io, .both) catch {};
    }
};

fn connection(io: Io, server: *Nfs4.Server, pool: *Pool, stream: Io.net.Stream, workers: u32) void {
    var c: Connection = .{ .io = io, .server = server, .pool = pool, .stream = stream, .reader = undefined, .writer = undefined };
    c.reader = stream.reader(io, &c.read_buf);
    c.writer = stream.writer(io, &c.write_buf);
    var group: Io.Group = .init;
    var id: u32 = 1;
    while (id <= workers) : (id += 1) {
        group.concurrent(io, Connection.worker, .{ &c, id }) catch |err| {
            log("worker {d} not started: {t}", .{ id, err });
            break;
        };
    }
    group.await(io) catch {};
    stream.close(io);
    log("connection closed", .{});
}

const Export = struct {
    dir: Io.Dir,
    name: []const u8,

    /// The longest path barge serves, in bytes, counting the leading "/" of
    /// "/a/b". NFSv4.1 limits names (maxname) and handles (`handle_max`), not
    /// paths; Linux's own limit is 4096. 1024 bytes is 512 Cyrillic letters.
    const path_max = 1024;

    /// What a filehandle names: a path below the export, "/" for the root.
    /// Inside barge only the path exists. `handle` makes the bytes the client
    /// holds, and `resolve` turns them back into the path.
    const Fh = struct {
        buf: [path_max]u8 = undefined,
        len: u16 = 0,

        const root: Fh = blk: {
            var fh: Fh = .{ .len = 1 };
            fh.buf[0] = '/';
            break :blk fh;
        };

        /// "/" for the root, "/a/b" below it.
        fn path(fh: *const Fh) []const u8 {
            return fh.buf[0..fh.len];
        }

        /// The same path relative to the export directory.
        fn relative(fh: *const Fh) []const u8 {
            return if (fh.len == 1) "." else fh.buf[1..fh.len];
        }

        /// `raw` as a path in the form `path` returns, or null if it is not one.
        fn fromPath(raw: []const u8) ?Fh {
            if (raw.len == 0 or raw.len > path_max or raw[0] != '/') return null;
            if (raw.len > 1) {
                if (raw[raw.len - 1] == '/') return null;
                var it = std.mem.splitScalar(u8, raw[1..], '/');
                while (it.next()) |part| if (!validName(part)) return null;
            }
            var fh: Fh = .{ .len = @intCast(raw.len) };
            @memcpy(fh.buf[0..raw.len], raw);
            return fh;
        }

        fn child(dir: Fh, name: []const u8) error{ BadName, NameTooLong }!Fh {
            var fh = dir;
            try fh.push(name);
            return fh;
        }

        /// `name` added below the path, in place. READDIR uses this to reuse
        /// one Fh for every entry: an Fh is path_max bytes, and copying one
        /// per entry is measurable on the NAS's single core.
        fn push(fh: *Fh, name: []const u8) error{ BadName, NameTooLong }!void {
            if (!validName(name)) return error.BadName;
            const sep: usize = if (fh.len == 1) 0 else 1;
            if (fh.len + sep + name.len > path_max) return error.NameTooLong;
            if (sep == 1) fh.buf[fh.len] = '/';
            @memcpy(fh.buf[fh.len + sep ..][0..name.len], name);
            fh.len += @intCast(sep + name.len);
        }

        fn parent(fh: Fh) ?Fh {
            if (fh.len == 1) return null;
            const cut = std.mem.lastIndexOfScalar(u8, fh.path(), '/').?;
            var p = fh;
            p.len = @intCast(@max(cut, 1));
            return p;
        }

        /// Components below the export: 0 for the root, 2 for "/a/b".
        fn depth(fh: Fh) usize {
            return if (fh.len == 1) 0 else std.mem.count(u8, fh.path(), "/");
        }

        fn validName(name: []const u8) bool {
            if (name.len == 0) return false;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
            return std.mem.indexOfAny(u8, name, "/\x00") == null;
        }
    };

    /// NFS4_FHSIZE (RFC 8881 §3.1). The Mac's client takes a longer handle for
    /// a malformed reply, "RPC struct is bad", and loses all of the READDIR or
    /// LOOKUP reply that carried it, not just the one entry.
    const handle_max = 128;

    const Handle = struct {
        buf: [handle_max]u8 = undefined,
        len: u8 = 0,

        fn bytes(h: *const Handle) []const u8 {
            return h.buf[0..h.len];
        }
    };

    /// The filehandle for `fh`. Every handle barge hands out is made here, so
    /// LOOKUP, GETFH and READDIR's filehandle attribute agree byte for byte.
    /// A path that fits is its own handle, as it always was. A longer one is
    /// the longest leading part of the path that fits, a zero byte, and then
    /// the inode number of each remaining component, outermost first, as
    /// unsigned LEB128: "/2013", 0, and two varints for
    /// "/2013/<a long folder name>/<a long photo name>". Names never contain
    /// a zero byte, so the two forms cannot be mistaken for each other. The
    /// server keeps nothing, and the handle still resolves after a restart,
    /// as fh_expire_type FH4_PERSISTENT promises.
    fn handle(e: *const Export, fh: Fh) !Handle {
        const p = fh.path();
        var h: Handle = .{};
        if (p.len <= handle_max) {
            @memcpy(h.buf[0..p.len], p);
            h.len = @intCast(p.len);
            return h;
        }
        // Move components from the end of the path into the inode list, one
        // at a time, until the rest of the path, the zero and the list fit.
        var inodes: [handle_max]u64 = undefined;
        var n: usize = 0;
        var varint_bytes: usize = 0;
        var cut = p.len;
        while (true) {
            const st = try e.lstat(p[1..cut]);
            inodes[n] = st.ino;
            n += 1;
            varint_bytes += varintLen(st.ino);
            // "/", the zero and the list: past this, no prefix is short enough.
            if (2 + varint_bytes > handle_max) return error.NameTooLong;
            cut = std.mem.lastIndexOfScalar(u8, p[0..cut], '/').?;
            if (@max(cut, 1) + 1 + varint_bytes <= handle_max) break;
        }
        const prefix = @max(cut, 1); // "/" once every component is an inode
        @memcpy(h.buf[0..prefix], p[0..prefix]);
        h.buf[prefix] = 0;
        var at = prefix + 1;
        while (n > 0) {
            n -= 1;
            at += putVarint(h.buf[at..], inodes[n]);
        }
        h.len = @intCast(at);
        return h;
    }

    /// PUTFH's side of `handle`: the path a handle names. For a path handle
    /// only the shape is checked, as before; whether the path exists is for
    /// the next operation to find out. Each inode is looked for among the
    /// entries of the directory reached so far, which is opened without
    /// following a symlink, so a forged handle cannot leave the export this
    /// way either.
    fn resolve(e: *const Export, io: Io, raw: []const u8) error{ BadHandle, Stale }!Fh {
        if (raw.len > handle_max) return error.BadHandle;
        const zero = std.mem.indexOfScalar(u8, raw, 0) orelse
            return Fh.fromPath(raw) orelse error.BadHandle;
        var fh = Fh.fromPath(raw[0..zero]) orelse return error.BadHandle;
        var rest = raw[zero + 1 ..];
        if (rest.len == 0) return error.BadHandle;
        while (rest.len > 0) {
            const ino, const used = getVarint(rest) orelse return error.BadHandle;
            rest = rest[used..];
            e.beneath(fh) catch return error.Stale;
            var dir = e.dir.openDir(io, fh.relative(), .{ .iterate = true, .follow_symlinks = false }) catch return error.Stale;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch return error.Stale) |entry| {
                if (entry.inode != ino) continue;
                fh = fh.child(entry.name) catch return error.Stale;
                break;
            } else return error.Stale;
        }
        return fh;
    }

    fn varintLen(x: u64) usize {
        var n: usize = 1;
        var v = x >> 7;
        while (v != 0) : (v >>= 7) n += 1;
        return n;
    }

    fn putVarint(out: []u8, x: u64) usize {
        var v = x;
        var i: usize = 0;
        while (v >= 0x80) : (v >>= 7) {
            out[i] = @as(u8, @truncate(v)) | 0x80;
            i += 1;
        }
        out[i] = @intCast(v);
        return i + 1;
    }

    /// The varint at the front of `in` and how many bytes it took, or null
    /// if `in` ends inside it or it does not fit in 64 bits.
    fn getVarint(in: []const u8) ?struct { u64, usize } {
        var x: u64 = 0;
        for (in, 0..) |b, i| {
            if (i == 10 or (i == 9 and b > 1)) return null;
            x |= @as(u64, b & 0x7f) << @intCast(7 * i);
            if (b & 0x80 == 0) return .{ x, i + 1 };
        }
        return null;
    }

    /// PATH_MAX. A target that fills the buffer may have been cut off.
    const link_max = 4096;

    fn readlink(e: *const Export, fh: Fh, buf: *[link_max]u8) error{ NameTooLong, NoEnt, Access, Inval, Io }![]const u8 {
        e.beneath(fh) catch |err| return switch (err) {
            error.NoEnt => error.NoEnt,
            error.Access => error.Access,
            else => error.Inval,
        };
        var z: [path_max:0]u8 = undefined;
        const rel = fh.relative();
        if (rel.len >= z.len) return error.NameTooLong;
        @memcpy(z[0..rel.len], rel);
        z[rel.len] = 0;
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.readlinkat(e.dir.handle, &z, buf, buf.len)
        else
            @as(usize, @bitCast(std.c.readlinkat(e.dir.handle, &z, buf, buf.len)));
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            .NOENT => return error.NoEnt,
            .ACCES => return error.Access,
            .INVAL => return error.Inval,
            else => return error.Io,
        }
        if (rc == buf.len) return error.NameTooLong;
        return buf[0..rc];
    }

    /// Would a client that resolves `target` from a directory `depth_below`
    /// levels below the export root end up above the root? Absolute targets do.
    fn escapes(depth_below: usize, target: []const u8) bool {
        if (target.len > 0 and target[0] == '/') return true;
        var d: isize = @intCast(depth_below);
        var it = std.mem.tokenizeScalar(u8, target, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            d += if (std.mem.eql(u8, part, "..")) -1 else 1;
            if (d < 0) return true;
        }
        return false;
    }

    const Stat = struct {
        kind: enum { file, directory, symlink, other },
        ino: u64,
        mode: u32,
        nlink: u32,
        uid: u32,
        gid: u32,
        size: u64,
        allocated_bytes: u64,
        atime: Time,
        mtime: Time,
        ctime: Time,

        const Time = struct { sec: i64, nsec: u32 };

        /// The change attribute: the inode's change time in nanoseconds, which
        /// is time_metadata (RFC 8881 §5.8.1.4). barge is read-only but the
        /// folder is not: chmod, link, unlink, a rename onto or away from the
        /// file and a rewrite that sets the mtime back all move the ctime, and
        /// leave the mtime where it was or put it anywhere.
        fn change(st: Stat) u64 {
            return @as(u64, @intCast(st.ctime.sec)) * std.time.ns_per_s + st.ctime.nsec;
        }
    };

    /// The kernel's own stat record. std's File.Stat has no uid or gid, and
    /// on Linux std reaches the kernel through statx, which a 3.2 kernel
    /// does not have, so on Linux this is the ARM EABI `struct stat64` and
    /// the fstatat64 syscall; elsewhere it is libc's fstatat.
    const Raw = switch (builtin.os.tag) {
        .linux => extern struct {
            dev: u64,
            pad0: [4]u8,
            ino_truncated: u32,
            mode: u32,
            nlink: u32,
            uid: u32,
            gid: u32,
            rdev: u64,
            pad3: [4]u8,
            size: i64,
            blksize: u32,
            blocks: u64,
            atime: u32,
            atime_nsec: u32,
            mtime: u32,
            mtime_nsec: u32,
            ctime: u32,
            ctime_nsec: u32,
            ino: u64,
        },
        else => std.c.Stat,
    };

    fn stat(e: *const Export, io: Io, fh: Fh) !Stat {
        _ = io;
        try e.beneath(fh);
        return e.lstat(fh.relative());
    }

    /// Every directory on the way to `fh` must really be a directory. fstatat,
    /// readlinkat and openat follow a symlink in the middle of a path, so a
    /// forged handle "/link/passwd" (decode accepts it: it is a well-formed
    /// path) would be resolved outside the export. A link as the last
    /// component is fine; it is what READLINK reads.
    fn beneath(e: *const Export, fh: Fh) !void {
        const rel = fh.relative();
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, rel, i, '/')) |cut| : (i = cut + 1) {
            const st = try e.lstat(rel[0..cut]);
            if (st.kind != .directory) return error.NotDir;
        }
    }

    /// lstat's NUL-terminated copy of the path. On the stack it would cost a
    /// path_max fill of undefined memory on every call in a safe build, and
    /// READDIR makes two calls per entry. One per thread: lstat never nests.
    threadlocal var lstat_path: [path_max:0]u8 = undefined;

    fn lstat(e: *const Export, rel: []const u8) !Stat {
        const z = &lstat_path;
        if (rel.len >= z.len) return error.NameTooLong;
        @memcpy(z[0..rel.len], rel);
        z[rel.len] = 0;
        var st: Raw = undefined;
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.syscall4(.fstatat64, @as(usize, @bitCast(@as(isize, e.dir.handle))), @intFromPtr(z), @intFromPtr(&st), 0x100) // AT_SYMLINK_NOFOLLOW
        else
            std.c.fstatat(e.dir.handle, z, &st, std.c.AT.SYMLINK_NOFOLLOW);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            .NOENT => return error.NoEnt,
            .NOTDIR => return error.NotDir,
            .ACCES => return error.Access,
            else => |errno| return std.posix.unexpectedErrno(errno),
        }
        const mode: u32 = @intCast(st.mode);
        return .{
            .kind = switch (mode & std.posix.S.IFMT) {
                std.posix.S.IFREG => .file,
                std.posix.S.IFDIR => .directory,
                std.posix.S.IFLNK => .symlink,
                else => .other,
            },
            .ino = @intCast(st.ino),
            .mode = mode & 0o7777,
            .nlink = @intCast(st.nlink),
            .uid = @intCast(st.uid),
            .gid = @intCast(st.gid),
            .size = @intCast(st.size),
            .allocated_bytes = @as(u64, @intCast(st.blocks)) * 512,
            .atime = if (builtin.os.tag == .linux) .{ .sec = st.atime, .nsec = st.atime_nsec } else time(st.atime()),
            .mtime = if (builtin.os.tag == .linux) .{ .sec = st.mtime, .nsec = st.mtime_nsec } else time(st.mtime()),
            .ctime = if (builtin.os.tag == .linux) .{ .sec = st.ctime, .nsec = st.ctime_nsec } else time(st.ctime()),
        };
    }

    /// READDIR's cookieverf: the directory's mtime in nanoseconds, big-endian.
    /// A create, unlink or rename inside the directory changes it.
    fn verifier(st: Stat) [8]u8 {
        var out: [8]u8 = undefined;
        std.mem.writeInt(u64, &out, @as(u64, @intCast(st.mtime.sec)) * std.time.ns_per_s + st.mtime.nsec, .big);
        return out;
    }

    fn time(ts: std.c.timespec) Stat.Time {
        return .{ .sec = @intCast(ts.sec), .nsec = @intCast(ts.nsec) };
    }

    fn openFile(e: *const Export, io: Io, fh: Fh) !Io.File {
        try e.beneath(fh);
        return e.dir.openFile(io, fh.relative(), .{}) catch |err| switch (err) {
            error.FileNotFound => error.NoEnt,
            error.AccessDenied => error.Access,
            else => |x| x,
        };
    }

    fn open(e: *const Export, io: Io, fh: Fh) !Io.Dir {
        try e.beneath(fh);
        return e.dir.openDir(io, fh.relative(), .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => error.NotDir,
            error.FileNotFound => error.NoEnt,
            else => |x| x,
        };
    }

    /// The filesystem the export is on, in bytes and inodes.
    const StatFs = struct {
        space_avail: u64,
        space_free: u64,
        space_total: u64,
        files_free: u64,
        files_total: u64,
    };

    /// The kernel's statfs record. On Linux it is the ARM EABI
    /// `struct statfs64`, packed to 84 bytes, from the fstatfs64 syscall for
    /// the same reason `stat` uses fstatat64; elsewhere it is libc's fstatfs.
    const RawStatFs = switch (builtin.os.tag) {
        .linux => extern struct {
            type: u32,
            bsize: u32,
            blocks: u64 align(4),
            bfree: u64 align(4),
            bavail: u64 align(4),
            files: u64 align(4),
            ffree: u64 align(4),
            fsid: [2]i32,
            namelen: u32,
            frsize: u32, // the unit of blocks; bsize is the preferred I/O size
            flags: u32,
            spare: [4]u32,
        },
        else => extern struct {
            frsize: u32, // f_bsize, the unit of blocks
            iosize: i32,
            blocks: u64,
            bfree: u64,
            bavail: u64,
            files: u64,
            ffree: u64,
            rest: [2120]u8,
        },
    };
    comptime {
        std.debug.assert(@sizeOf(RawStatFs) == if (builtin.os.tag == .linux) 84 else 2168);
    }

    extern "c" fn fstatfs(fd: c_int, buf: *RawStatFs) c_int;

    fn statfs(e: *const Export) !StatFs {
        var raw: RawStatFs = undefined;
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.syscall3(.fstatfs64, @as(usize, @bitCast(@as(isize, e.dir.handle))), @sizeOf(RawStatFs), @intFromPtr(&raw))
        else
            fstatfs(e.dir.handle, &raw);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            else => |errno| return std.posix.unexpectedErrno(errno),
        }
        return .{
            .space_avail = raw.bavail * raw.frsize,
            .space_free = raw.bfree * raw.frsize,
            .space_total = raw.blocks * raw.frsize,
            .files_free = raw.ffree,
            .files_total = raw.files,
        };
    }
};

/// The attributes this server answers, by their numbers in RFC 8881 §5.6/§5.7.
const Attrs = struct {
    const supported = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 16, 17, 18, 19, 20, 21, 22, 23, 25, 26, 27, 28, 29, 30, 31, 33, 34, 35, 36, 37, 41, 42, 43, 44, 45, 47, 52, 53, 55, 75 };
    const words = 3; // bit 75 lives in the third word

    const access_read: u32 = 0x01;
    const access_lookup: u32 = 0x02;
    const access_execute: u32 = 0x20;
    const access_all: u32 = 0x3f;

    const Bitmap = struct {
        w: [words]u32 = .{ 0, 0, 0 },

        fn has(b: Bitmap, bit: u8) bool {
            return b.w[bit / 32] >> @intCast(bit % 32) & 1 == 1;
        }

        fn set(b: *Bitmap, bit: u8) void {
            b.w[bit / 32] |= @as(u32, 1) << @intCast(bit % 32);
        }

        fn count(b: Bitmap) u32 {
            return @popCount(b.w[0]) + @popCount(b.w[1]) + @popCount(b.w[2]);
        }

        fn write(b: Bitmap, w: *Xdr.Writer) !void {
            try w.word(words);
            for (b.w) |x| try w.word(x);
        }
    };

    const supported_bitmap: Bitmap = blk: {
        var b: Bitmap = .{};
        for (supported) |bit| b.set(bit);
        break :blk b;
    };

    fn readBitmap(r: *Xdr.Reader) !Bitmap {
        const n = try r.word();
        var b: Bitmap = .{};
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const x = try r.word();
            if (i < words) b.w[i] = x;
        }
        return b;
    }

    /// fattr4: the bitmap of what is actually answered, then the values in
    /// bit order as one opaque. Returns how many attributes were written.
    fn write(w: *Xdr.Writer, requested: Bitmap, handle: []const u8, st: Export.Stat, fs: Export.StatFs, limits: Nfs4.Limits) !u32 {
        var scratch: [1024]u8 = undefined;
        var v: Xdr.Writer = .{ .buf = &scratch };
        var answered: Bitmap = .{};
        var n: u32 = 0;
        for (supported) |bit| {
            if (!requested.has(bit)) continue;
            try value(&v, bit, handle, st, fs, limits);
            answered.set(bit);
            n += 1;
        }
        try answered.write(w);
        try w.bytes(v.written());
        return n;
    }

    /// The fattr4 of a READDIR entry that has nothing to report but its error.
    fn writeError(w: *Xdr.Writer, status: Nfs4.Status) !void {
        var only: Bitmap = .{};
        only.set(11);
        try only.write(w);
        var value_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &value_buf, @backingInt(status), .big);
        try w.bytes(&value_buf);
    }

    fn value(v: *Xdr.Writer, bit: u8, handle: []const u8, st: Export.Stat, fs: Export.StatFs, limits: Nfs4.Limits) !void {
        switch (bit) {
            0 => try supported_bitmap.write(v), // supported_attrs
            1 => try v.word(switch (st.kind) { // type: nfs_ftype4
                .file => 1,
                .directory => 2,
                .symlink => 5,
                .other => 7, // NF4SOCK, the least wrong of the rest
            }),
            2 => try v.word(0), // fh_expire_type: FH4_PERSISTENT
            3 => try v.hyper(st.change()), // change
            4 => try v.hyper(st.size),
            5 => try v.word(1), // link_support
            6 => try v.word(1), // symlink_support: READLINK works; creating links does not
            7 => try v.word(0), // named_attr
            8 => { // fsid
                try v.hyper(0x6261_7267); // "barg"
                try v.hyper(0);
            },
            9 => try v.word(0), // unique_handles: false, a hard link has a handle per name
            10 => try v.word(lease_seconds),
            11 => try v.word(0), // rdattr_error: NFS4_OK; READDIR writes a failed entry's own
            13 => try v.word(0), // aclsupport: none
            16 => try v.word(0), // case_insensitive
            17 => try v.word(1), // case_preserving
            18 => try v.word(1), // chown_restricted
            19 => try v.bytes(handle), // filehandle
            20 => try v.hyper(st.ino), // fileid
            21 => try v.hyper(fs.files_free), // files_avail: statfs has no per-user count
            22 => try v.hyper(fs.files_free), // files_free
            23 => try v.hyper(fs.files_total), // files_total
            25 => try v.word(0), // hidden
            26 => try v.word(1), // homogeneous
            27 => try v.hyper(1 << 63), // maxfilesize
            28 => try v.word(1), // maxlink
            29 => try v.word(255), // maxname
            // Never lower this below what the session grants (Part 3, exercise 5). The client
            // clamps rsize to it after mounting but sizes its I/O buffers as max(rsize, wsize)
            // from the clamped rsize, and a regular-file buffer is always that big: it splits
            // into ceil(bufsize / rsize) READs whatever the file size. rsize=64K with wsize=1M
            // is 16 READs for a 17-byte file, and 10 MiB costs 160 reads instead of 10.
            // If a cap is ever wanted, cap maxwrite with it.
            30 => try v.hyper(limits.max_response - 4096), // maxread
            31 => try v.hyper(limits.max_request - 4096), // maxwrite
            33 => try v.word(st.mode), // mode
            34 => try v.word(1), // no_trunc
            35 => try v.word(st.nlink), // numlinks
            36 => try v.bytes(try numeric(st.uid)), // owner
            37 => try v.bytes(try numeric(st.gid)), // owner_group
            41 => { // rawdev
                try v.word(0);
                try v.word(0);
            },
            42 => try v.hyper(fs.space_avail), // space_avail
            43 => try v.hyper(fs.space_free), // space_free
            44 => try v.hyper(fs.space_total), // space_total
            45 => try v.hyper(st.allocated_bytes), // space_used: allocated to this object
            47 => try nfstime(v, st.atime), // time_access
            52 => try nfstime(v, st.ctime), // time_metadata
            53 => try nfstime(v, st.mtime), // time_modify
            55 => try v.hyper(st.ino), // mounted_on_fileid
            75 => try v.word(0), // suppattr_exclcreat: an empty bitmap
            else => unreachable,
        }
    }

    const lease_seconds: u32 = 90;

    fn nfstime(v: *Xdr.Writer, t: Export.Stat.Time) !void {
        try v.hyper(@bitCast(t.sec));
        try v.word(t.nsec);
    }

    threadlocal var numeric_buf: [16]u8 = undefined;

    /// RFC 8881 §5.9: a decimal string with no leading zeros may stand for a uid or gid.
    fn numeric(id: u32) ![]const u8 {
        return std.fmt.bufPrint(&numeric_buf, "{d}", .{id});
    }
};

test "filesystem attributes come from statfs, space_used from the file's blocks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "sparse", .{});
    defer file.close(io);
    try file.setLength(io, 1 << 30);
    const export_dir: Export = .{ .dir = tmp.dir, .name = "." };
    const fh = try Export.Fh.root.child("sparse");
    const st = try export_dir.stat(io, fh);
    const fs = try export_dir.statfs();
    try std.testing.expect(st.allocated_bytes < st.size);
    try std.testing.expect(fs.space_total >= fs.space_free and fs.space_free >= fs.space_avail and fs.space_avail > 0);
    try std.testing.expect(fs.files_total >= fs.files_free);

    var requested: Attrs.Bitmap = .{};
    for ([_]u8{ 45, 21, 44, 22, 43, 23, 42 }) |bit| requested.set(bit);
    var buf: [128]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &buf };
    try std.testing.expectEqual(@as(u32, 7), try Attrs.write(&w, requested, fh.path(), st, fs, .{}));
    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(requested, try Attrs.readBitmap(&r));
    var values: Xdr.Reader = .{ .buf = try r.bytes() };
    for ([_]u64{ fs.files_free, fs.files_free, fs.files_total, fs.space_avail, fs.space_free, fs.space_total, st.allocated_bytes }) |expected| {
        try std.testing.expectEqual(expected, try values.hyper());
    }
    try std.testing.expectEqual(@as(usize, 0), values.remaining());
}

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var port: u16 = 20490;
    var export_path: []const u8 = ".";
    var workers: u32 = 4;
    var limits: Nfs4.Limits = .{};
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |arg| port = try std.fmt.parseInt(u16, arg, 10);
    if (args.next()) |arg| export_path = arg;
    if (args.next()) |arg| workers = @max(1, try std.fmt.parseInt(u32, arg, 10));
    if (args.next()) |arg| limits.slots = @min(@max(1, try std.fmt.parseInt(u32, arg, 10)), Nfs4.Server.max_slots);
    var pool_size: u32 = workers;
    if (args.next()) |arg| pool_size = @max(1, try std.fmt.parseInt(u32, arg, 10));

    const now = Io.Clock.Timestamp.now(io, .real);
    const seconds: u64 = @intCast(@divTrunc(now.raw.nanoseconds, std.time.ns_per_s));
    const export_dir = try Io.Dir.cwd().openDir(io, export_path, .{ .iterate = true });
    var server: Nfs4.Server = .{
        .limits = limits,
        .boot = seconds & 0xffff_ffff,
        .io = io,
        .export_dir = .{ .dir = export_dir, .name = export_path },
    };

    const pool = try Pool.init(&server, pool_size);
    const addr = try Io.net.IpAddress.parse("0.0.0.0", port);
    var listener = try addr.listen(io, .{ .reuse_address = false });
    defer listener.deinit(io);
    log("barge: NFSv4.1 on {f}, exporting \"{s}\" read-only, granting up to {d}-byte requests and replies, {d} slots, {d} workers per connection, {d} shared buffers", .{ addr, export_path, limits.max_request, limits.slots, workers, pool_size });
    var connections: Io.Group = .init;
    while (true) {
        const stream = try listener.accept(io);
        log("connection from {f}", .{stream.socket.address});
        connections.concurrent(io, connection, .{ io, &server, pool, stream, workers }) catch |err| {
            log("connection error: {t}", .{err});
            stream.close(io);
        };
    }
}

/// A server with one client that has one session, as CREATE_SESSION leaves it: what the tests below run their compounds on.
fn testSession(server: *Nfs4.Server, sid: [16]u8, maxops: u32) void {
    const granted: Nfs4.ChannelAttrs = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 0, .maxoperations = maxops, .maxrequests = 64, .rdma_ird = null };
    server.clients[0] = .{ .verifier = @splat(0), .owner = undefined, .owner_len = 0, .clientid = 1, .create_seq = 2, .session = .{ .id = sid, .granted = granted, .csr_flags = 0, .back_attrs = granted } };
}

test "a SEQUENCE that is not first gets NFS4ERR_SEQUENCE_POS and stops the compound" {
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = std.testing.io, .export_dir = undefined };
    testSession(&server, sid, 8);

    var args_buf: [256]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("two_sequence");
    try a.word(Nfs4.minor);
    try a.word(3);
    for (0..2) |_| {
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        for ([_]u32{ 1, 0, 0, 0 }) |v| try a.word(v);
    }
    try a.word(@backingInt(Nfs4.Op.reclaim_complete));
    try a.word(0);

    var out_buf: [256]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);

    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(@backingInt(Nfs4.Status.sequence_pos), try r.word());
    try std.testing.expectEqualStrings("two_sequence", try r.bytes());
    try std.testing.expectEqual(2, try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try r.word());
    _ = try r.fixed(16 + 5 * 4);
    try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.sequence_pos), try r.word());
    try std.testing.expectEqual(0, r.remaining());
}

test "a first op that does not start a compound gets NFS4ERR_OP_NOT_IN_SESSION and does not run" {
    var server: Nfs4.Server = .{ .boot = 1, .io = std.testing.io, .export_dir = undefined };
    testSession(&server, @splat(0xab), 8);

    var args_buf: [64]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("putrootfh");
    try a.word(Nfs4.minor);
    try a.word(2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.getfh));

    var out_buf: [64]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);

    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(@backingInt(Nfs4.Status.op_not_in_session), try r.word());
    try std.testing.expectEqualStrings("putrootfh", try r.bytes());
    try std.testing.expectEqual(1, try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Op.putrootfh), try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.op_not_in_session), try r.word());
    try std.testing.expectEqual(0, r.remaining());
}

test "a READDIR continued with the verifier of an older listing gets NFS4ERR_NOT_SAME" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |n| (try tmp.dir.createFile(io, n, .{})).close(io);

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    testSession(&server, sid, 8);

    const verf = Export.verifier(try server.export_dir.stat(io, Export.Fh.root));
    try std.testing.expectEqual(Nfs4.Status.ok, try readdirStatus(&server, 3, &verf));
    try std.testing.expectEqual(Nfs4.Status.not_same, try readdirStatus(&server, 3, &@as([8]u8, @splat(0))));
    try std.testing.expectEqual(Nfs4.Status.ok, try readdirStatus(&server, 0, &@as([8]u8, @splat(0))));

    (try tmp.dir.createFile(io, "d", .{})).close(io);
    try std.testing.expectEqual(Nfs4.Status.not_same, try readdirStatus(&server, 3, &verf));
}

fn readdirStatus(server: *Nfs4.Server, cookie: u64, verf: *const [8]u8) !Nfs4.Status {
    var args_buf: [256]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("readdir");
    try a.word(Nfs4.minor);
    try a.word(3);
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&server.clients[0].?.session.?.id);
    try a.word(server.clients[0].?.session.?.slots[0].seq +% 1); // the next sequence id on slot 0
    for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.readdir));
    try a.hyper(cookie);
    try a.fixed(verf);
    for ([_]u32{ 4096, 4096, 0 }) |v| try a.word(v); // dircount, maxcount, no attributes

    var out_buf: [4096]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
    var r: Xdr.Reader = .{ .buf = w.written() };
    return @fromBackingInt(@intCast(try r.word()));
}

test "more operations than the granted ca_maxoperations gets NFS4ERR_TOO_MANY_OPS on the SEQUENCE and nothing runs" {
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = std.testing.io, .export_dir = undefined };
    testSession(&server, sid, 3);

    // Three operations fit; four do not.
    for ([_]u32{ 3, 4 }) |nops| {
        var args_buf: [256]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args_buf };
        try a.bytes("ops");
        try a.word(Nfs4.minor);
        try a.word(nops);
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        try a.word(server.clients[0].?.session.?.slots[0].seq +% 1); // the next sequence id on slot 0
        for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        for (0..nops - 2) |_| try a.word(@backingInt(Nfs4.Op.getfh));

        var out_buf: [256]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &out_buf };
        _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);

        var r: Xdr.Reader = .{ .buf = w.written() };
        if (nops <= 3) {
            try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try r.word());
            try std.testing.expectEqualStrings("ops", try r.bytes());
            try std.testing.expectEqual(3, try r.word());
        } else {
            try std.testing.expectEqual(@backingInt(Nfs4.Status.too_many_ops), try r.word());
            try std.testing.expectEqualStrings("ops", try r.bytes());
            try std.testing.expectEqual(1, try r.word());
            try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
            try std.testing.expectEqual(@backingInt(Nfs4.Status.too_many_ops), try r.word());
            try std.testing.expectEqual(0, r.remaining());
        }
    }
}

test "a retry of a slot's sequence id with other arguments gets NFS4ERR_SEQ_FALSE_RETRY, an identical one gets the cached reply" {
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = std.testing.io, .export_dir = undefined };
    testSession(&server, sid, 8);

    const first_seq = server.clients[0].?.session.?.slots[0].seq +% 1; // the next sequence id on slot 0
    // (extra ops after PUTROOTFH, expected status of the whole compound, same sequence id as the first)
    const Case = struct { getfhs: u32, status: Nfs4.Status };
    var first_reply: [256]u8 = undefined;
    var first_len: usize = 0;
    for ([_]Case{
        .{ .getfhs = 1, .status = .ok }, // the original
        .{ .getfhs = 1, .status = .ok }, // the same request again: replayed
        .{ .getfhs = 0, .status = .seq_false_retry }, // other operations
    }, 0..) |c, i| {
        var args_buf: [256]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args_buf };
        try a.bytes("false");
        try a.word(Nfs4.minor);
        try a.word(2 + c.getfhs);
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        try a.word(first_seq);
        for ([_]u32{ 0, 0, 1 }) |v| try a.word(v); // slot 0, highest 0, cachethis
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        for (0..c.getfhs) |_| try a.word(@backingInt(Nfs4.Op.getfh));

        var out_buf: [256]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &out_buf };
        _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
        var r: Xdr.Reader = .{ .buf = w.written() };
        if (c.status == .seq_false_retry) {
            try std.testing.expectEqual(@backingInt(Nfs4.Status.seq_false_retry), try r.word());
            _ = try r.bytes();
            try std.testing.expectEqual(1, try r.word());
            try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
            try std.testing.expectEqual(@backingInt(Nfs4.Status.seq_false_retry), try r.word());
            try std.testing.expectEqual(0, r.remaining());
            // the slot still holds the original reply
            try std.testing.expectEqual(first_len, server.clients[0].?.session.?.slots[0].len);
            try std.testing.expectEqualSlices(u8, first_reply[0..first_len], server.clients[0].?.session.?.slots[0].reply[0..first_len]);
        } else {
            try std.testing.expectEqual(@backingInt(c.status), try r.word());
            if (i == 0) {
                first_len = w.written().len;
                @memcpy(first_reply[0..first_len], w.written());
            } else {
                try std.testing.expectEqualSlices(u8, first_reply[0..first_len], w.written());
            }
        }
    }
    try std.testing.expectEqual(first_seq, server.clients[0].?.session.?.slots[0].seq);
}

test "escapes: absolute targets and too many .. leave the export" {
    try std.testing.expect(!Export.escapes(0, "a/b"));
    try std.testing.expect(!Export.escapes(0, "./a"));
    try std.testing.expect(!Export.escapes(1, "../a"));
    try std.testing.expect(!Export.escapes(2, "../../a"));
    try std.testing.expect(Export.escapes(0, "../a"));
    try std.testing.expect(Export.escapes(1, "../../a"));
    try std.testing.expect(Export.escapes(0, "a/../.."));
    try std.testing.expect(Export.escapes(3, "/etc/passwd"));
}

test "READLINK returns the target, LOOKUP refuses to walk through a link" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, "file", .{})).close(io);
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.symLink(io, "sub/../file", "rel", .{});
    try tmp.dir.symLink(io, "/etc", "abs", .{});

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    testSession(&server, sid, 8);

    // PUTROOTFH, LOOKUP <a>, then <last>; returns the last op's status and, for READLINK ok, its text.
    const Run = struct {
        fn go(srv: *Nfs4.Server, a_name: []const u8, last: Nfs4.Op, b_name: []const u8, text: *[64]u8) !struct { Nfs4.Status, []const u8 } {
            var args_buf: [256]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            try a.bytes("readlink");
            try a.word(Nfs4.minor);
            try a.word(if (b_name.len > 0) 5 else 4);
            try a.word(@backingInt(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(srv.clients[0].?.session.?.slots[0].seq +% 1); // the next sequence id on slot 0
            for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
            try a.word(@backingInt(Nfs4.Op.putrootfh));
            try a.word(@backingInt(Nfs4.Op.lookup));
            try a.bytes(a_name);
            if (b_name.len > 0) {
                try a.word(@backingInt(Nfs4.Op.lookup));
                try a.bytes(b_name);
            }
            try a.word(@backingInt(last));
            var out_buf: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out_buf };
            _ = try srv.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
            var r: Xdr.Reader = .{ .buf = w.written() };
            const top: Nfs4.Status = @fromBackingInt(@intCast(try r.word()));
            _ = try r.bytes(); // tag
            const n = try r.word();
            var st: Nfs4.Status = top;
            var n_seen: u32 = 0;
            var out: []const u8 = "";
            while (n_seen < n) : (n_seen += 1) {
                const op = try r.word();
                st = @fromBackingInt(@intCast(try r.word()));
                if (op == @backingInt(Nfs4.Op.sequence) and st == .ok) _ = try r.fixed(16 + 5 * 4);
                if (op == @backingInt(Nfs4.Op.readlink) and st == .ok) {
                    const t = try r.bytes();
                    @memcpy(text[0..t.len], t);
                    out = text[0..t.len];
                }
            }
            return .{ st, out };
        }
    };
    var text: [64]u8 = undefined;
    var res = try Run.go(&server, "rel", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.ok, res[0]);
    try std.testing.expectEqualStrings("sub/../file", res[1]);
    res = try Run.go(&server, "abs", .readlink, "", &text);
    try std.testing.expectEqualStrings("/etc", res[1]);
    res = try Run.go(&server, "file", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.wrong_type, res[0]);
    res = try Run.go(&server, "sub", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.isdir, res[0]);
    // abs -> /etc: LOOKUP "hosts" below the link must not reach /etc/hosts
    res = try Run.go(&server, "abs", .lookup, "hosts", &text);
    try std.testing.expectEqual(Nfs4.Status.symlink, res[0]);
    res = try Run.go(&server, "file", .lookup, "x", &text);
    try std.testing.expectEqual(Nfs4.Status.notdir, res[0]);
}

test "a path handle cannot walk through a symlink to leave the export" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(io, "/etc", "out", .{});
    const e: Export = .{ .dir = tmp.dir, .name = "." };
    // "/out" itself is a link and may be stat'ed; "/out/hosts" is a forged handle.
    try std.testing.expectEqual(.symlink, (try e.stat(io, Export.Fh.fromPath("/out").?)).kind);
    try std.testing.expectError(error.NotDir, e.stat(io, Export.Fh.fromPath("/out/hosts").?));
}

/// `s` written `n` times, at compile time.
fn repeated(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        @setEvalBranchQuota(10 * s.len * n + 1000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        break :blk &final;
    };
}

test "a path too long for a handle is the part that fits and inode numbers, and resolves back" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = repeated("Б", 60); // 120 bytes: two per Cyrillic letter
    const inner = repeated("Д", 60);
    try tmp.dir.createDirPath(io, folder ++ "/" ++ inner);
    (try tmp.dir.createFile(io, "short.txt", .{})).close(io);
    (try tmp.dir.createFile(io, folder ++ "/IMG_0001.JPG", .{})).close(io);
    (try tmp.dir.createFile(io, folder ++ "/" ++ inner ++ "/IMG_0002.JPG", .{})).close(io);
    const e: Export = .{ .dir = tmp.dir, .name = "." };

    const Case = struct { path: []const u8, starts: []const u8 };
    for ([_]Case{
        .{ .path = "/short.txt", .starts = "/short.txt" }, // fits: the path itself, as always
        .{ .path = "/" ++ folder, .starts = "/" ++ folder }, // 121 bytes, still fits
        .{ .path = "/" ++ folder ++ "/IMG_0001.JPG", .starts = "/" ++ folder ++ "\x00" }, // 134: folder, then one inode
        .{ .path = "/" ++ folder ++ "/" ++ inner, .starts = "/" ++ folder ++ "\x00" }, // 242
        .{ .path = "/" ++ folder ++ "/" ++ inner ++ "/IMG_0002.JPG", .starts = "/\x00" }, // 255: three inodes
    }) |case| {
        const h = try e.handle(Export.Fh.fromPath(case.path).?);
        try std.testing.expect(h.len <= Export.handle_max);
        try std.testing.expect(std.mem.startsWith(u8, h.bytes(), case.starts));
        if (case.path.len <= Export.handle_max) try std.testing.expectEqualStrings(case.path, h.bytes());
        const back = try e.resolve(io, h.bytes());
        try std.testing.expectEqualStrings(case.path, back.path());
        try std.testing.expectEqualStrings(h.bytes(), (try e.handle(back)).bytes());
    }

    // A handle for something that is no longer there is stale, not malformed.
    const gone = try e.handle(Export.Fh.fromPath("/" ++ folder ++ "/IMG_0001.JPG").?);
    try tmp.dir.deleteFile(io, folder ++ "/IMG_0001.JPG");
    try std.testing.expectError(error.Stale, e.resolve(io, gone.bytes()));
    // Malformed: nothing after the zero, a varint cut short, a prefix that is not a path.
    try std.testing.expectError(error.BadHandle, e.resolve(io, "/\x00"));
    try std.testing.expectError(error.BadHandle, e.resolve(io, "/\x00\x81"));
    try std.testing.expectError(error.BadHandle, e.resolve(io, "x\x00\x01"));
}

test "a handle of inodes cannot walk through a symlink to leave the export" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "export/in");
    (try tmp.dir.createFile(io, "outside/secret", .{})).close(io);
    (try tmp.dir.createFile(io, "export/in/x", .{})).close(io);
    try tmp.dir.symLink(io, "../outside", "export/out", .{});
    const top: Export = .{ .dir = tmp.dir, .name = "." };
    var export_dir = try tmp.dir.openDir(io, "export", .{ .iterate = true });
    defer export_dir.close(io);
    const e: Export = .{ .dir = export_dir, .name = "export" };

    const secret = (try top.lstat("outside/secret")).ino;
    const link = (try e.lstat("out")).ino;
    var buf: [64]u8 = undefined;
    // "/out" then the secret's inode: "/out" is a link, not a directory.
    var n = putTestHandle(&buf, "/out", &.{secret});
    try std.testing.expectError(error.Stale, e.resolve(io, buf[0..n]));
    // From the root, the link by its inode, then the secret: the same refusal.
    n = putTestHandle(&buf, "/", &.{ link, secret });
    try std.testing.expectError(error.Stale, e.resolve(io, buf[0..n]));
    // The same shape through a real directory works.
    n = putTestHandle(&buf, "/", &.{ (try e.lstat("in")).ino, (try e.lstat("in/x")).ino });
    try std.testing.expectEqualStrings("/in/x", (try e.resolve(io, buf[0..n])).path());
}

fn putTestHandle(buf: []u8, prefix: []const u8, inodes: []const u64) usize {
    @memcpy(buf[0..prefix.len], prefix);
    buf[prefix.len] = 0;
    var at = prefix.len + 1;
    for (inodes) |ino| at += Export.putVarint(buf[at..], ino);
    return at;
}

test "a path no handle can hold: deeper than 128 bytes of names or inodes, or longer than path_max" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const e: Export = .{ .dir = tmp.dir, .name = "." };
    // 130 one-letter folders: 260 bytes as names, at least 132 as inodes.
    const deep = repeated("/d", 130);
    try tmp.dir.createDirPath(io, deep[1..]);
    try std.testing.expectError(error.NameTooLong, e.handle(Export.Fh.fromPath(deep).?));
    // Over path_max a path cannot even be named.
    try std.testing.expectEqual(@as(?Export.Fh, null), Export.Fh.fromPath("/" ++ repeated("a", Export.path_max)));
    try std.testing.expectError(error.NameTooLong, Export.Fh.fromPath("/" ++ repeated("a", 1000)).?.child(repeated("b", 24)));
}

/// SEQUENCE and then `ops`, which hold `nops` operations already encoded.
/// Returns the reply positioned after the SEQUENCE result.
fn compoundAfterSequence(server: *Nfs4.Server, seq: u32, nops: u32, ops: []const u8, out: []u8) !Xdr.Reader {
    var args_buf: [4096]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("long");
    try a.word(Nfs4.minor);
    try a.word(nops + 1);
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&server.clients[0].?.session.?.id);
    for ([_]u32{ seq, 0, 0, 0 }) |v| try a.word(v);
    try a.fixed(ops);
    var w: Xdr.Writer = .{ .buf = out };
    _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
    var r: Xdr.Reader = .{ .buf = w.written() };
    _ = try r.word(); // status of the compound
    _ = try r.bytes(); // tag
    _ = try r.word(); // number of results
    try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
    try std.testing.expectEqual(@as(u32, 0), try r.word());
    _ = try r.fixed(16 + 5 * 4);
    return r;
}

fn expectOp(r: *Xdr.Reader, op: Nfs4.Op, status: Nfs4.Status) !void {
    try std.testing.expectEqual(@backingInt(op), try r.word());
    try std.testing.expectEqual(@backingInt(status), try r.word());
}

test "LOOKUP and GETFH, PUTFH and GETFH, and READDIR's filehandle attribute agree on a long path's handle" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = repeated("Б", 60);
    const inner = repeated("Д", 60);
    try tmp.dir.createDirPath(io, folder ++ "/" ++ inner);
    (try tmp.dir.createFile(io, folder ++ "/" ++ inner ++ "/IMG_0002.JPG", .{})).close(io);

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    testSession(&server, sid, 8);
    var out: [4096]u8 = undefined;
    var ops_buf: [1024]u8 = undefined;

    // PUTROOTFH, LOOKUP x3, GETFH
    var o: Xdr.Writer = .{ .buf = &ops_buf };
    try o.word(@backingInt(Nfs4.Op.putrootfh));
    for ([_][]const u8{ folder, inner, "IMG_0002.JPG" }) |name| {
        try o.word(@backingInt(Nfs4.Op.lookup));
        try o.bytes(name);
    }
    try o.word(@backingInt(Nfs4.Op.getfh));
    var r = try compoundAfterSequence(&server, 1, 5, o.written(), &out);
    try expectOp(&r, .putrootfh, .ok);
    for (0..3) |_| try expectOp(&r, .lookup, .ok);
    try expectOp(&r, .getfh, .ok);
    var looked_up: [Export.handle_max]u8 = undefined;
    const fh_bytes = try r.bytes();
    try std.testing.expect(fh_bytes.len <= Export.handle_max);
    @memcpy(looked_up[0..fh_bytes.len], fh_bytes);
    const handle = looked_up[0..fh_bytes.len];

    // PUTFH what came back, GETFH: the same bytes.
    o = .{ .buf = &ops_buf };
    try o.word(@backingInt(Nfs4.Op.putfh));
    try o.bytes(handle);
    try o.word(@backingInt(Nfs4.Op.getfh));
    r = try compoundAfterSequence(&server, 2, 2, o.written(), &out);
    try expectOp(&r, .putfh, .ok);
    try expectOp(&r, .getfh, .ok);
    try std.testing.expectEqualSlices(u8, handle, try r.bytes());

    // READDIR of the folder above it, asking for the filehandle attribute.
    o = .{ .buf = &ops_buf };
    try o.word(@backingInt(Nfs4.Op.putrootfh));
    for ([_][]const u8{ folder, inner }) |name| {
        try o.word(@backingInt(Nfs4.Op.lookup));
        try o.bytes(name);
    }
    try o.word(@backingInt(Nfs4.Op.readdir));
    try o.hyper(0);
    try o.fixed(&@as([8]u8, @splat(0)));
    for ([_]u32{ 4096, 4096, 1, 1 << 19 }) |v| try o.word(v); // dircount, maxcount, one bitmap word: filehandle
    r = try compoundAfterSequence(&server, 3, 4, o.written(), &out);
    try expectOp(&r, .putrootfh, .ok);
    for (0..2) |_| try expectOp(&r, .lookup, .ok);
    try expectOp(&r, .readdir, .ok);
    _ = try r.fixed(8); // cookieverf
    try std.testing.expect(try r.boolean()); // one entry
    _ = try r.hyper();
    try std.testing.expectEqualStrings("IMG_0002.JPG", try r.bytes());
    var only: Attrs.Bitmap = .{};
    only.set(19);
    try std.testing.expectEqual(only, try Attrs.readBitmap(&r));
    var values: Xdr.Reader = .{ .buf = try r.bytes() };
    try std.testing.expectEqualSlices(u8, handle, try values.bytes());
}

test "READDIR lists a name no handle can hold with rdattr_error if asked, and fails if not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Four 250-byte folders, 1004 bytes as a path; "ok" fits in path_max, the 30-byte name does not.
    const level = repeated("a", 250);
    try tmp.dir.createDirPath(io, level ++ "/" ++ level ++ "/" ++ level ++ "/" ++ level);
    var deepest = try tmp.dir.openDir(io, level ++ "/" ++ level ++ "/" ++ level ++ "/" ++ level, .{});
    defer deepest.close(io);
    (try deepest.createFile(io, "ok", .{})).close(io);
    (try deepest.createFile(io, repeated("b", 30), .{})).close(io);

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    testSession(&server, sid, 8);
    const dir = try server.export_dir.handle(Export.Fh.fromPath("/" ++ level ++ "/" ++ level ++ "/" ++ level ++ "/" ++ level).?);

    var out: [4096]u8 = undefined;
    var ops_buf: [512]u8 = undefined;
    for ([_]bool{ true, false }, 1..) |with_rdattr_error, seq| {
        var o: Xdr.Writer = .{ .buf = &ops_buf };
        try o.word(@backingInt(Nfs4.Op.putfh));
        try o.bytes(dir.bytes());
        try o.word(@backingInt(Nfs4.Op.readdir));
        try o.hyper(0);
        try o.fixed(&@as([8]u8, @splat(0)));
        const bits: u32 = (if (with_rdattr_error) @as(u32, 1) << 11 else 0) | 1 << 19 | 1 << 20;
        for ([_]u32{ 4096, 4096, 1, bits }) |v| try o.word(v);
        var r = try compoundAfterSequence(&server, @intCast(seq), 2, o.written(), &out);
        try expectOp(&r, .putfh, .ok);
        if (!with_rdattr_error) {
            // Not NAMETOOLONG, which RFC 8881 §15.2 does not list for READDIR.
            try expectOp(&r, .readdir, .serverfault);
            continue;
        }
        try expectOp(&r, .readdir, .ok);
        _ = try r.fixed(8);
        var seen_ok = false;
        var seen_long = false;
        while (try r.boolean()) {
            _ = try r.hyper();
            const name = try r.bytes();
            const answered = try Attrs.readBitmap(&r);
            var values: Xdr.Reader = .{ .buf = try r.bytes() };
            if (std.mem.eql(u8, name, "ok")) {
                seen_ok = true;
                try std.testing.expect(answered.has(19) and answered.has(20));
                try std.testing.expectEqual(@as(u32, 0), try values.word()); // rdattr_error: NFS4_OK
            } else {
                seen_long = true;
                var only: Attrs.Bitmap = .{};
                only.set(11);
                try std.testing.expectEqual(only, answered);
                try std.testing.expectEqual(@backingInt(Nfs4.Status.nametoolong), try values.word());
            }
        }
        try std.testing.expect(seen_ok and seen_long);
    }
}

test "a second OPEN by the same owner shares the slot and bumps seqid, CLOSE releases it once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, "f", .{})).close(io);
    (try tmp.dir.createFile(io, "g", .{})).close(io);

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    testSession(&server, sid, 8);

    const Run = struct {
        /// PUTROOTFH, OPEN(owner, name); returns the stateid (seqid, other).
        fn open(srv: *Nfs4.Server, clientid: u64, owner: []const u8, name: []const u8) !Nfs4.Server.Stateid {
            var args_buf: [256]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            try a.bytes("open");
            try a.word(Nfs4.minor);
            try a.word(3);
            try a.word(@backingInt(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(srv.clients[0].?.session.?.slots[0].seq +% 1); // the next sequence id on slot 0
            for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
            try a.word(@backingInt(Nfs4.Op.putrootfh));
            try a.word(@backingInt(Nfs4.Op.open));
            try a.word(0); // seqid
            try a.word(0x1); // share_access READ
            try a.word(0); // share_deny
            try a.hyper(clientid);
            try a.bytes(owner);
            try a.word(0); // NOCREATE
            try a.word(0); // CLAIM_NULL
            try a.bytes(name);
            var out_buf: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out_buf };
            _ = try srv.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
            var r: Xdr.Reader = .{ .buf = w.written() };
            try std.testing.expectEqual(0, try r.word());
            _ = try r.bytes();
            try std.testing.expectEqual(3, try r.word());
            try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
            try std.testing.expectEqual(0, try r.word());
            _ = try r.fixed(16 + 5 * 4);
            try std.testing.expectEqual(@backingInt(Nfs4.Op.putrootfh), try r.word());
            try std.testing.expectEqual(0, try r.word());
            try std.testing.expectEqual(@backingInt(Nfs4.Op.open), try r.word());
            try std.testing.expectEqual(0, try r.word());
            return Nfs4.Server.readStateid(&r);
        }

        /// PUTROOTFH, LOOKUP name, CLOSE(stateid); returns CLOSE's status.
        fn close(srv: *Nfs4.Server, name: []const u8, st: Nfs4.Server.Stateid) !u32 {
            var args_buf: [256]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            try a.bytes("close");
            try a.word(Nfs4.minor);
            try a.word(4);
            try a.word(@backingInt(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(srv.clients[0].?.session.?.slots[0].seq +% 1); // the next sequence id on slot 0
            for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
            try a.word(@backingInt(Nfs4.Op.putrootfh));
            try a.word(@backingInt(Nfs4.Op.lookup));
            try a.bytes(name);
            try a.word(@backingInt(Nfs4.Op.close));
            try a.word(0);
            try a.word(st.seqid);
            try a.fixed(&st.other);
            var out_buf: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out_buf };
            _ = try srv.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
            var r: Xdr.Reader = .{ .buf = w.written() };
            return try r.word(); // the compound stops at a failing CLOSE, so its status is CLOSE's
        }
        fn used(srv: *const Nfs4.Server) usize {
            var n: usize = 0;
            for (srv.opens) |o| n += @intFromBool(o != null);
            return n;
        }
    };

    const a1 = try Run.open(&server, 7, "owner-a", "f");
    const a2 = try Run.open(&server, 7, "owner-a", "f");
    try std.testing.expectEqual(1, a1.seqid);
    try std.testing.expectEqual(2, a2.seqid);
    try std.testing.expectEqualSlices(u8, &a1.other, &a2.other);
    try std.testing.expectEqual(1, Run.used(&server));

    // Another owner, another client id, or another file each get their own state.
    const b = try Run.open(&server, 7, "owner-b", "f");
    const c = try Run.open(&server, 8, "owner-a", "f");
    const d = try Run.open(&server, 7, "owner-a", "g");
    for ([_]Nfs4.Server.Stateid{ b, c, d }) |x| {
        try std.testing.expectEqual(1, x.seqid);
        try std.testing.expect(!std.mem.eql(u8, &a1.other, &x.other));
    }
    try std.testing.expectEqual(4, Run.used(&server));

    // One CLOSE releases the shared open; the second finds nothing.
    try std.testing.expectEqual(0, try Run.close(&server, "f", a2));
    try std.testing.expectEqual(3, Run.used(&server));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), try Run.close(&server, "f", a1));
    try std.testing.expectEqual(3, Run.used(&server));
}

test "an open stateid keeps its descriptor: READ sees the file as OPEN did, and CLOSE releases the slot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "old bytes" });

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    testSession(&server, sid, 8);

    var args_buf: [256]u8 = undefined;
    var out_buf: [1024]u8 = undefined;

    // SEQUENCE, PUTROOTFH, OPEN "f" (CLAIM_NULL).
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("open");
    try a.word(Nfs4.minor);
    try a.word(3);
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&sid);
    for ([_]u32{ 1, 0, 0, 0 }) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.open));
    for ([_]u32{ 0, 1, 0 }) |v| try a.word(v); // seqid, ACCESS_READ, deny none
    try a.hyper(7);
    try a.bytes("owner");
    try a.word(0); // OPEN4_NOCREATE
    try a.word(0); // CLAIM_NULL
    try a.bytes("f");
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try r.word());
    _ = try r.bytes();
    _ = try r.word();
    _ = try r.fixed(8 + 16 + 5 * 4 + 8); // SEQUENCE result, PUTROOTFH result
    try std.testing.expectEqual(@backingInt(Nfs4.Op.open), try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try r.word());
    const stateid: [16]u8 = (try r.fixed(16))[0..16].*;
    try std.testing.expect(server.opens[0] != null);

    // The name now belongs to a different file of the same size.
    try tmp.dir.deleteFile(io, "f");
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "new bytes" });

    // SEQUENCE, PUTROOTFH, LOOKUP "f", READ.
    a = .{ .buf = &args_buf };
    try a.bytes("read");
    try a.word(Nfs4.minor);
    try a.word(4);
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&sid);
    for ([_]u32{ 2, 0, 0, 0 }) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.lookup));
    try a.bytes("f");
    try a.word(@backingInt(Nfs4.Op.read));
    try a.fixed(&stateid);
    try a.hyper(0);
    try a.word(100);
    w = .{ .buf = &out_buf };
    // The READ ends the compound, so its bytes are a trailer, not in the reply.
    const trailer = (try server.compound(.{ .xid = 2, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w)).?;
    defer trailer.file.close(io);
    var got: [16]u8 = undefined;
    const n = try trailer.file.readPositionalAll(io, got[0..trailer.count], trailer.offset);
    try std.testing.expectEqualStrings("old bytes", got[0..n]);

    // CLOSE frees the slot (and its descriptor); the stateid is then bad.
    a = .{ .buf = &args_buf };
    try a.bytes("close");
    try a.word(Nfs4.minor);
    try a.word(4);
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&sid);
    for ([_]u32{ 3, 0, 0, 0 }) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.lookup));
    try a.bytes("f");
    try a.word(@backingInt(Nfs4.Op.close));
    try a.word(0);
    try a.fixed(&stateid);
    w = .{ .buf = &out_buf };
    _ = try server.compound(.{ .xid = 3, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
    try std.testing.expect(server.opens[0] == null);
}

fn compoundWithStateid(server: *Nfs4.Server, op: Nfs4.Op, boot: u32, slot: u32, gen: u32) !Nfs4.Status {
    var args_buf: [256]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("sid");
    try a.word(Nfs4.minor);
    try a.word(3);
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&server.clients[0].?.session.?.id);
    try a.word(server.clients[0].?.session.?.slots[0].seq +% 1); // the next sequence id on slot 0
    for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes("/f");
    try a.word(@backingInt(op));
    if (op == .close) try a.word(0); // seqid
    for ([_]u32{ 1, boot, slot, gen }) |v| try a.word(v); // stateid: seqid, then other
    if (op == .read) {
        try a.hyper(0);
        try a.word(16);
    }
    var out_buf: [512]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);
    var r: Xdr.Reader = .{ .buf = w.written() };
    return @fromBackingInt(@intCast(try r.word()));
}

test "a stateid from before a restart is NFS4ERR_STALE_STATEID, one that names nothing now is BAD_STATEID" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789abcdef" });
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 7, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    testSession(&server, sid, 8);

    const fh = Export.Fh.fromPath("/f").?;
    const file = try server.export_dir.openFile(io, fh);
    const slot = server.allocOpen(fh, 1, file, 0, "").?;
    const gen = server.opens[slot].?.gen;
    for ([_]Nfs4.Op{ .read, .close }) |op| {
        // This run's boot, the live slot and generation: ours (the CLOSE below frees it).
        if (op == .read) try std.testing.expectEqual(Nfs4.Status.ok, try compoundWithStateid(&server, op, 7, @intCast(slot), gen));
        // Any other boot word is an earlier run, whatever slot and generation it names.
        try std.testing.expectEqual(Nfs4.Status.stale_stateid, try compoundWithStateid(&server, op, 6, @intCast(slot), gen));
        try std.testing.expectEqual(Nfs4.Status.stale_stateid, try compoundWithStateid(&server, op, 0, 999, 0));
        // This run, but nothing there: wrong generation, slot out of range, slot never opened.
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, op, 7, @intCast(slot), gen + 1));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, op, 7, 999, 0));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, op, 7, @intCast(slot + 1), 0));
    }
    // CLOSE frees the slot once; the same stateid is then BAD, not STALE.
    try std.testing.expectEqual(Nfs4.Status.ok, try compoundWithStateid(&server, .close, 7, @intCast(slot), gen));
    try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, .close, 7, @intCast(slot), gen));
}

test "a CLOSE while a READ still uses the open's file leaves the file to that READ, which closes it and frees the slot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "file bytes" });

    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = .{ .dir = tmp.dir, .name = "." } };
    const fh = try Export.Fh.root.child("f");
    const file = try server.export_dir.openFile(io, fh);
    const slot = server.allocOpen(fh, 1, file, 7, "owner").?;

    // The stateid as OPEN would have sent it.
    var sid_buf: [16]u8 = undefined;
    var sw: Xdr.Writer = .{ .buf = &sid_buf };
    try server.writeStateid(&sw, slot);

    // A READ on another worker has taken its reference and is in pread.
    server.opens[slot].?.readers += 1;

    // CLOSE arrives: it answers ok, but the file stays open for the READ.
    var args_buf: [64]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.word(0); // seqid
    try a.fixed(&sid_buf);
    var r: Xdr.Reader = .{ .buf = a.written() };
    var out_buf: [64]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    try std.testing.expectEqual(Nfs4.Status.ok, try server.close(&r, &w, fh));
    try std.testing.expect(server.opens[slot] != null);
    try std.testing.expect(server.opens[slot].?.closed);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(10, try server.opens[slot].?.file.readPositionalAll(io, &buf, 0));

    // The stateid is already gone for everyone else, and a new OPEN of the same file by the same owner does not join the closed one.
    const stateid: Nfs4.Server.Stateid = .{ .seqid = 1, .other = sid_buf[4..16].* };
    try std.testing.expectError(error.Bad, server.lookupOpen(stateid, fh));
    try std.testing.expectEqual(null, server.findOpen(fh, 7, "owner"));

    // The READ finishes: the last reader out closes the file and frees the slot.
    server.releaseOpen(slot);
    try std.testing.expectEqual(null, server.opens[slot]);
}

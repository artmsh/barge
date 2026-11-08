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
        if (try r.word() != @intFromEnum(MsgType.call)) return error.BadCall;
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
        const flavor: AuthFlavor = @enumFromInt(try r.word());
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
        try w.word(@intFromEnum(MsgType.reply));
        try w.word(@intFromEnum(ReplyStat.accepted));
        try w.word(@intFromEnum(AuthFlavor.none));
        try w.word(0);
        try w.word(@intFromEnum(stat));
    }

    fn denied(w: *Xdr.Writer, xid: u32, stat: RejectStat) Xdr.Error!void {
        try w.word(xid);
        try w.word(@intFromEnum(MsgType.reply));
        try w.word(@intFromEnum(ReplyStat.denied));
        try w.word(@intFromEnum(stat));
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
        // NFSv4.2 (RFC 7862 §15): barge implements copy; the rest are named
        // so a minor-version-2 compound gets NFS4ERR_NOTSUPP, not OP_ILLEGAL.
        allocate = 59,
        copy = 60,
        copy_notify = 61,
        deallocate = 62,
        io_advise = 63,
        layouterror = 64,
        layoutstats = 65,
        offload_cancel = 66,
        offload_status = 67,
        read_plus = 68,
        seek = 69,
        write_same = 70,
        clone = 71,
        illegal = 10044,
        _,
    };
    const Status = enum(u32) {
        ok = 0,
        noent = 2,
        access = 13,
        exist = 17,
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
        grace = 10013,
        share_denied = 10015,
        resource = 10018,
        nofilehandle = 10020,
        minor_vers_mismatch = 10021,
        stale_clientid = 10022,
        old_stateid = 10024,
        bad_stateid = 10025,
        openmode = 10038,
        symlink = 10029,
        restorefh = 10030,
        no_grace = 10033,
        reclaim_bad = 10034,
        reclaim_conflict = 10035,
        badxdr = 10036,
        op_illegal = 10044,
        badsession = 10052,
        badslot = 10053,
        complete_already = 10054,
        seq_misordered = 10063,
        sequence_pos = 10064,
        rep_too_big = 10066,
        rep_too_big_to_cache = 10067,
        retry_uncached_rep = 10068,
        op_not_in_session = 10071,
        too_many_ops = 10070,
        clientid_busy = 10074,
        seq_false_retry = 10076,
        wrong_type = 10083,
    };

    const exchgid_flag_use_non_pnfs: u32 = 0x0001_0000;
    const create_session_flag_conn_back_chan: u32 = 0x0000_0002;
    /// The callback program's version, and the two callback operations barge sends (§20).
    const cb_version = 1;
    const cb_recall: u32 = 4;
    const cb_sequence: u32 = 11;
    /// Delegations need the kernel to say when someone opens a file for
    /// writing, and only Linux has the lease that does (fcntl F_SETLEASE).
    const delegations = builtin.os.tag == .linux;
    /// The signal the kernel sends when it breaks one of barge's leases: a
    /// real-time one, because those queue, one per broken lease, where two
    /// SIGIOs would merge into one; and Io.Threaded already uses SIGIO itself.
    const lease_signal = 34; // SIGRTMIN + 2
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

    /// The data of a READ that the connection sends after the reply, straight
    /// from the file to the socket, instead of through the reply buffer.
    const Trailer = struct {
        file: Io.File,
        offset: u64,
        count: u32,
        /// The slot the READ ran on, so a reply that cannot be finished can be
        /// taken back (Part 5, exercise 2).
        slot: ?u32 = null,
        session: [16]u8 = undefined,
    };

    /// What this server will grant on a fore channel, whatever is asked.
    const Limits = struct {
        max_request: u32 = (1 << 20) + 4096,
        max_response: u32 = (1 << 20) + 4096,
        max_cached: u32 = reply_cache_bytes,
        /// vNFS packs up to 256 operations into one compound (Chen et al., FAST '17, §4).
        max_ops: u32 = 256,
        slots: u32 = 64,
        /// The lease_time attribute, and how long a client may be silent
        /// before its record, session and opens are released (§8.3).
        lease: u32 = 90,
    };

    const Server = struct {
        limits: Limits = .{},
        boot: u64,
        io: Io,
        export_dir: Export,
        /// Writes (OPEN with create, WRITE, COPY) are refused unless this is on,
        /// set by the last positional argument. Default off: barge is a
        /// read-only server until a run asks for writes.
        writable: bool = false,
        next_clientid: u64 = 1,
        clients: [max_clients]?Client = @splat(null),
        opens: [max_opens]?Open = @splat(null),
        delegs: [max_delegs]?Deleg = @splat(null),
        next_gen: u32 = 1,
        next_cb_xid: u32 = 0x6200_0000,
        /// The inotify instance that watches every delegated inode.
        notify: i32 = -1,
        mutex: Io.Mutex = .init,
        /// The grace period (§8.4.2.1): until this second on the monotonic
        /// clock, clients may reclaim what the last instance gave them.
        grace_end: i64 = 0,
        /// barge.deny was there at the start: the last instance may have held
        /// an open that denied reads, and every new open waits out the grace
        /// period. Whether barge.deny is there now.
        deny_grace: bool = false,
        deny_recorded: bool = false,
        /// §8.4.3's records: how many clients the last instance recorded,
        /// and how many of them have sent RECLAIM_COMPLETE since this start.
        /// When the second count reaches the first, the grace period is over.
        reclaimers: u32 = 0,
        completed: u32 = 0,
        /// The records of the clients that did not finish are removed once,
        /// when the grace period ends.
        purged: bool = false,

        /// One client the server knows: the owner it named in EXCHANGE_ID,
        /// the client id it was given, the sequence number its next
        /// CREATE_SESSION must carry, its session, if it has made one, and
        /// when it last renewed its lease.
        const Client = struct {
            verifier: [8]u8,
            owner: [max_owner]u8,
            owner_len: u8,
            clientid: u64,
            create_seq: u32,
            session: ?Session = null,
            renewed: i64,
            /// The client has sent its global RECLAIM_COMPLETE (§18.51.3): no
            /// more reclaims from it, and only now may it open anything new.
            reclaimed: bool = false,
            /// The last instance recorded this owner, so it may reclaim what
            /// it held from it.
            recorded: bool = false,
            /// The CREATE_SESSION reply cache of §18.36.4, one slot, as the bytes
            /// of the operation's result that went out for sequence
            /// `create_seq - 1`. Empty until the first success, and it outlives
            /// the session: DESTROY_SESSION discards the session's reply cache
            /// (§18.37.3), not this one. (Part 6, exercise 1)
            create_reply: [create_reply_max]u8 = undefined,
            create_reply_len: u8 = 0,
            /// The lease ran out and nothing was released: the record, the
            /// session, the opens and the delegations are kept until a ninth
            /// EXCHANGE_ID needs the record or `courtesy_leases` leases have
            /// passed (§8.4.3). (Part 7, exercise 1)
            courtesy: bool = false,

            fn ownedBy(c: *const Client, owner: []const u8) bool {
                return std.mem.eql(u8, c.owner[0..c.owner_len], owner);
            }
        };
        const max_clients = 8;
        const max_records = 64;
        /// op + status + sessionid + sequenceid + flags + two channel attribute blocks of up to eight words
        const create_reply_max = 4 + 4 + 16 + 4 + 4 + 2 * 32;
        /// How many leases of silence a courtesy client keeps its state for.
        const courtesy_leases = 10;
        const max_owner = 128;

        /// One session: its id, the client it belongs to, what CREATE_SESSION
        /// granted it, the flags and back channel it answered with, kept for
        /// a retry, and its slots.
        const Session = struct {
            id: [16]u8,
            clientid: u64,
            granted: ChannelAttrs,
            csr_flags: u32,
            back_attrs: ChannelAttrs,
            slots: [max_slots]Slot = @splat(.{}),
            back: Backchannel = .{},
        };

        /// The connection the client offered for callbacks (§2.10.3.1), the
        /// program to call there, and the one slot barge uses on it: its
        /// sequence id and whether a callback is out on it now.
        const Backchannel = struct {
            conn: ?*Connection = null,
            program: u32 = 0,
            seq: u32 = 0,
            busy: bool = false,
        };

        /// One slot of the session's reply cache: the last sequence id seen on
        /// it, whether that request is still running, and its reply. The reply
        /// may be the cache size plus the 8-byte result of the operation that
        /// did not fit (§2.10.6.4).
        const Slot = struct {
            seq: u32 = 0,
            /// Hash of the arguments of the request that owns `seq`: a retry
            /// must match it (§2.10.6.1.3.1). Part 4, exercise 1.
            hash: u64 = 0,
            state: enum { idle, busy, done } = .idle,
            len: u32 = 0,
            reply: [reply_cache_bytes + 8]u8 = undefined,
        };
        const max_slots = 64;

        /// One OPEN the server has granted and not yet seen CLOSEd: what it
        /// denies others (§9.7), the client whose session made it and the
        /// open-owner it named, and its stateid's seqid, which an upgrade
        /// (§9.9) moves on.
        const Open = struct {
            fh: Export.Fh,
            gen: u32,
            access: u32,
            deny: u32,
            clientid: u64,
            owner: [max_owner]u8,
            owner_len: u8,
            seqid: u32 = 1,
        };
        const deny_read: u32 = 1; // OPEN4_SHARE_DENY_READ
        const max_opens = 64;

        /// One read delegation: the file, the client holding it, the
        /// descriptor that carries barge's kernel lease on the file, and where
        /// the recall has got to. Its stateids count from max_opens, so one
        /// lookup tells an open's stateid from a delegation's.
        const Deleg = struct {
            fh: Export.Fh,
            gen: u32,
            clientid: u64,
            file: Io.File,
            state: enum { held, breaking, recalled } = .held,
            since: i64 = 0,
            /// The inotify watch on the file's inode, shared with every other
            /// delegation on the same inode, and the inode's change time when
            /// the delegation was granted.
            watch: i32 = -1,
            ctime: Export.Stat.Time = .{ .sec = 0, .nsec = 0 },
            /// What started the recall, for the DELEGRETURN log line.
            why: []const u8 = "",
        };
        const max_delegs = 64;

        /// What a compound carries from its SEQUENCE to its end: the slot it
        /// runs on, whether the client asked for the whole reply to be kept,
        /// and where in the reply the SEQUENCE result ends.
        const Sequenced = struct {
            body_at: usize,
            count_at: usize,
            conn: *Connection,
            sessionid: [16]u8 = undefined,
            clientid: u64 = 0,
            slot: ?u32 = null,
            cachethis: bool = false,
            replayed: bool = false,
            seq_end: usize = 0,
            second_op: ?Op = null,
            last_op: bool = false,
            trailer: ?Trailer = null,
            /// §16.2.3.1.2: the stateid the last operation returned, which a
            /// later one in the same compound may name with the special value
            /// (seqid 1, other all zeros), and the copy SAVEFH keeps of it.
            current_sid: ?Stateid = null,
            saved_sid: ?Stateid = null,
            /// The compound's minor version, 1 or 2. The 4.2 operations run
            /// only when it is 2; under 1 each is NFS4ERR_OP_ILLEGAL, as nfsd's
            /// decoder rejects an opnum past LAST_NFS41_OP (58).
            minor: u32 = 1,
        };
        /// The special stateid that means "the current one" (§8.2.3).
        fn isCurrent(sid: Stateid) bool {
            return sid.seqid == 1 and std.mem.allEqual(u8, &sid.other, 0);
        }
        /// The stateid an operation was given, with the special value replaced by
        /// the current stateid; null when the compound has none to put there.
        fn resolve(sid: Stateid, seq: *const Sequenced) ?Stateid {
            return if (isCurrent(sid)) seq.current_sid else sid;
        }

        fn compound(s: *Server, call: Rpc.Call, w: *Xdr.Writer, conn: *Connection) !?Trailer {
            var r: Xdr.Reader = .{ .buf = call.args };
            const tag = try r.bytes();
            const minorversion = try r.word();
            const nops = try r.word();
            log("COMPOUND \"{s}\" minor {d}, {d} op{s}", .{ tag, minorversion, nops, if (nops == 1) "" else "s" });

            const status_at = try w.hole();
            try w.bytes(tag);
            const count_at = try w.hole();

            if (minorversion != 1 and minorversion != 2) {
                // barge serves NFSv4.1 and, from this part, NFSv4.2 (RFC 7862
                // §1.2: 4.2 is a superset of 4.1). nfsd serves 0, 1 and 2.
                w.patch(status_at, @intFromEnum(Status.minor_vers_mismatch));
                return null;
            }

            var seq: Sequenced = .{ .body_at = status_at, .count_at = count_at, .conn = conn, .minor = minorversion };
            errdefer if (seq.slot) |slot| s.forgetSlot(seq.sessionid, slot);
            var done: u32 = 0;
            var status: Status = .ok;
            var current: ?Export.Fh = null;
            var saved: ?Export.Fh = null;
            while (done < nops and status == .ok) : (done += 1) {
                const op: Op = @enumFromInt(try r.word());
                if (done == 0 and !startsCompound(op)) {
                    try w.word(@intFromEnum(op));
                    status = .op_not_in_session;
                    try w.word(@intFromEnum(status));
                    log("  {t} first, without a SEQUENCE -> {t}", .{ op, status });
                    done += 1;
                    break;
                }
                if (done == 1) seq.second_op = op;
                const op_at = w.pos;
                seq.last_op = done + 1 == nops;
                status = (if (op == .sequence) s.sequenceOp(&r, w, &seq, done, nops) else s.operation(op, &r, w, &current, &saved, &seq)) catch |err| switch (err) {
                    error.NoSpace => blk: {
                        // §2.10.6.4: the reply has outgrown ca_maxresponsesize at this operation
                        w.pos = op_at;
                        const st: Status = if (seq.cachethis) .rep_too_big_to_cache else .rep_too_big;
                        log("  {t} reply would not fit the {d}-byte response -> {t}", .{ op, s.limits.max_response, st });
                        break :blk try result(w, op, st);
                    },
                    else => return err,
                };
                if (seq.replayed) return null;
                if (seq.cachethis and w.pos - seq.body_at > reply_cache_bytes) {
                    // §2.10.6.4: a reply the client asked to have cached has to fit the cache.
                    w.pos = op_at;
                    status = try result(w, op, .rep_too_big_to_cache);
                    log("  {t} reply would not fit the {d}-byte cache -> {t}", .{ op, reply_cache_bytes, status });
                }
            }
            w.patch(status_at, @intFromEnum(status));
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

        /// The operations that change the client, session or open state run
        /// one at a time; the rest only read the export, and run together.
        fn changesState(op: Op) bool {
            return switch (op) {
                .exchange_id, .create_session, .destroy_session, .destroy_clientid, .open, .close, .delegreturn => true,
                else => false,
            };
        }

        fn operation(s: *Server, op: Op, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, saved: *?Export.Fh, seq: *Sequenced) !Status {
            const guarded = changesState(op);
            if (guarded) s.hold();
            defer if (guarded) s.release();
            const num = @intFromEnum(op);
            if (num >= 59 and num <= 71 and seq.minor < 2) {
                // an NFSv4.2 operation in a minor-version-1 compound
                log("  {t} is a minor-version-2 operation under minor version 1 -> op_illegal", .{op});
                return result(w, .illegal, .op_illegal);
            }
            switch (op) {
                .write => return s.writeOp(r, w, current.*, seq),
                .commit => return s.commitOp(r, w, current.*),
                .copy => return s.copyOp(r, w, current.*, saved.*, seq),
                .exchange_id => return s.exchangeId(r, w),
                .create_session => return s.createSession(r, w, seq.conn),
                .savefh => {
                    const fh = current.* orelse return result(w, op, .nofilehandle);
                    saved.* = fh;
                    seq.saved_sid = seq.current_sid; // §18.28.3: the stateid is saved with the filehandle
                    log("  SAVEFH \"{s}\"", .{fh.label()});
                    return result(w, op, .ok);
                },
                .restorefh => {
                    const fh = saved.* orelse return result(w, op, .restorefh);
                    current.* = fh;
                    if (seq.saved_sid) |sid| seq.current_sid = sid; // and restored with it, when one was saved
                    log("  RESTOREFH \"{s}\"", .{fh.label()});
                    return result(w, op, .ok);
                },
                .open => return s.open(r, w, current, seq),
                .close => return s.close(r, w, current.*, seq),
                .delegreturn => return s.delegreturn(r, w, current.*, seq),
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
                        log("  READLINK \"{s}\" -> {t}", .{ fh.label(), err });
                        return result(w, op, switch (err) {
                            error.NameTooLong => .nametoolong,
                            error.NoEnt => .noent,
                            error.Access => .access,
                            error.Stale => .stale,
                            error.Inval => .wrong_type, // replaced between the stat and now
                            error.Io => .serverfault,
                        });
                    };
                    // The text is the client's to interpret (§18.24.4): the server never follows it.
                    log("  READLINK \"{s}\" -> \"{s}\"", .{ fh.label(), target });
                    _ = try result(w, op, .ok);
                    try w.bytes(target);
                    return .ok;
                },
                .putrootfh => {
                    current.* = s.export_dir.root;
                    seq.current_sid = null;
                    log("  PUTROOTFH", .{});
                    return result(w, op, .ok);
                },
                .putfh => {
                    const raw = try r.bytes();
                    var fh = s.export_dir.decode(raw) catch |err| switch (err) {
                        error.BadHandle => {
                            log("  PUTFH {d} bytes -> badhandle", .{raw.len});
                            return result(w, op, .badhandle);
                        },
                        // what nfsd's sign_fh answers for a tag that does not match
                        error.Forged => {
                            log("  PUTFH {d} bytes, a tag barge did not write -> stale", .{raw.len});
                            return result(w, op, .stale);
                        },
                    };
                    // an inode that is gone, or has no name left, is dead:
                    // NFS4ERR_STALE, and the client looks the name up again
                    _ = s.export_dir.find(&fh) catch |err| {
                        log("  PUTFH {x} -> stale ({t})", .{ fh.wire()[0 .. fh.len - Export.Fh.tag_len], err });
                        return result(w, op, .stale);
                    };
                    log("  PUTFH \"{s}\"", .{fh.label()});
                    current.* = fh;
                    seq.current_sid = null;
                    return result(w, op, .ok);
                },
                .getfh => {
                    const fh = current.* orelse return result(w, op, .nofilehandle);
                    _ = try result(w, op, .ok);
                    try w.bytes(fh.wire());
                    return .ok;
                },
                .lookup => {
                    const name = try r.bytes();
                    const dir = current.* orelse return result(w, op, .nofilehandle);
                    if (name.len == 0) return result(w, op, .inval);
                    const dst = s.export_dir.stat(s.io, dir) catch return result(w, op, .noent);
                    switch (dst.kind) {
                        .directory => {},
                        .symlink => return result(w, op, .symlink),
                        else => return result(w, op, .notdir),
                    }
                    const child = s.export_dir.child(dir, name) catch |err| {
                        const st: Status = switch (err) {
                            error.NameTooLong => .nametoolong,
                            error.NotDir => .notdir,
                            error.Stale => .stale,
                            error.HandleTooBig => .serverfault,
                            else => .noent,
                        };
                        log("  LOOKUP \"{s}\" -> {t} ({t})", .{ name, st, err });
                        return result(w, op, st);
                    };
                    log("  LOOKUP \"{s}\" -> \"{s}\"", .{ name, child.label() });
                    current.* = child;
                    seq.current_sid = null;
                    return result(w, op, .ok);
                },
                .lookupp => {
                    const fh = current.* orelse return result(w, op, .nofilehandle);
                    const parent = s.export_dir.parent(fh) catch |err| {
                        log("  LOOKUPP from \"{s}\" -> {t}", .{ fh.label(), err });
                        return result(w, op, if (err == error.NotDir) .notdir else if (err == error.Stale) .stale else .noent);
                    } orelse {
                        log("  LOOKUPP at the root -> noent", .{});
                        return result(w, op, .noent);
                    };
                    log("  LOOKUPP -> \"{s}\"", .{parent.label()});
                    current.* = parent;
                    seq.current_sid = null;
                    return result(w, op, .ok);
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
                    try w.word(@intFromEnum(Rpc.AuthFlavor.sys));
                    current.* = null; // consumed on success, per the spec
                    return .ok;
                },
                .reclaim_complete => {
                    const one_fs = try r.boolean();
                    if (one_fs) {
                        // a file system that migrated here; barge's one never moves (§18.51.3)
                        log("  RECLAIM_COMPLETE one_fs=true, ignored", .{});
                        return result(w, op, .ok);
                    }
                    const client = s.findClient(seq.clientid) orelse return result(w, op, .stale_clientid);
                    if (client.reclaimed) {
                        log("  RECLAIM_COMPLETE again from clientid {x} -> complete_already", .{seq.clientid});
                        return result(w, op, .complete_already);
                    }
                    client.reclaimed = true;
                    log("  RECLAIM_COMPLETE from clientid {x}: its reclaims are over", .{seq.clientid});
                    s.writeRecord(client.owner[0..client.owner_len]) catch |err| {
                        log("  RECLAIM_COMPLETE from clientid {x}: record not written ({t}) -> serverfault", .{ seq.clientid, err });
                        return result(w, op, .serverfault);
                    };
                    if (client.recorded and s.inGrace()) {
                        s.completed += 1;
                        if (s.completed >= s.reclaimers) {
                            log("  all {d} of the last instance's clients have finished reclaiming: the grace period ends {d} s early", .{ s.reclaimers, s.grace_end - s.now() });
                            s.grace_end = s.now();
                            s.purged = true; // nothing to remove: every record is a client that finished
                        }
                    }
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
                            const opens = for (s.opens) |o| {
                                if (o) |held| if (held.clientid == id) break true;
                            } else false;
                            if (opens) {
                                // §18.50.3 again: nor is one with an open it has not closed
                                log("  DESTROY_CLIENTID {x} with opens -> clientid_busy", .{id});
                                return result(w, op, .clientid_busy);
                            }
                            const delegs = for (s.delegs) |d| {
                                if (d) |held| if (held.clientid == id) break true;
                            } else false;
                            if (delegs) {
                                // and §18.50.3 names delegations too: the client returns them first
                                log("  DESTROY_CLIENTID {x} with delegations -> clientid_busy", .{id});
                                return result(w, op, .clientid_busy);
                            }
                            log("  DESTROY_CLIENTID {x}", .{id});
                            s.removeRecord(c.owner[0..c.owner_len], "DESTROY_CLIENTID");
                            entry.* = null;
                            return result(w, op, .ok);
                        };
                    }
                    log("  DESTROY_CLIENTID {x}, unknown -> stale_clientid", .{id});
                    return result(w, op, .stale_clientid);
                },
                _ => {
                    log("  op {d} is not an NFSv4.1 operation -> op_illegal", .{@intFromEnum(op)});
                    return result(w, .illegal, .op_illegal);
                },
                else => {
                    log("  {t} -> notsupp, compound stops here", .{op});
                    return result(w, op, .notsupp);
                },
            }
        }

        fn result(w: *Xdr.Writer, op: Op, status: Status) !Status {
            try w.word(@intFromEnum(op));
            try w.word(@intFromEnum(status));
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

        /// The client whose session has this id, if any.
        fn findSession(s: *Server, sessionid: []const u8) ?*Client {
            for (&s.clients) |*entry| {
                if (entry.*) |*c| if (c.session) |*session| if (std.mem.eql(u8, &session.id, sessionid)) return c;
            }
            return null;
        }

        /// §9.7's test against every open on the file, the client's own
        /// included, and another client's delegation counting as a read. On a
        /// read-only export every access is a read, so only DENY_READ refuses.
        fn shareConflict(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64) bool {
            for (s.opens) |entry| {
                const o = entry orelse continue;
                if (!o.fh.eql(&fh)) continue;
                if (access & o.deny != 0 or deny & o.access & 0x3 != 0) return true;
            }
            for (s.delegs) |entry| {
                const d = entry orelse continue;
                if (d.fh.eql(&fh) and d.clientid != clientid and deny & deny_read != 0) return true;
            }
            return false;
        }

        /// A delegation the client reclaims. barge kept nothing of the file as
        /// it was when the last instance granted it, and a client holding a
        /// delegation trusts its cache, so every one is granted recalled
        /// (§10.2.1): the client returns it and opens again. The sweep revokes
        /// one that is not returned within a lease.
        fn grantRecalled(s: *Server, fh: Export.Fh, seq: *Sequenced) ?usize {
            if (!delegations) return null;
            const i = for (s.delegs, 0..) |entry, i| {
                if (entry == null) break i;
            } else return null;
            const file = s.export_dir.openFile(s.io, fh) catch return null;
            s.delegs[i] = .{ .fh = fh, .gen = s.next_gen, .clientid = seq.clientid, .file = file, .state = .recalled, .since = s.millis(), .why = "it was reclaimed" };
            s.next_gen += 1;
            log("  OPEN \"{s}\": delegation {d} reclaimed, granted recalled", .{ fh.label(), i });
            return i;
        }

        /// barge.deny, beside barge.key, is §8.4.2.1's "summary information
        /// on whether ... share reservations specifying deny modes" exist. It
        /// is written, and synced with its directory, before the first open
        /// that denies reads is granted, and holds the lease, which the next
        /// instance's grace period has to be at least as long as.
        fn recordDeny(s: *Server) !void {
            if (s.deny_recorded) return;
            var buf: [16]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "{d}\n", .{s.limits.lease});
            const file = try Io.Dir.cwd().createFile(s.io, "barge.deny", .{});
            defer file.close(s.io);
            try file.writePositionalAll(s.io, text, 0);
            try file.sync(s.io);
            const dir = try Io.Dir.cwd().openDir(s.io, ".", .{});
            defer dir.close(s.io);
            _ = std.posix.system.fsync(dir.handle);
            s.deny_recorded = true;
            log("  barge.deny written: an open denies reads", .{});
        }

        /// The laundromat removes barge.deny once the grace period is over and
        /// no open denies reads. Called under the lock.
        fn sweepDeny(s: *Server) void {
            if (!s.deny_recorded or s.inGrace()) return;
            for (s.opens) |entry| if (entry) |o| if (o.deny & deny_read != 0) return;
            Io.Dir.cwd().deleteFile(s.io, "barge.deny") catch |err| return log("barge.deny not removed: {t}", .{err});
            s.deny_recorded = false;
            log("barge.deny removed: the grace period is over and no open denies reads", .{});
        }

        const records_dir = "barge.clients";

        /// A record's name: the owner's MD5 in hex, as nfsd names the
        /// directories under /var/lib/nfs/v4recovery, so that a 128-byte
        /// owner fits a file name.
        fn recordName(owner: []const u8) [32]u8 {
            var digest: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(owner, &digest, .{});
            return std.fmt.bytesToHex(digest, .lower);
        }

        fn recordPath(buf: *[records_dir.len + 33]u8, owner: []const u8) []const u8 {
            return std.fmt.bufPrint(buf, records_dir ++ "/{s}", .{recordName(owner)}) catch unreachable;
        }

        fn hasRecord(s: *Server, owner: []const u8) bool {
            var buf: [records_dir.len + 33]u8 = undefined;
            Io.Dir.cwd().access(s.io, recordPath(&buf, owner), .{}) catch return false;
            return true;
        }

        /// §8.4.3's record, written when the client sends RECLAIM_COMPLETE,
        /// as nfsd writes its: from here on, the next instance lets this
        /// owner reclaim. The file holds the owner, for whoever lists the
        /// directory; the name is what barge looks up.
        fn writeRecord(s: *Server, owner: []const u8) !void {
            var buf: [records_dir.len + 33]u8 = undefined;
            const path = recordPath(&buf, owner);
            const file = try Io.Dir.cwd().createFile(s.io, path, .{});
            defer file.close(s.io);
            try file.writePositionalAll(s.io, owner, 0);
            try file.sync(s.io);
            try s.syncRecords();
            log("  record {s} written", .{path[records_dir.len + 1 ..]});
        }

        fn removeRecord(s: *Server, owner: []const u8, why: []const u8) void {
            var buf: [records_dir.len + 33]u8 = undefined;
            const path = recordPath(&buf, owner);
            Io.Dir.cwd().deleteFile(s.io, path) catch |err| switch (err) {
                error.FileNotFound => return,
                else => return log("record {s} not removed: {t}", .{ path, err }),
            };
            s.syncRecords() catch {};
            log("  record {s} removed: {s}", .{ path[records_dir.len + 1 ..], why });
        }

        /// The directory entry is what the next instance finds, so the
        /// directory is synced after every record written or removed.
        fn syncRecords(s: *Server) !void {
            const dir = try Io.Dir.cwd().openDir(s.io, records_dir, .{});
            defer dir.close(s.io);
            _ = std.posix.system.fsync(dir.handle);
        }

        /// Once the grace period is over, the record of every client that has
        /// not sent RECLAIM_COMPLETE since this start goes: what it held, a
        /// client may have been granted since, and that is §8.4.3's second
        /// edge condition. Runs once, in the laundromat, under the lock. The
        /// names are read before anything is removed, as nfsd reads them.
        fn purgeRecords(s: *Server) void {
            if (s.purged or s.inGrace()) return;
            s.purged = true;
            var dir = Io.Dir.cwd().openDir(s.io, records_dir, .{ .iterate = true }) catch |err| return log("records not listed: {t}", .{err});
            defer dir.close(s.io);
            var names: [max_records][32]u8 = undefined;
            var n: usize = 0;
            var it = dir.iterate();
            while (it.next(s.io) catch null) |entry| {
                if (entry.name.len != 32 or n == max_records) continue;
                names[n] = entry.name[0..32].*;
                n += 1;
            }
            var removed: u32 = 0;
            for (names[0..n]) |name| {
                const finished = for (&s.clients) |*entry| {
                    if (entry.*) |*c| if (c.reclaimed and std.mem.eql(u8, &recordName(c.owner[0..c.owner_len]), &name)) break true;
                } else false;
                if (finished) continue;
                dir.deleteFile(s.io, &name) catch continue;
                removed += 1;
            }
            if (removed > 0) s.syncRecords() catch {};
            log("grace period over: {d} of the last instance's {d} client(s) did not finish reclaiming, their records removed", .{ removed, s.reclaimers });
        }

        /// Seconds on the monotonic clock; what leases are measured against.
        fn now(s: *Server) i64 {
            return Io.Clock.Timestamp.now(s.io, .awake).raw.toSeconds();
        }

        fn inGrace(s: *Server) bool {
            return s.now() < s.grace_end;
        }

        /// Release the open slots a client holds. Returns how many.
        fn dropOpens(s: *Server, clientid: u64) u32 {
            var n: u32 = 0;
            for (&s.opens) |*o| {
                if (o.*) |held| if (held.clientid == clientid) {
                    o.* = null;
                    n += 1;
                };
            }
            return n;
        }

        fn countOpens(s: *Server, clientid: u64) u32 {
            var n: u32 = 0;
            for (s.opens) |o| {
                if (o) |held| n += @intFromBool(held.clientid == clientid);
            }
            return n;
        }

        /// Free record `i` with everything it holds: opens, delegations, and
        /// the record on disk. Called under the lock.
        fn releaseClient(s: *Server, i: usize, why: []const u8, idle: i64) void {
            const c = &s.clients[i].?;
            const opens = s.dropOpens(c.clientid);
            log("courtesy clientid {x} (record {d}) released {s} after {d} s idle: {d} open(s) released, session {s}", .{ c.clientid, i, why, idle, opens, if (c.session != null) "dropped" else "none" });
            s.dropDelegs(c.clientid, why);
            s.removeRecord(c.owner[0..c.owner_len], why);
            s.clients[i] = null;
        }

        /// §8.3, §18.46.3: a successful SEQUENCE renews the lease. A courtesy
        /// client had nothing revoked, so §8.3's "the server MAY renew the
        /// lease" is taken: it is a client that was only quiet, and it leaves
        /// the courtesy state with its opens, delegations, session and slots
        /// intact.
        fn renew(s: *Server, c: *Client) void {
            const t = s.now();
            if (c.courtesy) {
                const i = (@intFromPtr(c) - @intFromPtr(&s.clients)) / @sizeOf(?Client);
                log("courtesy clientid {x} (record {d}) renewed by SEQUENCE after {d} s idle: {d} open(s) kept, session {s}", .{ c.clientid, i, t - c.renewed, s.countOpens(c.clientid), if (c.session != null) "kept" else "none" });
                c.courtesy = false;
            }
            c.renewed = t;
        }

        /// §8.4.3: a client whose lease has run out may have everything it
        /// held released, or kept "for a considerable period" while nothing
        /// conflicts. barge keeps it: the first sweep after the lease marks
        /// the client courtesy, and only `courtesy_leases` leases of silence
        /// release it (a ninth EXCHANGE_ID can release one sooner, see
        /// `freeRecord`). A delegation a courtesy client holds is recalled
        /// like any other when a conflict comes, and revoked when the recall
        /// goes unanswered for a lease (§10.4.5). Returns how many records
        /// went. Called under the lock.
        fn expire(s: *Server) u32 {
            const t = s.now();
            var freed: u32 = 0;
            for (&s.clients, 0..) |*entry, i| {
                const c = &(entry.* orelse continue);
                const idle = t - c.renewed;
                if (idle <= s.limits.lease) continue;
                if (idle > @as(i64, courtesy_leases) * s.limits.lease) {
                    s.releaseClient(i, "by the laundromat", idle);
                    freed += 1;
                } else if (!c.courtesy) {
                    c.courtesy = true;
                    log("lease of clientid {x} (record {d}) expired after {d} s idle: courtesy, {d} open(s) kept, session {s}", .{ c.clientid, i, idle, s.countOpens(c.clientid), if (c.session != null) "kept" else "none" });
                }
            }
            return freed;
        }

        /// A record for a new owner. When all are taken, the courtesy clients
        /// (those whose lease has run out) give one up: the one holding the
        /// fewest opens, the longest idle among those. Null if every record
        /// belongs to a client with a live lease. Called under the lock.
        fn freeRecord(s: *Server) ?*?Client {
            const t = s.now();
            var best: ?usize = null;
            var best_opens: u32 = 0;
            var best_idle: i64 = 0;
            for (&s.clients, 0..) |*entry, i| {
                const c = entry.* orelse return entry; // a free record
                const idle = t - c.renewed;
                if (!c.courtesy and idle <= s.limits.lease) continue;
                const opens = s.countOpens(c.clientid);
                if (best == null or opens < best_opens or (opens == best_opens and idle > best_idle)) {
                    best = i;
                    best_opens = opens;
                    best_idle = idle;
                }
            }
            const i = best orelse return null;
            s.releaseClient(i, "for a new EXCHANGE_ID", best_idle);
            return &s.clients[i];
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
                const free = s.freeRecord() orelse {
                    log("    all {d} client records in use, none of them courtesy -> resource", .{max_clients});
                    return result(w, .exchange_id, .resource);
                };
                free.* = .{ .verifier = @splat(0), .owner = undefined, .owner_len = @intCast(ownerid.len), .clientid = 0, .create_seq = 1, .renewed = s.now() };
                const record = &free.*.?;
                @memcpy(record.owner[0..ownerid.len], ownerid);
                break :blk record;
            };
            if (std.mem.eql(u8, &client.verifier, verifier)) {
                // §18.35.4 case 2: the same client asking again gets the same answer
                log("    known owner, same verifier -> clientid {x} again", .{client.clientid});
            } else {
                // §18.35.4 case 5, or the new record above: a fresh client id, and whatever
                // session the owner had is gone with the instance that made it; so are its
                // opens, whose client id no session will carry again
                var released: u32 = 0;
                for (&s.opens) |*o| {
                    if (o.*) |held| if (held.clientid == client.clientid) {
                        o.* = null;
                        released += 1;
                    };
                }
                if (released > 0) log("    the old clientid {x}'s {d} open(s) released", .{ client.clientid, released });
                @memcpy(&client.verifier, verifier);
                if (client.clientid != 0) s.dropDelegs(client.clientid, "client rebooted");
                client.clientid = (s.boot << 32) | s.next_clientid;
                s.next_clientid += 1;
                client.create_seq = 1;
                client.create_reply_len = 0; // §18.36.4: the slot starts over, with no result to replay
                client.session = null;
                client.renewed = s.now();
                client.courtesy = false;
                client.reclaimed = false;
                client.recorded = s.hasRecord(client.owner[0..client.owner_len]);
                if (client.recorded) log("    the last instance recorded this owner: it may reclaim", .{});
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
        fn createSession(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, conn: *Connection) !Status {
            const clientid = try r.hyper();
            const seq = try r.word();
            const flags = try r.word();
            const fore = try ChannelAttrs.read(r);
            const back = try ChannelAttrs.read(r);
            const cb_program = try r.word();
            const n_sec = try r.word();
            var i: u32 = 0;
            while (i < n_sec) : (i += 1) {
                const flavor: Rpc.AuthFlavor = @enumFromInt(try r.word());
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
            if (seq +% 1 == client.create_seq and client.create_reply_len > 0) {
                // §18.36.4: "the server returns the cached result", the bytes sent the first
                // time, whether or not the session they name has been destroyed since
                const cached = client.create_reply[0..client.create_reply_len];
                log("    CREATE_SESSION seq {d} again -> the first result, {d} bytes, session {x}, {s}", .{ seq, cached.len, cached[8..12], if (client.session != null) "which stands" else "which is gone" });
                try w.fixed(cached);
                return .ok;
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
            client.session = .{ .id = sessionid, .clientid = clientid, .granted = granted, .csr_flags = sessionFlags(flags), .back_attrs = backGranted(back) };
            if (sessionFlags(flags) & create_session_flag_conn_back_chan != 0) {
                // §18.36.3: this connection is now also the session's backchannel
                client.session.?.back = .{ .conn = conn, .program = cb_program };
                log("    backchannel: this connection, program 0x{x}, 1 slot", .{cb_program});
            }
            client.create_seq = seq + 1;

            const start = w.pos;
            _ = try result(w, .create_session, .ok);
            try w.fixed(&sessionid);
            try w.word(seq);
            try w.word(sessionFlags(flags));
            try granted.write(w);
            try backGranted(back).write(w);
            // the slot of §18.36.4 keeps what was just sent
            const sent = w.buf[start..w.pos];
            @memcpy(client.create_reply[0..sent.len], sent);
            client.create_reply_len = @intCast(sent.len);
            return .ok;
        }

        /// The flags CREATE_SESSION answers: never PERSIST, since nothing is
        /// on disk; CONN_BACK_CHAN if the client asked and barge can use it.
        fn sessionFlags(asked: u32) u32 {
            const back = if (delegations) create_session_flag_conn_back_chan else 0;
            return asked & back;
        }

        /// One callback at a time, so one backchannel slot (§18.36.3).
        fn backGranted(asked: ChannelAttrs) ChannelAttrs {
            var a = asked;
            a.maxrequests = 1;
            return a;
        }
        fn getattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
            const requested = try Attrs.readBitmap(r);
            const fh = current orelse return result(w, .getattr, .nofilehandle);
            const st = s.export_dir.stat(s.io, fh) catch |err| {
                log("  GETATTR \"{s}\" -> {t}", .{ fh.label(), err });
                return result(w, .getattr, .noent);
            };
            _ = try result(w, .getattr, .ok);
            const written = try Attrs.write(w, requested, fh, st, s.limits);
            log("  GETATTR \"{s}\": {d} of {d} requested attributes", .{ fh.label(), written, requested.count() });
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
            log("  ACCESS \"{s}\" asked 0x{x:0>2} -> 0x{x:0>2}", .{ fh.label(), asked, granted });
            _ = try result(w, .access, .ok);
            try w.word(asked & Attrs.access_all);
            try w.word(granted);
            return .ok;
        }
        fn readdir(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
            const cookie = try r.hyper();
            _ = try r.fixed(8); // cookieverf, ignored: our cookies are positions
            const dircount = try r.word();
            const maxcount = try r.word();
            const requested = try Attrs.readBitmap(r);
            const fh = current orelse return result(w, .readdir, .nofilehandle);
            if (cookie == 1 or cookie == 2) return result(w, .readdir, .bad_cookie);
            log("  READDIR \"{s}\" from cookie {d}, dircount {d} maxcount {d}", .{ fh.label(), cookie, dircount, maxcount });

            var dir = s.export_dir.open(s.io, fh) catch |err| {
                log("    -> {t}", .{err});
                return result(w, .readdir, if (err == error.NotDir) .notdir else .noent);
            };
            defer dir.close(s.io);

            const start = w.pos;
            _ = try result(w, .readdir, .ok);
            try w.fixed(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 }); // cookieverf
            var it = dir.iterate();
            var position: u64 = 3; // 0 starts over; 1 and 2 are reserved by the spec
            var listed: u32 = 0;
            var eof = true;
            while (try it.next(s.io)) |entry| : (position += 1) {
                if (position <= cookie) continue;
                const mark = w.pos;
                try w.word(1); // another entry follows
                try w.hyper(position);
                try w.bytes(entry.name);
                const failed: ?Status = entry: {
                    var z: [256]u8 = undefined;
                    if (entry.name.len >= z.len) break :entry .nametoolong;
                    @memcpy(z[0..entry.name.len], entry.name);
                    z[entry.name.len] = 0;
                    const st = Export.statAt(dir.handle, @ptrCast(&z)) catch |err| switch (err) {
                        error.NoEnt, error.NotDir => { // gone since the iterator saw it
                            w.pos = mark;
                            continue;
                        },
                        error.Access => break :entry .access,
                        else => break :entry .serverfault,
                    };
                    var child = s.export_dir.handleAt(dir.handle, @ptrCast(&z)) catch |err| switch (err) {
                        error.NoEnt, error.NotDir => {
                            w.pos = mark;
                            continue;
                        },
                        error.Access => break :entry .access,
                        else => break :entry .serverfault,
                    };
                    child.setLabel(fh.label(), entry.name);
                    _ = try Attrs.write(w, requested, child, st, s.limits);
                    break :entry null;
                };
                if (failed) |status| {
                    log("    \"{s}\" -> {t}", .{ entry.name, status });
                    if (!requested.has(11)) {
                        // Nowhere to put the error, so the whole READDIR fails, with
                        // an error READDIR may return (RFC 8881 §15.2).
                        w.pos = start;
                        return result(w, .readdir, if (status == .nametoolong) .serverfault else status);
                    }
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
        fn stateidOf(s: *Server, slot: usize) Stateid {
            var sid: Stateid = .{ .seqid = s.opens[slot].?.seqid, .other = undefined };
            std.mem.writeInt(u32, sid.other[0..4], @truncate(s.boot), .big);
            std.mem.writeInt(u32, sid.other[4..8], @intCast(slot), .big);
            std.mem.writeInt(u32, sid.other[8..12], s.opens[slot].?.gen, .big);
            return sid;
        }

        fn writeStateid(s: *Server, w: *Xdr.Writer, slot: usize) !void {
            const sid = s.stateidOf(slot);
            try w.word(sid.seqid);
            try w.fixed(&sid.other);
        }

        fn writeDelegStateid(s: *Server, w: *Xdr.Writer, i: usize) !void {
            try w.word(1);
            try w.word(@truncate(s.boot));
            try w.word(@intCast(max_opens + i));
            try w.word(s.delegs[i].?.gen);
        }

        /// The same four checks for a delegation's stateid.
        fn lookupDeleg(s: *Server, sid: Stateid, fh: Export.Fh, clientid: u64) ?usize {
            const boot = std.mem.readInt(u32, sid.other[0..4], .big);
            const slot = std.mem.readInt(u32, sid.other[4..8], .big);
            const gen = std.mem.readInt(u32, sid.other[8..12], .big);
            if (boot != @as(u32, @truncate(s.boot)) or slot < max_opens or slot >= max_opens + max_delegs) return null;
            const d = s.delegs[slot - max_opens] orelse return null;
            if (d.gen != gen or !d.fh.eql(&fh)) return null;
            if (d.clientid != clientid) return null;
            return slot - max_opens;
        }

        /// §8.2.4's four checks on a stateid that is not special: the index
        /// is in the table, the generation matches, the filehandle matches,
        /// and the entry belongs to the client the session belongs to.
        fn lookupOpen(s: *Server, sid: Stateid, fh: Export.Fh, clientid: u64) ?usize {
            const boot = std.mem.readInt(u32, sid.other[0..4], .big);
            const slot = std.mem.readInt(u32, sid.other[4..8], .big);
            const gen = std.mem.readInt(u32, sid.other[8..12], .big);
            if (boot != @as(u32, @truncate(s.boot)) or slot >= max_opens) return null;
            const o = s.opens[slot] orelse return null;
            if (o.gen != gen or !o.fh.eql(&fh)) return null;
            if (o.clientid != clientid) return null;
            return slot;
        }

        /// §8.2.2's rule for the seqid of an open's stateid: zero means the
        /// current one; an older one is OLD_STATEID, a newer one BAD_STATEID.
        /// The comparison wraps, as nfsd's does.
        fn checkSeqid(s: *Server, sid: Stateid, slot: usize) Status {
            const current = s.opens[slot].?.seqid;
            if (sid.seqid == 0 or sid.seqid == current) return .ok;
            const ahead: i32 = @bitCast(sid.seqid -% current);
            return if (ahead < 0) .old_stateid else .bad_stateid;
        }

        fn open(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, seq: *Sequenced) !Status {
            _ = try r.word(); // seqid: "MAY have any value, and the server MUST ignore" it
            const share_access = try r.word();
            const share_deny = try r.word();
            const owner_clientid = try r.hyper();
            const owner = try r.bytes();
            if (owner.len > max_owner) return result(w, .open, .resource);
            const opentype = try r.word();
            const start = current.* orelse return result(w, .open, .nofilehandle);
            const creating = opentype != 0; // OPEN4_CREATE
            var exclusive = false;
            if (creating) {
                if (!s.writable) {
                    log("  OPEN with create on a read-only export -> rofs", .{});
                    return result(w, .open, .rofs);
                }
                const mode = try r.word(); // createmode4
                switch (mode) {
                    0, 1 => { // UNCHECKED4 / GUARDED4: a fattr4 of create attributes
                        const nbits = try r.word();
                        var i: u32 = 0;
                        while (i < nbits) : (i += 1) _ = try r.word();
                        _ = try r.bytes(); // attrlist, ignored: barge creates 0644 files
                    },
                    2 => _ = try r.fixed(8), // EXCLUSIVE4: an 8-byte create verifier, ignored
                    3 => { // EXCLUSIVE4_1: a verifier then a fattr4 -- what O_EXCL sends on 4.1 and 4.2
                        _ = try r.fixed(8); // createverf4, ignored: barge keeps no verifier
                        const nbits = try r.word();
                        var i: u32 = 0;
                        while (i < nbits) : (i += 1) _ = try r.word();
                        _ = try r.bytes(); // attrlist, ignored
                    },
                    else => {
                        log("  OPEN createmode {d} -> notsupp", .{mode});
                        return result(w, .open, .notsupp);
                    },
                }
                exclusive = mode != 0; // GUARDED, EXCLUSIVE and EXCLUSIVE4_1 forbid an existing file
            }
            if (share_deny > 3) return result(w, .open, .inval); // §18.16.3
            const client = s.findClient(seq.clientid) orelse return result(w, .open, .stale_clientid);
            const claim = try r.word();
            var reclaim_deleg: u32 = 0;
            const fh: Export.Fh = switch (claim) {
                0 => blk: { // CLAIM_NULL: a name in the current directory
                    const name = try r.bytes();
                    if (name.len == 0) return result(w, .open, .inval);
                    const pst = s.export_dir.stat(s.io, start) catch return result(w, .open, .noent);
                    if (pst.kind != .directory) return result(w, .open, .notdir); // nfsd: fh_verify(..., S_IFDIR, ...)
                    if (creating) break :blk s.export_dir.createChild(start, name, exclusive) catch |err| return result(w, .open, switch (err) {
                        error.NameTooLong => .nametoolong,
                        error.BadName => .inval,
                        error.Access => .access,
                        error.Exist => .exist,
                        else => .serverfault,
                    });
                    break :blk s.export_dir.child(start, name) catch |err|
                        return result(w, .open, if (err == error.NameTooLong) .nametoolong else .noent);
                },
                1 => blk: { // CLAIM_PREVIOUS: the current filehandle is the file the client had open
                    reclaim_deleg = try r.word(); // the delegation it had on it: 0 none, 1 read
                    if (client.reclaimed) {
                        log("  OPEN claim 1 \"{s}\" after this client's RECLAIM_COMPLETE -> no_grace", .{start.label()});
                        return result(w, .open, .no_grace);
                    }
                    if (!s.inGrace()) {
                        log("  OPEN claim 1 \"{s}\" after the grace period -> no_grace", .{start.label()});
                        return result(w, .open, .no_grace);
                    }
                    if (!client.recorded) {
                        log("  OPEN claim 1 \"{s}\" from a client the last instance did not record -> reclaim_bad", .{start.label()});
                        return result(w, .open, .reclaim_bad);
                    }
                    break :blk start;
                },
                4 => start, // CLAIM_FH: the current filehandle is the file itself
                2, 5 => blk: { // CLAIM_DELEGATE_CUR, CLAIM_DELEG_CUR_FH: an open made under a delegation being returned
                    const sid = try readStateid(r);
                    const fh = if (claim == 2) s.export_dir.child(start, try r.bytes()) catch return result(w, .open, .noent) else start;
                    if (s.lookupDeleg(sid, fh, seq.clientid) == null) {
                        log("  OPEN claim {d} \"{s}\" with a delegation that is not this client's -> bad_stateid", .{ claim, fh.label() });
                        return result(w, .open, .bad_stateid);
                    }
                    break :blk fh;
                },
                else => {
                    log("  OPEN claim {d} -> notsupp", .{claim});
                    return result(w, .open, .notsupp);
                },
            };
            if (claim != 1) {
                // §8.4.2.1: "NFS4ERR_GRACE must always be returned to clients
                // attempting a non-reclaim lock request before doing their own
                // global RECLAIM_COMPLETE"
                if (!client.reclaimed) {
                    log("  OPEN \"{s}\" claim {d} before this client's RECLAIM_COMPLETE -> grace", .{ fh.label(), claim });
                    return result(w, .open, .grace);
                }
                // and during the grace period, anything a reclaim could conflict with
                if (s.inGrace() and (share_deny & deny_read != 0 or s.deny_grace)) {
                    log("  OPEN \"{s}\" deny {d} in the grace period{s} -> grace", .{ fh.label(), share_deny, if (s.deny_grace) ", after an instance that denied reads" else "" });
                    return result(w, .open, .grace);
                }
            }
            const want = share_access & 0xff00; // §18.16.3: OPEN4_SHARE_ACCESS_WANT_*
            if (share_access & 0x2 != 0 and !s.writable) { // OPEN4_SHARE_ACCESS_WRITE
                log("  OPEN \"{s}\" for write on a read-only export -> rofs", .{fh.label()});
                return result(w, .open, .rofs);
            }
            const st = s.export_dir.stat(s.io, fh) catch return result(w, .open, .noent);
            switch (st.kind) {
                .file => {},
                .directory => return result(w, .open, .isdir),
                .symlink => return result(w, .open, .symlink),
                .other => return result(w, .open, .wrong_type),
            }
            if (st.mode & 0o444 == 0) return result(w, .open, .access);
            // the directory the file was opened in, for change_info: CLAIM_NULL
            // names it; a claim by handle has none, and nfsd answers zeros
            const dir_change: u64 = if (claim == 0 or claim == 2)
                (s.export_dir.stat(s.io, start) catch return result(w, .open, .noent)).change()
            else
                0;
            if (s.shareConflict(fh, share_access & 0x3, share_deny, seq.clientid)) {
                const status: Status = if (claim == 1) .reclaim_conflict else .share_denied;
                log("  OPEN \"{s}\" claim {d} deny {d}: another open's share reservation refuses it -> {t}", .{ fh.label(), claim, share_deny, status });
                return result(w, .open, status);
            }
            if (share_deny & deny_read != 0) s.recordDeny() catch |err| {
                log("  OPEN \"{s}\" deny {d}: barge.deny not written ({t}) -> serverfault", .{ fh.label(), share_deny, err });
                return result(w, .open, .serverfault);
            };
            const upgraded = s.upgradeOpen(fh, share_access, share_deny, seq.clientid, owner);
            const slot = upgraded orelse s.allocOpen(fh, share_access, share_deny, seq.clientid, owner) orelse {
                log("  OPEN \"{s}\": all {d} open slots in use -> resource", .{ fh.label(), max_opens });
                return result(w, .open, .resource);
            };
            // §18.16.3: the owner's clientid field "MUST be ignored"; the client is the session's
            log("  OPEN \"{s}\" claim {d} access 0x{x} deny {d} owner {x}/{d} bytes, for clientid {x} -> slot {d}", .{ fh.label(), claim, share_access, share_deny, owner_clientid, owner.len, seq.clientid, slot });
            if (upgraded != null) log("  OPEN \"{s}\": this owner had it open; slot {d} upgraded to seqid {d}", .{ fh.label(), slot, s.opens[slot].?.seqid });
            current.* = fh;
            const deleg = switch (claim) {
                1 => if (reclaim_deleg == 1) s.grantRecalled(fh, seq) else null,
                2, 5 => null,
                // a client that opened for write gets no read delegation: it would
                // only have to be recalled by that same client's first WRITE or COPY
                else => if (share_access & 0x2 != 0) null else s.grant(fh, want, seq),
            };
            _ = try result(w, .open, .ok);
            try s.writeStateid(w, slot);
            seq.current_sid = s.stateidOf(slot); // §16.2.3.1.2: an operation that returns a stateid sets the current one
            try w.word(1); // change_info4.atomic
            try w.hyper(dir_change); // before
            try w.hyper(dir_change); // after: a read-only directory did not change
            try w.word(0); // rflags
            try w.word(0); // attrset: an empty bitmap, nothing was created
            const i = deleg orelse {
                try w.word(0); // OPEN_DELEGATE_NONE
                return .ok;
            };
            try w.word(1); // OPEN_DELEGATE_READ
            try s.writeDelegStateid(w, i);
            // recall: true for a reclaimed delegation (§10.2.1)
            try w.word(@intFromBool(s.delegs[i].?.state == .recalled));
            // nfsace4: who may open the file without asking (§6.2.1)
            try w.word(0); // ACE4_ACCESS_ALLOWED_ACE_TYPE
            try w.word(0); // no flags
            try w.word(0x0000_0001 | 0x0000_0080); // ACE4_READ_DATA | ACE4_READ_ATTRIBUTES
            try w.bytes("EVERYONE@");
            return .ok;
        }

        /// A connection is closing: no session may call back on it any more.
        fn forget(s: *Server, conn: *Connection) void {
            for (&s.clients) |*entry| {
                const c = &(entry.* orelse continue);
                const session = &(c.session orelse continue);
                if (session.back.conn == conn) session.back = .{};
            }
        }

        /// A read delegation for `fh`, if the client wants one, has a
        /// backchannel to recall it over, and the kernel grants barge a read
        /// lease on the file, which it refuses while anyone has it open for
        /// writing. A client holding one already gets the same one again.
        fn grant(s: *Server, fh: Export.Fh, want: u32, seq: *Sequenced) ?usize {
            if (!delegations) return null;
            switch (want) {
                0, 0x100, 0x300 => {}, // no preference, WANT_READ_DELEG, WANT_ANY_DELEG
                else => return null, // WANT_NO_DELEG, WANT_WRITE_DELEG, WANT_CANCEL
            }
            const client = s.findClient(seq.clientid) orelse return null;
            const back = &(client.session orelse return null).back;
            if (back.conn == null) return null;
            var free: ?usize = null;
            for (&s.delegs, 0..) |*entry, i| {
                const d = &(entry.* orelse {
                    if (free == null) free = i;
                    continue;
                });
                if (d.fh.eql(&fh)) {
                    if (d.clientid == seq.clientid and d.state == .held) return i;
                    if (d.state != .held) return null; // a recall is under way; no new delegations until it is done
                }
            }
            const i = free orelse return null;
            // a delegation lets its client open without asking, so not past a deny
            if (s.shareConflict(fh, 0x1, 0, seq.clientid)) return null;
            const file = s.export_dir.openFile(s.io, fh) catch return null;
            if (!lease(file)) {
                log("  OPEN \"{s}\": the kernel refused a read lease, someone has it open for writing -> no delegation", .{fh.label()});
                file.close(s.io);
                return null;
            }
            const inode = inodeOf(file);
            const watch = s.watchInode(file);
            if (inode == null or watch == null) {
                log("  OPEN \"{s}\": no inotify watch on the file -> no delegation", .{fh.label()});
                file.close(s.io);
                return null;
            }
            s.delegs[i] = .{ .fh = fh, .gen = s.next_gen, .clientid = seq.clientid, .file = file, .watch = watch.?, .ctime = inode.?.ctime };
            s.next_gen += 1;
            log("  OPEN \"{s}\": read delegation {d} for clientid {x}", .{ fh.label(), i, seq.clientid });
            return i;
        }

        /// fcntl(F_SETLEASE, F_RDLCK): the kernel will now hold up anyone who
        /// opens the file for writing or truncates it, and send lease_signal,
        /// with this descriptor in the signal's info (F_SETSIG), until barge
        /// lets go or lease-break-time runs out.
        fn lease(file: Io.File) bool {
            const linux = std.os.linux;
            if (linux.errno(linux.fcntl(file.handle, linux.F.SETSIG, lease_signal)) != .SUCCESS) return false;
            return linux.errno(linux.fcntl(file.handle, linux.F.SETLEASE, linux.F.RDLCK)) == .SUCCESS;
        }

        /// An inotify watch on the inode `file` holds, through its
        /// /proc/self/fd link, so the watch is on the inode barge has open and
        /// not on whatever the path names by the time the call runs. Two
        /// descriptors on one inode get the same watch descriptor back.
        fn watchInode(s: *Server, file: Io.File) ?i32 {
            const linux = std.os.linux;
            var buf: [32]u8 = undefined;
            const path = std.mem.printSentinel(&buf, "/proc/self/fd/{d}", .{file.handle}, 0) catch return null;
            const rc = linux.inotify_add_watch(s.notify, path, linux.IN.ATTRIB | linux.IN.MOVE_SELF);
            if (linux.errno(rc) != .SUCCESS) return null;
            return @intCast(rc);
        }

        /// The number and change time of the inode `file` holds: fstatat64
        /// with AT_EMPTY_PATH, the same syscall and record as Export.stat.
        fn inodeOf(file: Io.File) ?struct { ino: u64, ctime: Export.Stat.Time } {
            var st: Export.Raw = undefined;
            const rc = if (builtin.os.tag == .linux)
                std.os.linux.syscall4(.fstatat64, @as(usize, @bitCast(@as(isize, file.handle))), @intFromPtr(""), @intFromPtr(&st), 0x1000) // AT_EMPTY_PATH
            else
                unreachable;
            if (std.os.linux.errno(rc) != .SUCCESS) return null;
            return .{ .ino = st.ino, .ctime = .{ .sec = st.ctime, .nsec = st.ctime_nsec } };
        }

        /// Give up delegation `i`: closing the descriptor ends the lease, and
        /// the writer the kernel was holding up goes ahead.
        fn freeDeleg(s: *Server, i: usize) void {
            const d = s.delegs[i].?;
            d.file.close(s.io);
            s.delegs[i] = null;
            if (!delegations or d.watch < 0) return;
            // closing the descriptor does not remove the watch, and another
            // delegation on the same inode may still need it
            for (s.delegs) |entry| if (entry) |other| if (other.watch == d.watch) return;
            _ = std.os.linux.inotify_rm_watch(s.notify, d.watch);
        }

        /// A client that is gone takes its delegations with it (§10.2).
        fn dropDelegs(s: *Server, clientid: u64, why: []const u8) void {
            for (&s.delegs, 0..) |*entry, i| {
                if (entry.*) |d| if (d.clientid == clientid) {
                    log("  delegation {d} on \"{s}\" released: {s}", .{ i, d.fh.label(), why });
                    s.freeDeleg(i);
                };
            }
        }

        fn delegreturn(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
            const fh = current orelse return result(w, .delegreturn, .nofilehandle);
            const sid = resolve(try readStateid(r), seq) orelse return result(w, .delegreturn, .bad_stateid);
            const i = s.lookupDeleg(sid, fh, seq.clientid) orelse {
                log("  DELEGRETURN \"{s}\" with a stateid that is not ours, or not this client's -> bad_stateid", .{fh.label()});
                return result(w, .delegreturn, .bad_stateid);
            };
            const d = s.delegs[i].?;
            switch (d.state) {
                .held => log("  DELEGRETURN \"{s}\" delegation {d}, not recalled", .{ fh.label(), i }),
                else => log("  DELEGRETURN \"{s}\" delegation {d}, {d} ms after {s}", .{ fh.label(), i, s.millis() - d.since, d.why }),
            }
            s.freeDeleg(i);
            return result(w, .delegreturn, .ok);
        }

        /// Milliseconds on the monotonic clock, for timing a recall.
        fn millis(s: *Server) i64 {
            return @intCast(@divTrunc(Io.Clock.Timestamp.now(s.io, .awake).raw.nanoseconds, std.time.ns_per_ms));
        }

        /// The kernel broke the lease on `fd`: someone wants to write the
        /// file. Recall the delegation it belongs to. Called under the lock.
        fn leaseBroken(s: *Server, fd: i32) void {
            for (&s.delegs, 0..) |*entry, i| {
                const d = &(entry.* orelse continue);
                if (d.file.handle != fd or d.state != .held) continue;
                d.state = .breaking;
                d.since = s.millis();
                d.why = "the kernel broke the lease";
                log("lease on \"{s}\" broken: someone opened it for writing; recalling delegation {d}", .{ d.fh.label(), i });
                s.sendRecalls(d.clientid);
                return;
            }
        }

        /// The inode behind watch `wd` changed in a way no lease sees: it was
        /// renamed, or its link count, mode or times moved, which is also how
        /// a rename over it and an unlink of it look from the old inode.
        /// Every delegation on that inode is recalled. Called under the lock.
        fn fileChanged(s: *Server, wd: i32, what: []const u8) void {
            for (&s.delegs, 0..) |*entry, i| {
                const d = &(entry.* orelse continue);
                if (d.watch != wd or d.state != .held) continue;
                d.state = .breaking;
                d.since = s.millis();
                d.why = "the file changed";
                log("\"{s}\" {s}; recalling delegation {d}", .{ d.fh.label(), what, i });
                s.sendRecalls(d.clientid);
            }
        }

        /// CB_COMPOUND { CB_SEQUENCE, CB_RECALL } on the session's
        /// backchannel: an RPC call from the server, on the client's own
        /// connection, written between the replies to its requests.
        fn callRecall(s: *Server, session: *Session, d: *Deleg, i: usize) !void {
            const back = &session.back;
            const conn = back.conn.?;
            var buf: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &buf };
            s.next_cb_xid += 1;
            try w.word(s.next_cb_xid);
            try w.word(@intFromEnum(Rpc.MsgType.call));
            try w.word(Rpc.version);
            try w.word(back.program);
            try w.word(cb_version);
            try w.word(1); // CB_COMPOUND
            // AUTH_SYS, as CREATE_SESSION's callback security offered: the
            // Linux client denies any callback but CB_NULL that comes with AUTH_NONE.
            try w.word(@intFromEnum(Rpc.AuthFlavor.sys));
            try w.word(28); // body: stamp, name, uid, gid, gids
            try w.word(0); // stamp
            try w.bytes("barge"); // machine name, 5 bytes and 3 of padding
            try w.word(0); // uid
            try w.word(0); // gid
            try w.word(0); // no other groups
            try w.word(@intFromEnum(Rpc.AuthFlavor.none));
            try w.word(0);
            try w.bytes("barge recall");
            try w.word(minor);
            try w.word(0); // callback_ident: "MUST be ignored" in 4.1 (§2.10.2.1)
            try w.word(2);
            try w.word(cb_sequence);
            try w.fixed(&session.id);
            try w.word(back.seq +% 1);
            try w.word(0); // slot
            try w.word(0); // highest slot
            try w.word(0); // cachethis
            try w.word(0); // no referring calls
            try w.word(cb_recall);
            try s.writeDelegStateid(&w, i);
            try w.word(0); // truncate: false
            try w.bytes(d.fh.wire());
            conn.write_mutex.lockUncancelable(s.io);
            defer conn.write_mutex.unlock(s.io);
            try Rpc.writeRecord(&conn.writer.interface, w.written());
            back.seq +%= 1;
            back.busy = true;
            d.state = .recalled;
            log("  CB_RECALL delegation {d} \"{s}\" -> clientid {x}, backchannel seq {d}, xid {x}", .{ i, d.fh.label(), d.clientid, back.seq, s.next_cb_xid });
        }

        /// Send the next recall this client is owed, if its backchannel slot
        /// is free. A client with no backchannel cannot be asked, so its
        /// delegation is revoked on the spot (§10.4.5). Called under the lock.
        fn sendRecalls(s: *Server, clientid: u64) void {
            const client = s.findClient(clientid);
            const session = if (client) |c| (if (c.session) |*session| session else null) else null;
            for (&s.delegs, 0..) |*entry, i| {
                const d = &(entry.* orelse continue);
                if (d.clientid != clientid or d.state != .breaking) continue;
                const back = if (session) |x| &x.back else null;
                if (back == null or back.?.conn == null) {
                    log("  delegation {d} revoked: clientid {x} has no backchannel", .{ i, clientid });
                    s.freeDeleg(i);
                    continue;
                }
                if (back.?.busy) return; // the reply to the last callback sends the next one
                s.callRecall(session.?, d, i) catch |err| {
                    log("  CB_RECALL for delegation {d} not sent ({t}); revoked", .{ i, err });
                    s.freeDeleg(i);
                    continue;
                };
                return;
            }
        }

        /// A reply on a connection is the client answering a callback: free
        /// the backchannel slot and send whatever recall is waiting for it.
        fn callbackReply(s: *Server, conn: *Connection, record: []const u8) void {
            s.hold();
            defer s.release();
            var r: Xdr.Reader = .{ .buf = record };
            const xid = r.word() catch 0;
            _ = r.word() catch 0; // REPLY
            var heard = false;
            if (r.word() catch 1 != @intFromEnum(Rpc.ReplyStat.accepted)) {
                const why = r.word() catch 0; // reject_stat
                const auth = r.word() catch 0; // auth_stat, for AUTH_ERROR
                log("callback reply xid {x}: denied, reject_stat {d} auth_stat {d}", .{ xid, why, auth });
            } else {
                _ = r.word() catch 0; // verifier flavor
                _ = r.bytes() catch "";
                const accept = r.word() catch 1;
                const status = if (accept == 0) r.word() catch 0 else 0;
                log("callback reply xid {x}: accept_stat {d}, CB_COMPOUND status {d}", .{ xid, accept, status });
                // 0: the client is returning it; NFS4ERR_BADHANDLE: it holds no
                // delegation on that handle any more (nfs4_callback_recall)
                heard = accept == 0 and (status == 0 or status == @intFromEnum(Status.badhandle));
            }
            for (&s.clients) |*entry| {
                const c = &(entry.* orelse continue);
                const session = &(c.session orelse continue);
                if (session.back.conn != conn) continue;
                session.back.busy = false;
                if (heard) s.releaseNameless(c.clientid);
                s.sendRecalls(c.clientid);
            }
        }

        /// A recalled delegation on an inode with no name left cannot come
        /// back: the client returns a delegation with PUTFH of its handle,
        /// GETATTR and DELEGRETURN, and PUTFH answers NFS4ERR_STALE for an
        /// inode whose link count is 0 (unlinked, or renamed over), so
        /// DELEGRETURN never runs. The client has answered the recall, so
        /// barge lets go now. A rename away, of the file or a folder above it,
        /// keeps the handle good, and the return arrives as usual.
        fn releaseNameless(s: *Server, clientid: u64) void {
            for (&s.delegs, 0..) |*entry, i| {
                const d = entry.* orelse continue;
                if (d.clientid != clientid or d.state != .recalled) continue;
                const st = Export.statAt(d.file.handle, "") catch continue;
                if (st.nlink != 0) continue;
                log("  delegation {d} on \"{s}\" released, {d} ms after {s}: the inode has no name left, so the client cannot return it", .{ i, d.fh.label(), s.millis() - d.since, d.why });
                s.freeDeleg(i);
            }
        }

        /// The laundromat's other job. A lease the kernel is breaking whose
        /// signal never arrived (the real-time queue has a limit) is recalled
        /// now, and so is a file whose change time moved without an inotify
        /// event (the event queue has a limit too); a recall unanswered for a
        /// whole lease is revoked (§10.4.5). Called under the lock.
        fn sweepDelegs(s: *Server) void {
            const linux = std.os.linux;
            const t = s.millis();
            for (&s.delegs, 0..) |*entry, i| {
                const d = entry.* orelse continue;
                if (d.state == .held) {
                    // F_GETLEASE answers F_UNLCK for a lease that is being broken
                    if (linux.fcntl(d.file.handle, linux.F.GETLEASE, 0) == linux.F.UNLCK) {
                        s.leaseBroken(d.file.handle);
                    } else if (inodeOf(d.file)) |current| {
                        if (current.ctime.sec != d.ctime.sec or current.ctime.nsec != d.ctime.nsec) s.fileChanged(d.watch, "changed, seen by the sweep");
                    }
                    continue;
                }
                if (t - d.since <= @as(i64, s.limits.lease) * 1000) continue;
                log("  delegation {d} on \"{s}\" revoked: recalled {d} ms ago and not returned", .{ i, d.fh.label(), t - d.since });
                s.freeDeleg(i);
            }
        }

        fn allocOpen(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64, owner: []const u8) ?usize {
            for (&s.opens, 0..) |*slot, i| {
                if (slot.* != null) continue;
                slot.* = .{ .fh = fh, .gen = s.next_gen, .access = access, .deny = deny, .clientid = clientid, .owner = undefined, .owner_len = @intCast(owner.len) };
                @memcpy(slot.*.?.owner[0..owner.len], owner);
                s.next_gen += 1;
                return i;
            }
            return null;
        }

        /// §9.9: an OPEN by an open-owner that has the file open already is
        /// that open, upgraded: the same `other`, the next seqid, and the union
        /// of the access and deny bits. One CLOSE ends both.
        fn upgradeOpen(s: *Server, fh: Export.Fh, access: u32, deny: u32, clientid: u64, owner: []const u8) ?usize {
            for (&s.opens, 0..) |*entry, i| {
                if (entry.*) |*o| if (o.clientid == clientid and o.fh.eql(&fh) and std.mem.eql(u8, o.owner[0..o.owner_len], owner)) {
                    o.access |= access;
                    o.deny |= deny;
                    o.seqid = if (o.seqid == 0xffff_ffff) 1 else o.seqid + 1; // §8.2.2: after the largest, one
                    return i;
                };
            }
            return null;
        }

        fn close(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
            _ = try r.word(); // seqid, ignored like OPEN's
            const fh = current orelse return result(w, .close, .nofilehandle);
            const sid = resolve(try readStateid(r), seq) orelse {
                log("  CLOSE \"{s}\" with the current stateid, when nothing in this compound returned one -> bad_stateid", .{fh.label()});
                return result(w, .close, .bad_stateid);
            };
            const slot = s.lookupOpen(sid, fh, seq.clientid) orelse {
                log("  CLOSE \"{s}\" with a stateid that is not ours, or not this client's -> bad_stateid", .{fh.label()});
                return result(w, .close, .bad_stateid);
            };
            const generation = s.checkSeqid(sid, slot);
            if (generation != .ok) {
                log("  CLOSE \"{s}\" slot {d} with seqid {d}, not its {d} -> {t}", .{ fh.label(), slot, sid.seqid, s.opens[slot].?.seqid, generation });
                return result(w, .close, generation);
            }
            log("  CLOSE \"{s}\" slot {d}", .{ fh.label(), slot });
            s.opens[slot] = null;
            _ = try result(w, .close, .ok);
            // §18.2.4: the returned stateid is deprecated, and the server SHOULD
            // hand back the invalid special stateid so any use of it fails.
            try w.word(0xffff_ffff);
            try w.fixed(&[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            seq.current_sid = .{ .seqid = 0xffff_ffff, .other = @splat(0) }; // nfsd does the same: the next use of it fails
            return .ok;
        }

        fn read(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
            const given = try readStateid(r);
            const offset = try r.hyper();
            const asked = try r.word();
            const fh = current orelse return result(w, .read, .nofilehandle);
            const sid = resolve(given, seq) orelse {
                log("  READ \"{s}\" with the current stateid, when nothing in this compound returned one -> bad_stateid", .{fh.label()});
                return result(w, .read, .bad_stateid);
            };
            const anonymous = sid.seqid == 0 and std.mem.allEqual(u8, &sid.other, 0);
            const bypass = sid.seqid == 0xffff_ffff and std.mem.allEqual(u8, &sid.other, 0xff);
            s.hold();
            const held = s.lookupOpen(sid, fh, seq.clientid);
            const known = held != null or s.lookupDeleg(sid, fh, seq.clientid) != null;
            const generation: Status = if (held) |slot| s.checkSeqid(sid, slot) else .ok;
            s.release();
            if (generation != .ok) {
                log("  READ \"{s}\" with seqid {d} of an open that has moved on -> {t}", .{ fh.label(), sid.seqid, generation });
                return result(w, .read, generation);
            }
            if (!anonymous and !bypass and !known) {
                log("  READ \"{s}\" with a stateid that is not ours, or not this client's -> bad_stateid", .{fh.label()});
                return result(w, .read, .bad_stateid);
            }
            var file = s.export_dir.openFile(s.io, fh) catch |err| {
                log("  READ \"{s}\" -> {t}", .{ fh.label(), err });
                // a symlink opened by handle without O_PATH is ELOOP
                const st: Status = switch (err) {
                    error.Access => .access,
                    error.Stale => .stale,
                    error.Symlink => .symlink,
                    else => .noent,
                };
                return result(w, .read, st);
            };
            const st = Export.statAt(file.handle, "") catch {
                file.close(s.io);
                return result(w, .read, .noent);
            };
            if (st.kind != .file) {
                file.close(s.io);
                return result(w, .read, if (st.kind == .directory) .isdir else .wrong_type);
            }
            const count: u32 = @min(asked, s.limits.max_response - 4096);
            if (seq.last_op and !seq.cachethis) {
                // The reply ends with this operation and nobody will ask for it
                // again, so the bytes need not pass through the buffer at all.
                const have: u32 = @intCast(@min(count, st.size -| offset));
                const eof = offset + have >= st.size;
                _ = try result(w, .read, .ok);
                try w.word(@intFromBool(eof));
                try w.word(have);
                seq.trailer = .{ .file = file, .offset = offset, .count = have, .slot = seq.slot, .session = seq.sessionid };
                log("  READ \"{s}\" offset {d} count {d} -> {d} bytes from the file, eof={}", .{ fh.label(), offset, asked, have, eof });
                return .ok;
            }
            defer file.close(s.io);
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
            log("  READ \"{s}\" offset {d} count {d} -> {d} bytes, eof={}", .{ fh.label(), offset, asked, n, eof });
            return .ok;
        }
        /// §8.2.1: eight bytes that change when the server reboots, so a client
        /// can tell an UNSTABLE write survived a restart. barge's boot second.
        fn writeVerf(s: *Server) [8]u8 {
            var v: [8]u8 = undefined;
            std.mem.writeInt(u64, &v, s.boot, .big);
            return v;
        }

        /// WRITE (§18.32): the bytes a client sends land in the file the dst
        /// stateid opened for write. barge needs it for the baseline copy
        /// (vcopy) that moves data through the client, against COPY, which does
        /// not. Refused unless the export is writable.
        fn writeOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
            const given = try readStateid(r);
            const offset = try r.hyper();
            const stable = try r.word(); // stable_how4: UNSTABLE 0, DATA_SYNC 1, FILE_SYNC 2
            const data = try r.bytes();
            const fh = current orelse return result(w, .write, .nofilehandle);
            if (!s.writable) {
                log("  WRITE \"{s}\" on a read-only export -> rofs", .{fh.label()});
                return result(w, .write, .rofs);
            }
            const sid = resolve(given, seq) orelse return result(w, .write, .bad_stateid);
            s.hold();
            const slot = s.lookupOpen(sid, fh, seq.clientid);
            const may_write = if (slot) |sl| (s.opens[sl].?.access & 0x2 != 0) else false;
            s.release();
            if (slot == null) return result(w, .write, .bad_stateid);
            if (!may_write) {
                // §8.2.5: a valid stateid whose open did not ask for write
                log("  WRITE \"{s}\" with a stateid not open for write -> openmode", .{fh.label()});
                return result(w, .write, .openmode);
            }
            var file = s.export_dir.openWrite(s.io, fh) catch |err| return result(w, .write, switch (err) {
                error.WouldBlock => .delay,
                error.Access => .access,
                error.Stale => .stale,
                else => .serverfault,
            });
            defer file.close(s.io);
            file.writePositionalAll(s.io, data, offset) catch return result(w, .write, .serverfault);
            if (stable != 0) _ = std.posix.system.fsync(file.handle);
            _ = try result(w, .write, .ok);
            try w.word(@intCast(data.len)); // count written
            try w.word(if (stable != 0) 2 else 0); // committed: FILE_SYNC4 or UNSTABLE4
            try w.fixed(&s.writeVerf());
            log("  WRITE \"{s}\" offset {d} -> {d} bytes, {s}", .{ fh.label(), offset, data.len, if (stable != 0) "synced" else "unstable" });
            return .ok;
        }

        /// COMMIT (§18.3): flush a write-behind range to stable storage. A
        /// client that sent UNSTABLE WRITEs, or a synchronous COPY (whose reply
        /// is UNSTABLE, as nfsd's is), commits before it trusts the data: the
        /// Linux client puts a COMMIT in the same compound as every sync COPY
        /// (nfs4_xdr_enc_copy). It compares the returned verifier with the one
        /// the writes gave to tell a server restart from a quiet success. An
        /// offset and count of 0 mean "the whole file".
        fn commitOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
            _ = try r.hyper(); // offset
            _ = try r.word(); // count: 0 means to the end of the file
            const fh = current orelse return result(w, .commit, .nofilehandle);
            if (!s.writable) return result(w, .commit, .rofs);
            var file = s.export_dir.openWrite(s.io, fh) catch |err| return result(w, .commit, switch (err) {
                error.WouldBlock => .delay,
                error.Access => .access,
                error.Stale => .stale,
                else => .serverfault,
            });
            defer file.close(s.io);
            _ = std.posix.system.fsync(file.handle);
            _ = try result(w, .commit, .ok);
            try w.fixed(&s.writeVerf()); // the same verifier WRITE returns
            log("  COMMIT \"{s}\" -> synced", .{fh.label()});
            return .ok;
        }

        /// COPY (RFC 7862 §15.2), intra-server only: the server copies a range
        /// of SAVED_FH (the source) into CURRENT_FH (the destination), so the
        /// bytes never cross the network. nfsd's [OP_COPY] has no
        /// op_get_currentstateid, so COPY takes both stateids literally, not
        /// the compound's current one; barge matches that. The source stateid
        /// may be the anonymous value (§8.2.3), which a READ also accepts.
        fn copyOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, saved: ?Export.Fh, seq: *Sequenced) !Status {
            const src_sid = try readStateid(r);
            const dst_sid = try readStateid(r);
            const src_off = try r.hyper();
            const dst_off = try r.hyper();
            const count = try r.hyper();
            _ = try r.word(); // ca_consecutive
            _ = try r.word(); // ca_synchronous: barge always copies synchronously
            const servers = try r.word(); // ca_source_server<>: empty for intra-server
            const dst = current orelse return result(w, .copy, .nofilehandle);
            const src = saved orelse return result(w, .copy, .nofilehandle);
            if (servers != 0) {
                // a source server was named: this is an inter-server copy, which
                // barge does not do (nfsd refuses it too unless a module option is on)
                log("  COPY with {d} source server(s): inter-server copy -> notsupp", .{servers});
                return result(w, .copy, .notsupp);
            }
            if (!s.writable) return result(w, .copy, .rofs);
            if (src.eql(&dst)) return result(w, .copy, .inval); // §15.2.3: same file
            // the destination stateid must be a write-capable open of CURRENT_FH
            const dsid = resolve(dst_sid, seq) orelse return result(w, .copy, .bad_stateid);
            s.hold();
            const dslot = s.lookupOpen(dsid, dst, seq.clientid);
            const may_write = if (dslot) |sl| (s.opens[sl].?.access & 0x2 != 0) else false;
            s.release();
            if (dslot == null) return result(w, .copy, .bad_stateid);
            if (!may_write) return result(w, .copy, .openmode);
            // the source stateid must be valid for a READ of SAVED_FH: the
            // anonymous value, the bypass value, or one of this client's opens
            const ssid = resolve(src_sid, seq) orelse return result(w, .copy, .bad_stateid);
            const anon = ssid.seqid == 0 and std.mem.allEqual(u8, &ssid.other, 0);
            const bypass = ssid.seqid == 0xffff_ffff and std.mem.allEqual(u8, &ssid.other, 0xff);
            if (!anon and !bypass) {
                s.hold();
                const known = s.lookupOpen(ssid, src, seq.clientid) != null or s.lookupDeleg(ssid, src, seq.clientid) != null;
                s.release();
                if (!known) return result(w, .copy, .bad_stateid);
            }
            var in = s.export_dir.openFile(s.io, src) catch |err| return result(w, .copy, switch (err) {
                error.Access => .access,
                error.Stale => .stale,
                else => .noent,
            });
            defer in.close(s.io);
            var out = s.export_dir.openWrite(s.io, dst) catch |err| return result(w, .copy, switch (err) {
                error.WouldBlock => .delay, // a delegation is being recalled on the destination
                error.Access => .access,
                error.Stale => .stale,
                else => .serverfault,
            });
            defer out.close(s.io);
            const n = s.copyRange(in, out, src_off, dst_off, count) catch return result(w, .copy, .serverfault);
            _ = try result(w, .copy, .ok);
            // write_response4: no callback id (count 0) means the copy finished in
            // this request; the bytes copied; UNSTABLE4, because a synchronous COPY
            // does not commit (nfsd4_init_copy_res) -- the COMMIT the client sends
            // in the same compound does; then the write verifier
            try w.word(0); // wr_callback_id<1>: absent
            try w.hyper(n); // wr_count
            try w.word(0); // wr_committed = UNSTABLE4
            try w.fixed(&s.writeVerf());
            // copy_requirements4: consecutive and synchronous, both true
            try w.word(1);
            try w.word(1);
            log("  COPY \"{s}\" -> \"{s}\", {d} bytes, unstable", .{ src.label(), dst.label(), n });
            return .ok;
        }

        /// Move up to `count` bytes (0, or more than 4 MiB, means copy the 4 MiB
        /// cap) from `in` at `src_off`
        /// to `out` at `dst_off`. copy_file_range(2) on Linux keeps the bytes
        /// in the kernel; everywhere else (the Mac that runs `check`) a
        /// pread/pwrite loop stands in. Returns the bytes copied.
        fn copyRange(s: *Server, in: Io.File, out: Io.File, src_off: u64, dst_off: u64, count: u64) !u64 {
            const cap: u64 = 1 << 22; // nfsd caps one synchronous COPY at 4 MiB (fs/nfsd/vfs.c); the client re-issues COPY for the rest
            var remaining: u64 = if (count == 0 or count > cap) cap else count;
            var so: i64 = @intCast(src_off);
            var doo: i64 = @intCast(dst_off);
            var total: u64 = 0;
            if (builtin.os.tag == .linux) {
                while (remaining > 0) {
                    const want: usize = @intCast(@min(remaining, @as(u64, 1) << 30));
                    const rc = std.os.linux.copy_file_range(in.handle, &so, out.handle, &doo, want, 0);
                    switch (std.posix.errno(rc)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        else => |e| {
                            log("  copy_file_range: {t}", .{e});
                            return error.CopyFailed;
                        },
                    }
                    if (rc == 0) break; // end of source
                    total += rc;
                    remaining -= rc;
                }
                return total;
            }
            var buf: [1 << 16]u8 = undefined;
            while (remaining > 0) {
                const want: usize = @intCast(@min(remaining, buf.len));
                const got = try in.readPositionalAll(s.io, buf[0..want], @intCast(so));
                if (got == 0) break;
                try out.writePositionalAll(s.io, buf[0..got], @intCast(doo));
                so += @intCast(got);
                doo += @intCast(got);
                total += got;
                remaining -= got;
                if (got < want) break; // short read: end of source
            }
            return total;
        }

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
            const client = s.findSession(sessionid) orelse {
                log("  SEQUENCE for session {x}, which no client has -> badsession", .{sessionid[0..4]});
                return result(w, .sequence, .badsession);
            };
            const idle = s.now() - client.renewed;
            if (idle > @as(i64, courtesy_leases) * s.limits.lease) {
                // ten leases of silence: the sweeper has not looked yet, but the state is gone all the same
                s.releaseClient((@intFromPtr(client) - @intFromPtr(&s.clients)) / @sizeOf(?Client), "by a late SEQUENCE", idle);
                log("  SEQUENCE for session {x}, whose client was released -> badsession", .{sessionid[0..4]});
                return result(w, .sequence, .badsession);
            }
            const session = &client.session.?;
            seq.clientid = client.clientid;
            const granted = session.granted;
            if (nops > granted.maxoperations) {
                // §18.36.3: more operations than the session was granted; nfsd checks this before the slot
                log("  SEQUENCE in a compound of {d} ops, {d} granted -> too_many_ops", .{ nops, granted.maxoperations });
                return result(w, .sequence, .too_many_ops);
            }
            if (slotid >= granted.maxrequests) {
                log("  SEQUENCE slot {d} of {d} granted -> badslot", .{ slotid, granted.maxrequests });
                return result(w, .sequence, .badslot);
            }
            const slot = &session.slots[slotid];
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
                s.renew(client); // §8.3: a reply from the cache renews too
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
            s.renew(client); // §18.46.3: SEQUENCE returning NFS4_OK renews the lease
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
            const client = s.findSession(&sessionid) orelse return;
            const slot = &client.session.?.slots[slotid];
            var cw: Xdr.Writer = .{ .buf = &slot.reply };
            if (seq.cachethis or seq.second_op == null) {
                try cw.fixed(body);
            } else {
                try cw.fixed(body[0 .. seq.seq_end - seq.body_at]);
                _ = try result(&cw, seq.second_op.?, .retry_uncached_rep);
                cw.patch(0, @intFromEnum(Status.retry_uncached_rep));
                cw.patch(seq.count_at - seq.body_at, 2);
            }
            slot.len = @intCast(cw.pos);
            slot.state = .done;
        }

        /// The compound failed after its SEQUENCE, so there is no reply to
        /// keep: give the slot back as it was before this request.
        fn forgetSlot(s: *Server, sessionid: [16]u8, slotid: u32) void {
            s.hold();
            defer s.release();
            // Destroyed while the compound ran: there is no slot to give back.
            const client = s.findSession(&sessionid) orelse return;
            const slot = &client.session.?.slots[slotid];
            slot.seq -%= 1;
            slot.state = .idle;
        }

        fn hold(s: *Server) void {
            s.mutex.lockUncancelable(s.io);
        }

        fn release(s: *Server) void {
            s.mutex.unlock(s.io);
        }
    };
};
// ---------------------------------------------------------------- the export

/// One directory, served read-only. A filehandle is the filesystem's own
/// handle for the file, signed with a key only barge has, and a path is only
/// ever a label in the log.
const Export = struct {
    dir: Io.Dir,
    name: []const u8,
    /// The SipHash-2-4 key every handle is signed with, from barge.key.
    key: [16]u8,
    /// The export directory's handle, and the path the kernel has for it,
    /// which every path barge is shown later must start with.
    root: Fh = .{},
    prefix: [1024]u8 = undefined,
    prefix_len: usize = 0,
    /// macOS: the filesystem the export is on, for fsgetpath.
    fsid: [2]i32 = .{ 0, 0 },

    const Fh = struct {
        buf: [max_len]u8 = undefined,
        len: u8 = 0,
        /// The path below the export the handle had when barge last
        /// resolved it, for the log only.
        text: [max_label]u8 = undefined,
        text_len: u8 = 0,

        const max_len = 128; // NFS4_FHSIZE
        const tag_len = 8;
        const max_label = 96;

        /// The handle as sent on the wire: the kernel's handle type in one
        /// byte, the kernel's handle, and the tag.
        fn wire(fh: *const Fh) []const u8 {
            return fh.buf[0..fh.len];
        }

        fn label(fh: *const Fh) []const u8 {
            return fh.text[0..fh.text_len];
        }

        /// Equal handles name one inode, through every name it has.
        fn eql(a: *const Fh, b: *const Fh) bool {
            return std.mem.eql(u8, a.wire(), b.wire());
        }

        /// The label: `dir` and `name` joined, or `dir` alone when `name` is
        /// empty, cut to max_label bytes.
        fn setLabel(fh: *Fh, dir: []const u8, name: []const u8) void {
            const sep: []const u8 = if (name.len == 0 or std.mem.eql(u8, dir, "/")) "" else "/";
            var at: usize = 0;
            for ([_][]const u8{ dir, sep, name }) |part| {
                const n = @min(part.len, max_label - at);
                @memcpy(fh.text[at..][0..n], part[0..n]);
                at += n;
            }
            fh.text_len = @intCast(at);
        }
    };

    fn validName(name: []const u8) bool {
        if (name.len == 0) return false;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        return std.mem.indexOfAny(u8, name, "/\x00") == null;
    }

    const Tag = std.crypto.auth.siphash.SipHash64(2, 4);

    /// struct file_handle from name_to_handle_at(2), with room for the
    /// largest kernel handle that fits once the type byte and the tag are
    /// added.
    const KernelHandle = extern struct {
        bytes: u32,
        kind: i32,
        fid: [Fh.max_len - 1 - Fh.tag_len]u8,
    };

    /// The filehandle for a kernel handle: its type, its bytes, and a
    /// SipHash-2-4 of the two under barge's key.
    fn sign(e: *const Export, kind: u8, fid: []const u8) Fh {
        var fh: Fh = .{ .len = @intCast(1 + fid.len + Fh.tag_len) };
        fh.buf[0] = kind;
        @memcpy(fh.buf[1..][0..fid.len], fid);
        Tag.create(fh.buf[1 + fid.len ..][0..Fh.tag_len], fh.buf[0 .. 1 + fid.len], &e.key);
        return fh;
    }

    /// A filehandle from the wire. One of the wrong size is malformed; one
    /// whose tag is not the one barge would write is not barge's.
    fn decode(e: *const Export, raw: []const u8) error{ BadHandle, Forged }!Fh {
        if (raw.len < 1 + 4 + Fh.tag_len or raw.len > Fh.max_len) return error.BadHandle;
        const body = raw[0 .. raw.len - Fh.tag_len];
        var tag: [Fh.tag_len]u8 = undefined;
        Tag.create(&tag, body, &e.key);
        if (!std.crypto.timing_safe.eql([Fh.tag_len]u8, tag, raw[body.len..][0..Fh.tag_len].*)) return error.Forged;
        var fh: Fh = .{ .len = @intCast(raw.len) };
        @memcpy(fh.buf[0..raw.len], raw);
        return fh;
    }

    fn check(errno: std.posix.E) !void {
        return switch (errno) {
            .SUCCESS => {},
            .NOENT => error.NoEnt,
            .NOTDIR => error.NotDir,
            .ACCES, .PERM => error.Access,
            .AGAIN => error.WouldBlock,
            .EXIST => error.Exist,
            .STALE => error.Stale,
            .LOOP => error.Symlink,
            .OVERFLOW => error.HandleTooBig,
            else => |other| std.posix.unexpectedErrno(other),
        };
    }

    /// The handle for `name` in the directory `dirfd`, or for `dirfd`
    /// itself when `name` is "". A symlink gets a handle of its own.
    fn handleAt(e: *const Export, dirfd: i32, name: [*:0]const u8) !Fh {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var h: KernelHandle = .{ .bytes = @sizeOf(@FieldType(KernelHandle, "fid")), .kind = 0, .fid = undefined };
            var mount_id: i32 = 0;
            const flags: u32 = if (name[0] == 0) linux.AT.EMPTY_PATH else 0;
            try check(linux.errno(linux.name_to_handle_at(dirfd, name, @ptrCast(&h), &mount_id, flags)));
            if (h.kind < 0 or h.kind > 255) return error.HandleTooBig;
            return e.sign(@intCast(h.kind), h.fid[0..h.bytes]);
        }
        // macOS has no name_to_handle_at; the inode number is the handle,
        // and fsgetpath turns it back into a path
        const st = try statAt(dirfd, name);
        var ino: [8]u8 = undefined;
        std.mem.writeInt(u64, &ino, st.ino, .little);
        return e.sign(0, &ino);
    }

    extern "c" fn fsgetpath(buf: [*]u8, size: usize, fsid: *const [2]i32, obj_id: u64) isize;

    const How = enum { look, read, write, list };

    /// A descriptor on the file `fh` names, found by its handle and not by
    /// a path. On Linux that is open_by_handle_at against the export's
    /// filesystem, with O_PATH to look, which needs no permission on the file
    /// and works on a symlink. On macOS it is the path fsgetpath gives for
    /// the inode, which has to be inside the export.
    fn resolve(e: *const Export, fh: *const Fh, how: How) !i32 {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var h: KernelHandle = .{ .bytes = fh.len - 1 - Fh.tag_len, .kind = fh.buf[0], .fid = undefined };
            @memcpy(h.fid[0..h.bytes], fh.buf[1..][0..h.bytes]);
            const flags: linux.O = switch (how) {
                .look => .{ .PATH = true, .CLOEXEC = true },
                .read => .{ .CLOEXEC = true },
                .write => .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true },
                .list => .{ .DIRECTORY = true, .CLOEXEC = true },
            };
            const rc = linux.syscall3(.open_by_handle_at, @as(usize, @bitCast(@as(isize, e.dir.handle))), @intFromPtr(&h), @as(u32, @bitCast(flags)));
            try check(linux.errno(rc));
            return @intCast(rc);
        }
        if (fh.len != 1 + 8 + Fh.tag_len or fh.buf[0] != 0) return error.Stale;
        var path: [1024]u8 = undefined;
        const n = fsgetpath(&path, path.len, &e.fsid, std.mem.readInt(u64, fh.buf[1..9], .little));
        if (n <= 0) return error.Stale;
        if (e.below(std.mem.sliceTo(&path, 0)) == null) return error.Stale;
        const flags: std.c.O = switch (how) {
            .look => .{ .SYMLINK = true, .CLOEXEC = true },
            .read => .{ .NOFOLLOW = true, .CLOEXEC = true },
            .write => .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true },
            .list => .{ .DIRECTORY = true, .CLOEXEC = true },
        };
        const fd = std.c.open(@ptrCast(&path), flags);
        if (fd < 0) try check(std.posix.errno(fd));
        return fd;
    }

    fn close(fd: i32) void {
        _ = std.posix.system.close(fd);
    }

    /// PATH_MAX. A target that fills the buffer may have been cut off.
    const link_max = 4096;

    /// The target of the symlink `fh` names (Part 3's READLINK, kept from the
    /// repository): readlinkat on the O_PATH descriptor the handle opens on
    /// Linux, readlink of the path the kernel has for it on macOS.
    fn readlink(e: *const Export, fh: Fh, buf: *[link_max]u8) error{ NameTooLong, NoEnt, Access, Inval, Io, Stale }![]const u8 {
        const fd = e.resolve(&fh, .look) catch |err| return switch (err) {
            error.NoEnt => error.NoEnt,
            error.Access => error.Access,
            error.Stale => error.Stale,
            else => error.Inval,
        };
        defer close(fd);
        const rc: usize = if (builtin.os.tag == .linux)
            std.os.linux.readlinkat(fd, "", buf, buf.len)
        else blk: {
            var path: [1024]u8 = undefined;
            const p = pathOf(fd, &path) orelse return error.Stale;
            var z: [1025]u8 = undefined;
            @memcpy(z[0..p.len], p);
            z[p.len] = 0;
            break :blk @as(usize, @bitCast(@as(isize, std.c.readlink(@ptrCast(&z), buf, buf.len))));
        };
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

    /// The path the kernel has for `fd` now: /proc/self/fd on Linux,
    /// F_GETPATH on macOS.
    fn pathOf(fd: i32, buf: *[1024]u8) ?[]const u8 {
        if (builtin.os.tag == .linux) {
            var link: [32]u8 = undefined;
            const z = std.mem.printSentinel(&link, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
            const n = std.os.linux.readlink(z, buf, buf.len);
            if (std.os.linux.errno(n) != .SUCCESS) return null;
            return buf[0..n];
        }
        if (std.c.fcntl(fd, std.c.F.GETPATH, buf) < 0) return null;
        return std.mem.sliceTo(buf, 0);
    }

    /// `path` below the export, "/" for the export itself, or null when it
    /// is not inside the export.
    fn below(e: *const Export, path: []const u8) ?[]const u8 {
        const prefix = e.prefix[0..e.prefix_len];
        if (!std.mem.startsWith(u8, path, prefix)) return null;
        if (path.len == prefix.len) return "/";
        if (path[prefix.len] != '/') return null;
        return path[prefix.len..];
    }

    /// The label for `fh`, from the descriptor `fd` on it. A file the kernel
    /// found by handle with nothing in the dentry cache has no parent, and
    /// /proc/self/fd names it "/"; the label is then its inode number.
    fn describe(e: *const Export, fh: *Fh, fd: i32, ino: u64) void {
        var buf: [1024]u8 = undefined;
        if (pathOf(fd, &buf)) |path| if (e.below(path)) |rest| return fh.setLabel(rest, "");
        var num: [24]u8 = undefined;
        fh.setLabel(std.fmt.bufPrint(&num, "inode {d}", .{ino}) catch "?", "");
    }

    /// The export: its handle and the path every other must start with.
    fn init(dir: Io.Dir, name: []const u8, key: [16]u8) !Export {
        var e: Export = .{ .dir = dir, .name = name, .key = key };
        var buf: [1024]u8 = undefined;
        const path = pathOf(dir.handle, &buf) orelse return error.NoPath;
        @memcpy(e.prefix[0..path.len], path);
        e.prefix_len = path.len;
        if (builtin.os.tag != .linux) {
            var fs: Statfs = undefined;
            if (fstatfs(dir.handle, &fs) != 0) return error.NoFsid;
            e.fsid = fs.fsid;
        }
        e.root = try e.handleAt(dir.handle, "");
        e.root.setLabel("/", "");
        return e;
    }

    /// macOS's struct statfs, as far as f_fsid, and the rest of its 2,168 bytes.
    const Statfs = extern struct { bsize: u32, iosize: i32, blocks: u64, bfree: u64, bavail: u64, files: u64, ffree: u64, fsid: [2]i32, rest: [2112]u8 };
    extern "c" fn fstatfs(fd: c_int, buf: *Statfs) c_int;

    /// The handle for `name` in the directory `dir`.
    fn child(e: *const Export, dir: Fh, name: []const u8) !Fh {
        if (!validName(name)) return error.BadName;
        var z: [256]u8 = undefined;
        if (name.len >= z.len) return error.NameTooLong;
        @memcpy(z[0..name.len], name);
        z[name.len] = 0;
        const fd = try e.resolve(&dir, .look);
        defer close(fd);
        var fh = try e.handleAt(fd, @ptrCast(&z));
        fh.setLabel(dir.label(), name);
        return fh;
    }

    /// The directory above `fh`, or null at the export's root. The kernel
    /// gives every directory it finds by handle a path, and a parent whose
    /// path is not inside the export is refused.
    fn parent(e: *const Export, fh: Fh) !?Fh {
        if (fh.eql(&e.root)) return null;
        const fd = try e.resolve(&fh, .look);
        defer close(fd);
        const up: i32 = if (builtin.os.tag == .linux) blk: {
            const rc = std.os.linux.openat(fd, "..", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
            try check(std.os.linux.errno(rc));
            break :blk @intCast(rc);
        } else blk: {
            const rc = std.c.openat(fd, "..", .{ .DIRECTORY = true, .CLOEXEC = true });
            if (rc < 0) try check(std.posix.errno(rc));
            break :blk rc;
        };
        defer close(up);
        var buf: [1024]u8 = undefined;
        const rest = e.below(pathOf(up, &buf) orelse return error.Stale) orelse return error.Outside;
        var p = try e.handleAt(up, "");
        p.setLabel(rest, "");
        return p;
    }

    /// PUTFH's check: the inode the handle names, if it still has a name.
    /// An inode that is still open somewhere, as a delegated file is in
    /// barge, outlives its last name, and open_by_handle_at still finds it;
    /// a link count of 0 is NFS4ERR_STALE as surely as ESTALE is.
    fn find(e: *const Export, fh: *Fh) !Stat {
        const fd = try e.resolve(fh, .look);
        defer close(fd);
        const st = try statAt(fd, "");
        if (st.nlink == 0) return error.Unlinked;
        e.describe(fh, fd, st.ino);
        return st;
    }

    const Stat = struct {
        kind: enum { file, directory, symlink, other },
        ino: u64,
        mode: u32,
        nlink: u32,
        uid: u32,
        gid: u32,
        size: u64,
        atime: Time,
        mtime: Time,
        ctime: Time,

        const Time = struct { sec: i64, nsec: u32 };

        /// The change attribute: the inode's change time in nanoseconds, which
        /// is time_metadata (§5.8.1.4), as Part 2 chose.
        fn change(st: Stat) u64 {
            return @as(u64, @intCast(st.ctime.sec)) * std.time.ns_per_s + st.ctime.nsec;
        }
    };

    /// The kernel's own stat record. std's File.Stat has no uid or gid, and
    /// the Linux build links no libc, so on Linux this is the ARM EABI
    /// `struct stat64` and the fstatat64 syscall; elsewhere it is libc's
    /// fstatat.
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
        const fd = try e.resolve(&fh, .look);
        defer close(fd);
        return statAt(fd, "");
    }

    /// `name` in the directory `dirfd`, not following a symlink, or `dirfd`
    /// itself when `name` is "": fstatat64 with AT_EMPTY_PATH, which works
    /// on an O_PATH descriptor.
    fn statAt(dirfd: i32, name: [*:0]const u8) !Stat {
        var st: Raw = undefined;
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.syscall4(.fstatat64, @as(usize, @bitCast(@as(isize, dirfd))), @intFromPtr(name), @intFromPtr(&st), if (name[0] == 0) 0x1100 else 0x100) // AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW
        else if (name[0] == 0)
            std.c.fstat(dirfd, &st)
        else
            std.c.fstatat(dirfd, name, &st, std.c.AT.SYMLINK_NOFOLLOW);
        try check(std.posix.errno(rc));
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
            .atime = if (builtin.os.tag == .linux) .{ .sec = st.atime, .nsec = st.atime_nsec } else time(st.atime()),
            .mtime = if (builtin.os.tag == .linux) .{ .sec = st.mtime, .nsec = st.mtime_nsec } else time(st.mtime()),
            .ctime = if (builtin.os.tag == .linux) .{ .sec = st.ctime, .nsec = st.ctime_nsec } else time(st.ctime()),
        };
    }

    fn time(ts: std.c.timespec) Stat.Time {
        return .{ .sec = @intCast(ts.sec), .nsec = @intCast(ts.nsec) };
    }

    fn openFile(e: *const Export, io: Io, fh: Fh) !Io.File {
        _ = io;
        return .{ .handle = try e.resolve(&fh, .read), .flags = .{ .nonblocking = false } };
    }

    /// A descriptor on `fh` open for writing. O_NONBLOCK so that opening an
    /// inode barge has delegated fails with EWOULDBLOCK rather than blocking
    /// on the lease break; the caller maps that to NFS4ERR_DELAY.
    fn openWrite(e: *const Export, io: Io, fh: Fh) !Io.File {
        _ = io;
        return .{ .handle = try e.resolve(&fh, .write), .flags = .{ .nonblocking = false } };
    }

    /// Create `name` in directory `dir` (O_CREAT, 0644) and return its handle,
    /// openat from the directory's descriptor. `exclusive` adds O_EXCL, so a
    /// name already there is EEXIST (error.Exist -> NFS4ERR_EXIST), which the
    /// GUARDED and EXCLUSIVE create modes want; UNCHECKED (exclusive false)
    /// opens an existing name instead.
    fn createChild(e: *const Export, dir: Fh, name: []const u8, exclusive: bool) !Fh {
        if (!validName(name)) return error.BadName;
        var z: [256]u8 = undefined;
        if (name.len >= z.len) return error.NameTooLong;
        @memcpy(z[0..name.len], name);
        z[name.len] = 0;
        const dirfd = try e.resolve(&dir, .list);
        defer close(dirfd);
        if (builtin.os.tag == .linux) {
            const rc = std.os.linux.openat(dirfd, @ptrCast(&z), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = exclusive, .CLOEXEC = true }, 0o644);
            try check(std.os.linux.errno(rc));
            close(@intCast(rc));
        } else {
            const rc = std.c.openat(dirfd, @ptrCast(&z), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = exclusive, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
            if (rc < 0) try check(std.posix.errno(rc));
            close(rc);
        }
        var fh = try e.handleAt(dirfd, @ptrCast(&z));
        fh.setLabel(dir.label(), name);
        return fh;
    }

    fn open(e: *const Export, io: Io, fh: Fh) !Io.Dir {
        _ = io;
        return .{ .handle = try e.resolve(&fh, .list) };
    }
};

/// The key barge signs handles with: 16 bytes in barge.key, in the directory
/// barge runs from, which is not the export, made 0600 on the first run and
/// kept. A new key makes every handle a client holds stale.
fn loadKey(io: Io) ![16]u8 {
    var key: [16]u8 = undefined;
    const cwd = Io.Dir.cwd();
    if (cwd.openFile(io, "barge.key", .{})) |file| {
        defer file.close(io);
        if (try file.readPositionalAll(io, &key, 0) != key.len) return error.ShortKey;
        return key;
    } else |err| if (err != error.FileNotFound) return err;
    try io.randomSecure(&key);
    const file = try cwd.createFile(io, "barge.key", .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writePositionalAll(io, &key, 0);
    return key;
}

/// The lease in barge.deny, if the last instance left one there.
fn denyRecorded(io: Io) !?u32 {
    const file = Io.Dir.cwd().openFile(io, "barge.deny", .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    var buf: [16]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    return std.fmt.parseInt(u32, std.mem.trimEnd(u8, buf[0..n], "\n"), 10) catch 90;
}

/// The clients the last instance recorded, in barge.clients beside barge.key.
/// The first start makes the directory.
fn countRecords(io: Io) !u32 {
    const cwd = Io.Dir.cwd();
    cwd.createDir(io, Nfs4.Server.records_dir, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    var dir = try cwd.openDir(io, Nfs4.Server.records_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: u32 = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

/// The attributes this server answers, by their numbers in RFC 8881 §5.6/§5.7.
const Attrs = struct {
    const supported = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 16, 17, 18, 19, 20, 25, 26, 27, 28, 29, 30, 31, 33, 34, 35, 36, 37, 41, 47, 52, 53, 55, 75 };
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
    fn write(w: *Xdr.Writer, requested: Bitmap, fh: Export.Fh, st: Export.Stat, limits: Nfs4.Limits) !u32 {
        var scratch: [1024]u8 = undefined;
        var v: Xdr.Writer = .{ .buf = &scratch };
        var answered: Bitmap = .{};
        var n: u32 = 0;
        for (supported) |bit| {
            if (!requested.has(bit)) continue;
            try value(&v, bit, fh, st, limits);
            answered.set(bit);
            n += 1;
        }
        try answered.write(w);
        try w.bytes(v.written());
        return n;
    }

    /// The fattr4 of an entry READDIR lists but cannot describe: attribute
    /// 11 alone, its value the reason (RFC 8881 §18.23.3).
    fn writeError(w: *Xdr.Writer, status: Nfs4.Status) !void {
        var only: Bitmap = .{};
        only.set(11);
        try only.write(w);
        var reason: [4]u8 = undefined;
        std.mem.writeInt(u32, &reason, @intFromEnum(status), .big);
        try w.bytes(&reason);
    }

    fn value(v: *Xdr.Writer, bit: u8, fh: Export.Fh, st: Export.Stat, limits: Nfs4.Limits) !void {
        switch (bit) {
            0 => try supported_bitmap.write(v), // supported_attrs
            1 => try v.word(switch (st.kind) { // type: nfs_ftype4
                .file => 1,
                .directory => 2,
                .symlink => 5,
                .other => 7, // NF4SOCK, the least wrong of the rest
            }),
            2 => try v.word(0), // fh_expire_type: FH4_PERSISTENT
            3 => try v.hyper(st.change()),
            4 => try v.hyper(st.size),
            5 => try v.word(1), // link_support
            6 => try v.word(0), // symlink_support
            7 => try v.word(0), // named_attr
            8 => { // fsid
                try v.hyper(0x6261_7267); // "barg"
                try v.hyper(0);
            },
            9 => try v.word(1), // unique_handles: true, one handle per inode
            10 => try v.word(limits.lease),
            11 => try v.word(0), // rdattr_error: NFS4_OK, except in a READDIR entry that failed
            13 => try v.word(0), // aclsupport: none
            16 => try v.word(0), // case_insensitive
            17 => try v.word(1), // case_preserving
            18 => try v.word(1), // chown_restricted
            19 => try v.bytes(fh.wire()), // filehandle
            20 => try v.hyper(st.ino), // fileid
            25 => try v.word(0), // hidden
            26 => try v.word(1), // homogeneous
            27 => try v.hyper(1 << 63), // maxfilesize
            28 => try v.word(1), // maxlink
            29 => try v.word(255), // maxname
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
            47 => try nfstime(v, st.atime), // time_access
            52 => try nfstime(v, st.ctime), // time_metadata
            53 => try nfstime(v, st.mtime), // time_modify
            55 => try v.hyper(st.ino), // mounted_on_fileid
            75 => try v.word(0), // suppattr_exclcreat: an empty bitmap
            else => unreachable,
        }
    }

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
// ---------------------------------------------------------------- the daemon

/// Which worker a log line comes from: 0 is the thread that accepts
/// connections, 1 and up are the workers of a connection.
threadlocal var worker_id: u32 = 0;

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[{d}] " ++ fmt ++ "\n", .{worker_id} ++ args);
}

/// Answer one RPC record into `w`: the reply header, then the procedure's result.
fn answer(server: *Nfs4.Server, record: []u8, w: *Xdr.Writer, conn: *Connection) !?Nfs4.Trailer {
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
    } else switch (@as(Nfs4.Proc, @enumFromInt(call.proc))) {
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
                    try w.word(@intFromEnum(Rpc.AcceptStat.garbage_args));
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

/// One TCP connection: a reader and a writer, each behind a mutex, and the
/// workers that take turns reading the next record and answer it in buffers
/// of their own.
/// Request-and-reply buffers shared by every connection: one queue of free
/// buffers, `count` in all. A worker takes one for the length of a request
/// (Part 4, exercise 4).
const Pool = struct {
    queue: Io.Queue([]u8),
    slots: [][]u8,
    slab: []u8,

    fn init(server: *const Nfs4.Server, count: u32) !*Pool {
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
            if (record.len >= 8 and std.mem.readInt(u32, record[4..8], .big) == @intFromEnum(Rpc.MsgType.reply)) {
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
    /// header vector, so a READ is one system call (Part 5, exercise 1). `len`
    /// goes in as the bytes of file wanted and comes back as the bytes sent
    /// *including* the header, so the header's share is taken off first. A
    /// blocking socket sends everything unless a signal interrupts it, in
    /// which case `len` still says how far it got. Returns the file bytes sent.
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
            // The file ended early only if a call that had nothing left of the
            // header to send moved no file bytes. A call that finishes a large
            // header (a megabyte of READ results ahead of a trailer) may stop
            // right there and send the file on the next one.
            if (rc == 0 and got == 0 and h == 0) break;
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

/// nfsd calls its sweeper the laundromat. Every third of a lease, release
/// what clients that fell silent for a whole lease were holding.
fn laundromat(io: Io, server: *Nfs4.Server) void {
    while (true) {
        // a third of a lease, and at most 10 s, so that a lease break whose
        // signal was lost waits at most that long for sweepDelegs
        io.sleep(.fromSeconds(@min(10, @max(1, server.limits.lease / 3))), .awake) catch return;
        server.hold();
        _ = server.expire();
        if (Nfs4.delegations) server.sweepDelegs();
        server.sweepDeny();
        server.purgeRecords();
        server.release();
    }
}

/// The kernel says a lease is broken with lease_signal, which main blocks in
/// every thread so that it waits in a signalfd, and that an inode changed
/// with an inotify event. This thread waits on both and starts the recalls.
fn recaller(server: *Nfs4.Server, signals: i32) void {
    const linux = std.os.linux;
    var fds = [_]linux.pollfd{
        .{ .fd = signals, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = server.notify, .events = linux.POLL.IN, .revents = 0 },
    };
    while (true) {
        const ready = linux.poll(&fds, fds.len, -1);
        if (linux.errno(ready) == .INTR) continue;
        if (linux.errno(ready) != .SUCCESS) return log("recaller: {t}", .{linux.errno(ready)});
        if (fds[0].revents != 0) {
            var info: linux.signalfd_siginfo = undefined;
            const n = linux.read(signals, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo));
            if (linux.errno(n) == .SUCCESS) {
                server.hold();
                server.leaseBroken(info.fd);
                server.release();
            }
        }
        if (fds[1].revents != 0) {
            var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
            const n = linux.read(server.notify, &buf, buf.len);
            if (linux.errno(n) != .SUCCESS) continue;
            server.hold();
            defer server.release();
            var at: usize = 0;
            while (at < n) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[at]));
                at += @sizeOf(linux.inotify_event) + ev.len;
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) {
                    log("inotify: the event queue overflowed; checking every delegation", .{});
                    server.sweepDelegs();
                } else if (ev.mask & linux.IN.MOVE_SELF != 0) {
                    server.fileChanged(ev.wd, "was renamed");
                } else if (ev.mask & linux.IN.ATTRIB != 0) {
                    server.fileChanged(ev.wd, "had its links, mode or times changed");
                }
                // IN_IGNORED: a watch freeDeleg removed; nothing to do
            }
        }
    }
}

fn connection(io: Io, server: *Nfs4.Server, pool: *Pool, stream: Io.net.Stream, workers: u32) void {
    var c: Connection = .{ .io = io, .server = server, .pool = pool, .stream = stream, .reader = undefined, .writer = undefined };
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
fn listen(addr: Io.net.IpAddress) !Io.net.Server {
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

pub fn main(init: std.process.Init.Minimal) !void {
    // Before any thread exists, so every thread inherits the mask.
    const signals: i32 = if (Nfs4.delegations) blk: {
        const linux = std.os.linux;
        var set = linux.sigemptyset();
        linux.sigaddset(&set, @enumFromInt(Nfs4.lease_signal));
        _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
        break :blk @intCast(linux.signalfd(-1, &set, linux.SFD.CLOEXEC));
    } else -1;
    var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var port: u16 = 20490;
    var export_path: []const u8 = ".";
    var workers: u32 = 4;
    var limits: Nfs4.Limits = .{};
    var writable = false;
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |arg| port = try std.fmt.parseInt(u16, arg, 10);
    if (args.next()) |arg| export_path = arg;
    if (args.next()) |arg| workers = @max(1, try std.fmt.parseInt(u32, arg, 10));
    if (args.next()) |arg| limits.slots = @min(@max(1, try std.fmt.parseInt(u32, arg, 10)), Nfs4.Server.max_slots);
    if (args.next()) |arg| limits.lease = @max(1, try std.fmt.parseInt(u32, arg, 10));
    if (args.next()) |arg| writable = !std.mem.eql(u8, arg, "0");
    var buffers: u32 = 0; // shared request/reply buffers (Part 4, exercise 4); 0 = one per worker
    if (args.next()) |arg| buffers = @max(1, try std.fmt.parseInt(u32, arg, 10));

    const now = Io.Clock.Timestamp.now(io, .real);
    const seconds: u64 = @intCast(@divTrunc(now.raw.nanoseconds, std.time.ns_per_s));
    const export_dir = try Io.Dir.cwd().openDir(io, export_path, .{ .iterate = true });
    const key = try loadKey(io);
    var server: Nfs4.Server = .{
        .limits = limits,
        .boot = seconds & 0xffff_ffff,
        .io = io,
        .export_dir = try Export.init(export_dir, export_path, key),
        .writable = writable,
    };
    if (Nfs4.delegations) server.notify = @intCast(std.os.linux.inotify_init1(std.os.linux.IN.CLOEXEC));
    const pool = try Pool.init(&server, if (buffers == 0) workers else buffers);
    const recorded = try denyRecorded(io);
    server.deny_grace = recorded != null;
    server.deny_recorded = recorded != null;
    server.reclaimers = try countRecords(io);
    server.purged = server.reclaimers == 0;
    const grace: u32 = if (server.reclaimers == 0) 0 else @max(limits.lease, recorded orelse 0);
    server.grace_end = server.now() + grace;

    const addr = try Io.net.IpAddress.parse("0.0.0.0", port);
    var listener = try listen(addr);
    defer listener.deinit(io);
    log("barge: NFSv4.1 and 4.2 on {f}, exporting \"{s}\" {s}, granting up to {d}-byte requests and replies, {d} slots, {d} workers per connection, {d} shared buffers, {d} s lease, read delegations {s}", .{ addr, export_path, if (writable) "read-write" else "read-only", limits.max_request, limits.slots, workers, pool.slots.len, limits.lease, if (Nfs4.delegations) "on" else "off" });
    if (server.reclaimers == 0)
        log("no client from the last instance to wait for: no grace period", .{})
    else
        log("grace period {d} s for the last instance's {d} client(s): reclaims, and {s}", .{ grace, server.reclaimers, if (recorded != null) "no new opens (barge.deny is here)" else "new opens that do not deny reads" });
    var connections: Io.Group = .init;
    try connections.concurrent(io, laundromat, .{ io, &server });
    if (Nfs4.delegations) try connections.concurrent(io, recaller, .{ &server, signals });
    while (true) {
        const stream = try listener.accept(io);
        log("connection from {f}", .{stream.socket.address});
        connections.concurrent(io, connection, .{ io, &server, pool, stream, workers }) catch |err| {
            log("connection error: {t}", .{err});
            stream.close(io);
        };
    }
}

// ---------------------------------------------------------------------------
// Tests. The repository's tests from Parts 3-6 and their exercises, carried
// onto the Part 13 code. The ones about path handles, statfs attributes and
// an open's own descriptor are gone with the designs they tested: Part 10
// made handles the kernel's, and an OPEN no longer holds a file.

/// A server with one client that has one session, as CREATE_SESSION leaves it.
fn testSession(server: *Nfs4.Server, sid: [16]u8, maxops: u32) void {
    const granted: Nfs4.ChannelAttrs = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 0, .maxoperations = maxops, .maxrequests = 64, .rdma_ird = null };
    server.clients[0] = .{ .verifier = @splat(0), .owner = undefined, .owner_len = 0, .clientid = 1, .create_seq = 2, .renewed = server.now(), .reclaimed = true, .session = .{ .id = sid, .clientid = 1, .granted = granted, .csr_flags = 0, .back_attrs = granted } };
}

/// The connection a test compound arrives on: nothing in these tests reaches the socket.
fn testConn(server: *Nfs4.Server) Connection {
    return .{ .io = server.io, .server = server, .pool = undefined, .stream = undefined, .reader = undefined, .writer = undefined };
}

fn testExport(dir: Io.Dir) !Export {
    return Export.init(dir, ".", @splat(0));
}

fn testCall(args: []const u8) Rpc.Call {
    return .{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = args };
}

/// The next sequence id on slot 0 of the test session.
fn nextSeq(server: *Nfs4.Server) u32 {
    return server.clients[0].?.session.?.slots[0].seq +% 1;
}

test "a SEQUENCE that is not first gets NFS4ERR_SEQUENCE_POS and stops the compound" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = try testExport(tmp.dir) };
    testSession(&server, sid, 8);
    var conn = testConn(&server);

    var args_buf: [256]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("two_sequence");
    try a.word(1);
    try a.word(3);
    for (0..2) |_| {
        try a.word(@intFromEnum(Nfs4.Op.sequence));
        try a.fixed(&sid);
        for ([_]u32{ 1, 0, 0, 0 }) |v| try a.word(v);
    }
    try a.word(@intFromEnum(Nfs4.Op.reclaim_complete));
    try a.word(0);

    var out_buf: [256]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(testCall(a.written()), &w, &conn);

    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(@intFromEnum(Nfs4.Status.sequence_pos), try r.word());
    try std.testing.expectEqualStrings("two_sequence", try r.bytes());
    try std.testing.expectEqual(2, try r.word());
    try std.testing.expectEqual(@intFromEnum(Nfs4.Op.sequence), try r.word());
    try std.testing.expectEqual(@intFromEnum(Nfs4.Status.ok), try r.word());
    _ = try r.fixed(16 + 5 * 4);
    try std.testing.expectEqual(@intFromEnum(Nfs4.Op.sequence), try r.word());
    try std.testing.expectEqual(@intFromEnum(Nfs4.Status.sequence_pos), try r.word());
    try std.testing.expectEqual(0, r.remaining());
}

test "a first op that does not start a compound gets NFS4ERR_OP_NOT_IN_SESSION and does not run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = try testExport(tmp.dir) };
    testSession(&server, @splat(0xab), 8);
    var conn = testConn(&server);

    var args_buf: [64]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("putrootfh");
    try a.word(1);
    try a.word(2);
    try a.word(@intFromEnum(Nfs4.Op.putrootfh));
    try a.word(@intFromEnum(Nfs4.Op.getfh));

    var out_buf: [64]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(testCall(a.written()), &w, &conn);

    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(@intFromEnum(Nfs4.Status.op_not_in_session), try r.word());
    try std.testing.expectEqualStrings("putrootfh", try r.bytes());
    try std.testing.expectEqual(1, try r.word());
    try std.testing.expectEqual(@intFromEnum(Nfs4.Op.putrootfh), try r.word());
    try std.testing.expectEqual(@intFromEnum(Nfs4.Status.op_not_in_session), try r.word());
    try std.testing.expectEqual(0, r.remaining());
}

test "more operations than the granted ca_maxoperations gets NFS4ERR_TOO_MANY_OPS on the SEQUENCE and nothing runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = try testExport(tmp.dir) };
    testSession(&server, sid, 3);
    var conn = testConn(&server);

    // Three operations fit; four do not.
    for ([_]u32{ 3, 4 }) |nops| {
        var args_buf: [256]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args_buf };
        try a.bytes("ops");
        try a.word(1);
        try a.word(nops);
        try a.word(@intFromEnum(Nfs4.Op.sequence));
        try a.fixed(&sid);
        try a.word(nextSeq(&server));
        for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
        try a.word(@intFromEnum(Nfs4.Op.putrootfh));
        for (0..nops - 2) |_| try a.word(@intFromEnum(Nfs4.Op.getfh));

        var out_buf: [512]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &out_buf };
        _ = try server.compound(testCall(a.written()), &w, &conn);

        var r: Xdr.Reader = .{ .buf = w.written() };
        if (nops <= 3) {
            try std.testing.expectEqual(@intFromEnum(Nfs4.Status.ok), try r.word());
            try std.testing.expectEqualStrings("ops", try r.bytes());
            try std.testing.expectEqual(3, try r.word());
        } else {
            try std.testing.expectEqual(@intFromEnum(Nfs4.Status.too_many_ops), try r.word());
            try std.testing.expectEqualStrings("ops", try r.bytes());
            try std.testing.expectEqual(1, try r.word());
            try std.testing.expectEqual(@intFromEnum(Nfs4.Op.sequence), try r.word());
            try std.testing.expectEqual(@intFromEnum(Nfs4.Status.too_many_ops), try r.word());
            try std.testing.expectEqual(0, r.remaining());
        }
    }
}

test "a retry of a slot's sequence id with other arguments gets NFS4ERR_SEQ_FALSE_RETRY, an identical one gets the cached reply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = try testExport(tmp.dir) };
    testSession(&server, sid, 8);
    var conn = testConn(&server);

    const first_seq = nextSeq(&server);
    // (extra ops after PUTROOTFH, expected status of the whole compound, same sequence id as the first)
    const Case = struct { getfhs: u32, status: Nfs4.Status };
    var first_reply: [512]u8 = undefined;
    var first_len: usize = 0;
    for ([_]Case{
        .{ .getfhs = 1, .status = .ok }, // the original
        .{ .getfhs = 1, .status = .ok }, // the same request again: replayed
        .{ .getfhs = 0, .status = .seq_false_retry }, // other operations
    }, 0..) |c, i| {
        var args_buf: [256]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args_buf };
        try a.bytes("false");
        try a.word(1);
        try a.word(2 + c.getfhs);
        try a.word(@intFromEnum(Nfs4.Op.sequence));
        try a.fixed(&sid);
        try a.word(first_seq);
        for ([_]u32{ 0, 0, 1 }) |v| try a.word(v); // slot 0, highest 0, cachethis
        try a.word(@intFromEnum(Nfs4.Op.putrootfh));
        for (0..c.getfhs) |_| try a.word(@intFromEnum(Nfs4.Op.getfh));

        var out_buf: [512]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &out_buf };
        _ = try server.compound(testCall(a.written()), &w, &conn);
        var r: Xdr.Reader = .{ .buf = w.written() };
        if (c.status == .seq_false_retry) {
            try std.testing.expectEqual(@intFromEnum(Nfs4.Status.seq_false_retry), try r.word());
            _ = try r.bytes();
            try std.testing.expectEqual(1, try r.word());
            try std.testing.expectEqual(@intFromEnum(Nfs4.Op.sequence), try r.word());
            try std.testing.expectEqual(@intFromEnum(Nfs4.Status.seq_false_retry), try r.word());
            try std.testing.expectEqual(0, r.remaining());
            // the slot still holds the original reply
            try std.testing.expectEqual(first_len, server.clients[0].?.session.?.slots[0].len);
            try std.testing.expectEqualSlices(u8, first_reply[0..first_len], server.clients[0].?.session.?.slots[0].reply[0..first_len]);
        } else {
            try std.testing.expectEqual(@intFromEnum(c.status), try r.word());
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

test "READLINK returns the target, LOOKUP refuses to walk through a link" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, "file", .{})).close(io);
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.symLink(io, "sub/../file", "rel", .{});
    try tmp.dir.symLink(io, "/etc", "abs", .{});

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = try testExport(tmp.dir) };
    testSession(&server, sid, 8);
    var conn = testConn(&server);

    // PUTROOTFH, LOOKUP <a>, then <last>; returns the last op's status and, for READLINK ok, its text.
    const Run = struct {
        fn go(srv: *Nfs4.Server, cn: *Connection, a_name: []const u8, last: Nfs4.Op, b_name: []const u8, text: *[64]u8) !struct { Nfs4.Status, []const u8 } {
            var args_buf: [256]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            try a.bytes("readlink");
            try a.word(1);
            try a.word(if (b_name.len > 0) 5 else 4);
            try a.word(@intFromEnum(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(nextSeq(srv));
            for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
            try a.word(@intFromEnum(Nfs4.Op.putrootfh));
            try a.word(@intFromEnum(Nfs4.Op.lookup));
            try a.bytes(a_name);
            if (b_name.len > 0) {
                try a.word(@intFromEnum(Nfs4.Op.lookup));
                try a.bytes(b_name);
            }
            try a.word(@intFromEnum(last));
            var out_buf: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out_buf };
            _ = try srv.compound(testCall(a.written()), &w, cn);
            var r: Xdr.Reader = .{ .buf = w.written() };
            const top: Nfs4.Status = @enumFromInt(try r.word());
            _ = try r.bytes(); // tag
            const n = try r.word();
            var st: Nfs4.Status = top;
            var n_seen: u32 = 0;
            var out: []const u8 = "";
            while (n_seen < n) : (n_seen += 1) {
                const op = try r.word();
                st = @enumFromInt(try r.word());
                if (op == @intFromEnum(Nfs4.Op.sequence) and st == .ok) _ = try r.fixed(16 + 5 * 4);
                if (op == @intFromEnum(Nfs4.Op.readlink) and st == .ok) {
                    const t = try r.bytes();
                    @memcpy(text[0..t.len], t);
                    out = text[0..t.len];
                }
            }
            return .{ st, out };
        }
    };
    var text: [64]u8 = undefined;
    var res = try Run.go(&server, &conn, "rel", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.ok, res[0]);
    try std.testing.expectEqualStrings("sub/../file", res[1]);
    res = try Run.go(&server, &conn, "abs", .readlink, "", &text);
    try std.testing.expectEqualStrings("/etc", res[1]);
    res = try Run.go(&server, &conn, "file", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.wrong_type, res[0]);
    res = try Run.go(&server, &conn, "sub", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.isdir, res[0]);
    // abs -> /etc: LOOKUP "hosts" below the link must not reach /etc/hosts
    res = try Run.go(&server, &conn, "abs", .lookup, "hosts", &text);
    try std.testing.expectEqual(Nfs4.Status.symlink, res[0]);
    res = try Run.go(&server, &conn, "file", .lookup, "x", &text);
    try std.testing.expectEqual(Nfs4.Status.notdir, res[0]);
}

test "a second OPEN by the same owner shares the slot and bumps seqid, CLOSE releases it once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, "f", .{})).close(io);
    (try tmp.dir.createFile(io, "g", .{})).close(io);

    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = try testExport(tmp.dir) };
    testSession(&server, sid, 8);
    var conn = testConn(&server);

    const Run = struct {
        /// PUTROOTFH, OPEN(owner, name); returns the stateid (seqid, other).
        fn open(srv: *Nfs4.Server, cn: *Connection, owner: []const u8, name: []const u8) !Nfs4.Server.Stateid {
            var args_buf: [256]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            try a.bytes("open");
            try a.word(1);
            try a.word(3);
            try a.word(@intFromEnum(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(nextSeq(srv));
            for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
            try a.word(@intFromEnum(Nfs4.Op.putrootfh));
            try a.word(@intFromEnum(Nfs4.Op.open));
            try a.word(0); // seqid
            try a.word(0x1); // share_access READ
            try a.word(0); // share_deny
            try a.hyper(7); // the owner's clientid field: the session's client is what counts (§18.16.3)
            try a.bytes(owner);
            try a.word(0); // NOCREATE
            try a.word(0); // CLAIM_NULL
            try a.bytes(name);
            var out_buf: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out_buf };
            _ = try srv.compound(testCall(a.written()), &w, cn);
            var r: Xdr.Reader = .{ .buf = w.written() };
            try std.testing.expectEqual(0, try r.word());
            _ = try r.bytes();
            try std.testing.expectEqual(3, try r.word());
            try std.testing.expectEqual(@intFromEnum(Nfs4.Op.sequence), try r.word());
            try std.testing.expectEqual(0, try r.word());
            _ = try r.fixed(16 + 5 * 4);
            try std.testing.expectEqual(@intFromEnum(Nfs4.Op.putrootfh), try r.word());
            try std.testing.expectEqual(0, try r.word());
            try std.testing.expectEqual(@intFromEnum(Nfs4.Op.open), try r.word());
            try std.testing.expectEqual(0, try r.word());
            return Nfs4.Server.readStateid(&r);
        }

        /// PUTROOTFH, LOOKUP name, CLOSE(stateid); returns CLOSE's status.
        fn close(srv: *Nfs4.Server, cn: *Connection, name: []const u8, st: Nfs4.Server.Stateid) !u32 {
            var args_buf: [256]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            try a.bytes("close");
            try a.word(1);
            try a.word(4);
            try a.word(@intFromEnum(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(nextSeq(srv));
            for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
            try a.word(@intFromEnum(Nfs4.Op.putrootfh));
            try a.word(@intFromEnum(Nfs4.Op.lookup));
            try a.bytes(name);
            try a.word(@intFromEnum(Nfs4.Op.close));
            try a.word(0);
            try a.word(st.seqid);
            try a.fixed(&st.other);
            var out_buf: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out_buf };
            _ = try srv.compound(testCall(a.written()), &w, cn);
            var r: Xdr.Reader = .{ .buf = w.written() };
            return try r.word(); // the compound stops at a failing CLOSE, so its status is CLOSE's
        }
        fn used(srv: *const Nfs4.Server) usize {
            var n: usize = 0;
            for (srv.opens) |o| n += @intFromBool(o != null);
            return n;
        }
    };

    const a1 = try Run.open(&server, &conn, "owner-a", "f");
    const a2 = try Run.open(&server, &conn, "owner-a", "f");
    try std.testing.expectEqual(1, a1.seqid);
    try std.testing.expectEqual(2, a2.seqid);
    try std.testing.expectEqualSlices(u8, &a1.other, &a2.other);
    try std.testing.expectEqual(1, Run.used(&server));

    // Another owner, or another file, each get their own state.
    const b = try Run.open(&server, &conn, "owner-b", "f");
    const d = try Run.open(&server, &conn, "owner-a", "g");
    for ([_]Nfs4.Server.Stateid{ b, d }) |x| {
        try std.testing.expectEqual(1, x.seqid);
        try std.testing.expect(!std.mem.eql(u8, &a1.other, &x.other));
    }
    try std.testing.expectEqual(3, Run.used(&server));

    // One CLOSE releases the shared open; the second finds nothing.
    try std.testing.expectEqual(0, try Run.close(&server, &conn, "f", a2));
    try std.testing.expectEqual(2, Run.used(&server));
    try std.testing.expectEqual(@intFromEnum(Nfs4.Status.bad_stateid), try Run.close(&server, &conn, "f", a1));
    try std.testing.expectEqual(2, Run.used(&server));
}

fn compoundWithStateid(server: *Nfs4.Server, conn: *Connection, fh: Export.Fh, op: Nfs4.Op, boot: u32, slot: u32, gen: u32) !Nfs4.Status {
    var args_buf: [256]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("sid");
    try a.word(1);
    try a.word(3);
    try a.word(@intFromEnum(Nfs4.Op.sequence));
    try a.fixed(&server.clients[0].?.session.?.id);
    try a.word(nextSeq(server));
    for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
    try a.word(@intFromEnum(Nfs4.Op.putfh));
    try a.bytes(fh.wire());
    try a.word(@intFromEnum(op));
    if (op == .close) try a.word(0); // seqid
    for ([_]u32{ 1, boot, slot, gen }) |v| try a.word(v); // stateid: seqid, then other
    if (op == .read) {
        try a.hyper(0);
        try a.word(16);
    }
    var out_buf: [512]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    const trailer = try server.compound(testCall(a.written()), &w, conn);
    if (trailer) |t| t.file.close(server.io);
    var r: Xdr.Reader = .{ .buf = w.written() };
    return @enumFromInt(try r.word());
}

test "a stateid from another boot, another generation or an empty slot is NFS4ERR_BAD_STATEID; CLOSE frees the slot once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789abcdef" });
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 7, .io = io, .export_dir = try testExport(tmp.dir) };
    testSession(&server, sid, 8);
    var conn = testConn(&server);

    const fh = try server.export_dir.child(server.export_dir.root, "f");
    const slot = server.allocOpen(fh, 1, 0, 1, "owner").?;
    const gen = server.opens[slot].?.gen;
    for ([_]Nfs4.Op{ .read, .close }) |op| {
        // This run's boot, the live slot and generation: ours (the CLOSE below frees it).
        if (op == .read) try std.testing.expectEqual(Nfs4.Status.ok, try compoundWithStateid(&server, &conn, fh, op, 7, @intCast(slot), gen));
        // Another boot word names an open this instance never made: §8.2.4's table lookup finds nothing.
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, &conn, fh, op, 6, @intCast(slot), gen));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, &conn, fh, op, 0, 999, 0));
        // This run, but nothing there: wrong generation, slot out of range, slot never opened.
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, &conn, fh, op, 7, @intCast(slot), gen + 1));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, &conn, fh, op, 7, 999, 0));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, &conn, fh, op, 7, @intCast(slot + 1), 0));
    }
    // CLOSE frees the slot once; the same stateid is then BAD.
    try std.testing.expectEqual(Nfs4.Status.ok, try compoundWithStateid(&server, &conn, fh, .close, 7, @intCast(slot), gen));
    try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(&server, &conn, fh, .close, 7, @intCast(slot), gen));
}

test "a CREATE_SESSION retried after its session was destroyed gets the first result again (§18.36.4), until a newer one or a restart replaces it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: Nfs4.Server = .{ .boot = 1, .io = io, .export_dir = try testExport(tmp.dir) };
    var conn = testConn(&server);
    server.clients[0] = .{ .verifier = @splat(0), .owner = undefined, .owner_len = 0, .clientid = 5, .create_seq = 1, .renewed = server.now() };

    const Run = struct {
        /// CREATE_SESSION for client id 5 with this sequence id; returns the status and the bytes sent.
        fn create(srv: *Nfs4.Server, cn: *Connection, seq: u32, out: []u8) !struct { Nfs4.Status, []const u8 } {
            var args_buf: [128]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            const attrs: Nfs4.ChannelAttrs = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 0, .maxoperations = 8, .maxrequests = 4, .rdma_ird = null };
            try a.hyper(5);
            try a.word(seq);
            try a.word(0);
            try attrs.write(&a);
            try attrs.write(&a);
            try a.word(0); // cb_program
            try a.word(0); // no callback security parameters
            var r: Xdr.Reader = .{ .buf = a.written() };
            var w: Xdr.Writer = .{ .buf = out };
            const status = try srv.createSession(&r, &w, cn);
            return .{ status, w.written() };
        }
    };

    var first_buf: [128]u8 = undefined;
    var again_buf: [128]u8 = undefined;
    const st1, const first = try Run.create(&server, &conn, 1, &first_buf);
    try std.testing.expectEqual(Nfs4.Status.ok, st1);
    const old_id = server.clients[0].?.session.?.id;

    // The session goes (what DESTROY_SESSION does to the record); the retry still gets the same bytes.
    server.clients[0].?.session = null;
    const st2, const again = try Run.create(&server, &conn, 1, &again_buf);
    try std.testing.expectEqual(Nfs4.Status.ok, st2);
    try std.testing.expectEqualSlices(u8, first, again);
    try std.testing.expectEqualSlices(u8, &old_id, again[8..24]);
    try std.testing.expectEqual(null, server.clients[0].?.session);
    try std.testing.expectEqual(2, server.clients[0].?.create_seq);

    // A skipped number is misordered; the next one makes a new session and replaces the cached result.
    var junk: [128]u8 = undefined;
    try std.testing.expectEqual(Nfs4.Status.seq_misordered, (try Run.create(&server, &conn, 4, &junk))[0]);
    const st3, const second = try Run.create(&server, &conn, 2, &junk);
    try std.testing.expectEqual(Nfs4.Status.ok, st3);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expectEqual(Nfs4.Status.seq_misordered, (try Run.create(&server, &conn, 1, &again_buf))[0]);

    // A restart (EXCHANGE_ID case 5) starts the slot over with nothing to replay.
    server.clients[0].?.create_seq = 1;
    server.clients[0].?.create_reply_len = 0;
    try std.testing.expectEqual(Nfs4.Status.seq_misordered, (try Run.create(&server, &conn, 0, &again_buf))[0]);
}

fn testClient(server: *Nfs4.Server, record: usize, clientid: u64, idle: i64) void {
    server.clients[record] = .{ .verifier = @splat(0), .owner = undefined, .owner_len = 0, .clientid = clientid, .create_seq = 1, .renewed = server.now() - idle };
}

/// A compound of SEQUENCE and PUTROOTFH on client 0's session; returns the compound's status.
fn compoundSequence(server: *Nfs4.Server, conn: *Connection) !u32 {
    var args_buf: [128]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("seq");
    try a.word(1);
    try a.word(2);
    try a.word(@intFromEnum(Nfs4.Op.sequence));
    try a.fixed(&server.clients[0].?.session.?.id);
    try a.word(nextSeq(server));
    for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
    try a.word(@intFromEnum(Nfs4.Op.putrootfh));
    var out_buf: [256]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(testCall(a.written()), &w, conn);
    var r: Xdr.Reader = .{ .buf = w.written() };
    return try r.word();
}

test "a client whose lease ran out is courtesy: its open and session stay, and a SEQUENCE renews it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: Nfs4.Server = .{ .boot = 7, .io = io, .export_dir = try testExport(tmp.dir), .limits = .{ .lease = 3 } };
    testSession(&server, @splat(0xab), 8);
    var conn = testConn(&server);
    const slot = server.allocOpen(.{}, 1, 0, 1, "owner").?;

    // Silent for one lease and a second: courtesy, nothing released.
    server.clients[0].?.renewed = server.now() - 4;
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(server.clients[0].?.courtesy);
    try std.testing.expect(server.clients[0].?.session != null);
    try std.testing.expect(server.opens[slot] != null);

    // The next SEQUENCE is answered ok, renews, and the open from before the silence is still there.
    try std.testing.expectEqual(0, try compoundSequence(&server, &conn));
    try std.testing.expect(!server.clients[0].?.courtesy);
    try std.testing.expect(server.now() - server.clients[0].?.renewed <= 1);
    try std.testing.expect(server.opens[slot] != null);
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(!server.clients[0].?.courtesy);
}

test "a courtesy client is released after ten leases of silence, and its SEQUENCE is then BADSESSION" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: Nfs4.Server = .{ .boot = 7, .io = io, .export_dir = try testExport(tmp.dir), .limits = .{ .lease = 3 } };
    testSession(&server, @splat(0xab), 8);
    var conn = testConn(&server);
    const slot = server.allocOpen(.{}, 1, 0, 1, "owner").?;

    // Inside ten leases is still courtesy; past them is not.
    server.clients[0].?.renewed = server.now() - 25;
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(server.clients[0].?.courtesy);
    server.clients[0].?.renewed = server.now() - 32;
    try std.testing.expectEqual(1, server.expire());
    try std.testing.expect(server.clients[0] == null);
    try std.testing.expect(server.opens[slot] == null);

    // A SEQUENCE that gets there before the sweeper does finds the same.
    testSession(&server, @splat(0xab), 8);
    server.clients[0].?.renewed = server.now() - 40;
    try std.testing.expectEqual(@intFromEnum(Nfs4.Status.badsession), try compoundSequence(&server, &conn));
    try std.testing.expect(server.clients[0] == null);
}

test "a ninth EXCHANGE_ID takes the record of the courtesy client holding the fewest opens, longest idle first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var server: Nfs4.Server = .{ .boot = 7, .io = io, .export_dir = try testExport(tmp.dir), .limits = .{ .lease = 3 } };
    // Eight live clients: no record to give.
    for (0..8) |i| testClient(&server, i, i + 1, 0);
    try std.testing.expect(server.freeRecord() == null);

    // Record 0 is the longest idle but holds an open; record 5 is the longest idle without one.
    _ = server.allocOpen(.{}, 1, 0, 1, "owner").?;
    server.clients[0].?.renewed = server.now() - 20;
    server.clients[3].?.renewed = server.now() - 4;
    server.clients[5].?.renewed = server.now() - 6;
    const got = server.freeRecord().?;
    try std.testing.expect(got == &server.clients[5]);
    try std.testing.expect(got.* == null);
    try std.testing.expect(server.clients[0] != null and server.clients[3] != null);

    // With record 5 live again the next to go is the 4-second client, still before the one with an open.
    testClient(&server, 5, 20, 0);
    try std.testing.expect(server.freeRecord().? == &server.clients[3]);
    // Record 0 goes last, and its open goes with it.
    testClient(&server, 3, 30, 0);
    try std.testing.expect(server.freeRecord().? == &server.clients[0]);
    for (server.opens) |o| try std.testing.expect(o == null);
}

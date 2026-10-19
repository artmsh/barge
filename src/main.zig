const std = @import("std");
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
        illegal = 10044,
        _,
    };

    const Status = enum(u32) {
        ok = 0,
        notsupp = 10004,
        minor_vers_mismatch = 10021,
        badxdr = 10036,
        op_illegal = 10044,
        badsession = 10052,
        sequence_pos = 10064,
        op_not_in_session = 10071,
    };

    const exchgid_flag_use_non_pnfs: u32 = 0x0001_0000;
    const create_session_flag_conn_back_chan: u32 = 0x0000_0002;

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
    const Limits = struct {
        max_request: u32 = (1 << 20) + 4096,
        max_response: u32 = (1 << 20) + 4096,
        max_cached: u32 = 4096,
        max_ops: u32 = 32,
        slots: u32 = 64,
    };

    const Server = struct {
        limits: Limits = .{},
        boot: u64,
        next_clientid: u64 = 1,
        clientid: ?u64 = null,
        session: ?[16]u8 = null,
        granted: ?ChannelAttrs = null,
        fn compound(s: *Server, call: Rpc.Call, w: *Xdr.Writer) !void {
            var r: Xdr.Reader = .{ .buf = call.args };
            const tag = try r.bytes();
            const minorversion = try r.word();
            const nops = try r.word();
            log("COMPOUND \"{s}\" minor {d}, {d} op{s}", .{ tag, minorversion, nops, if (nops == 1) "" else "s" });

            const status_at = try w.hole();
            try w.bytes(tag);
            const count_at = try w.hole();

            if (minorversion != minor) {
                w.patch(status_at, @intFromEnum(Status.minor_vers_mismatch));
                return;
            }

            var done: u32 = 0;
            var status: Status = .ok;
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
                if (done > 0 and op == .sequence) {
                    status = try result(w, op, .sequence_pos);
                    log("  SEQUENCE at position {d}, not first -> {t}", .{ done, status });
                    continue;
                }
                status = try s.operation(op, &r, w);
            }
            w.patch(status_at, @intFromEnum(status));
            w.patch(count_at, done);
        }

        fn startsCompound(op: Op) bool {
            return switch (op) {
                .sequence, .exchange_id, .create_session, .destroy_session, .destroy_clientid, .bind_conn_to_session => true,
                else => false,
            };
        }

        /// Every result starts with the opcode and the status; a successful
        /// result continues with its body. Each handler writes all three.
        fn operation(s: *Server, op: Op, r: *Xdr.Reader, w: *Xdr.Writer) !Status {
            switch (op) {
                .exchange_id => return s.exchangeId(r, w),
                .create_session => return s.createSession(r, w),
                .sequence => return s.sequenceOp(r, w),
                .reclaim_complete => {
                    const one_fs = try r.boolean();
                    log("  RECLAIM_COMPLETE one_fs={}", .{one_fs});
                    return result(w, op, .ok);
                },
                .destroy_session => {
                    const sid = try r.fixed(16);
                    log("  DESTROY_SESSION {x}", .{sid[0..4]});
                    s.session = null;
                    return result(w, op, .ok);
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

            const clientid = (s.boot << 32) | s.next_clientid;
            s.next_clientid += 1;
            s.clientid = clientid;

            _ = try result(w, .exchange_id, .ok);
            try w.hyper(clientid);
            try w.word(1); // eir_sequenceid: the first CREATE_SESSION must carry 1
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

            if (s.clientid != clientid) return error.StaleClientid;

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
            s.session = sessionid;
            s.granted = granted;

            _ = try result(w, .create_session, .ok);
            try w.fixed(&sessionid);
            try w.word(seq);
            try w.word(flags & ~create_session_flag_conn_back_chan & ~@as(u32, 1));
            try granted.write(w);
            try back.write(w);
            return .ok;
        }

        fn sequenceOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer) !Status {
            const sessionid = try r.fixed(16);
            const sequenceid = try r.word();
            const slotid = try r.word();
            const highest = try r.word();
            const cachethis = try r.boolean();
            const ours = s.session orelse {
                log("  SEQUENCE for session {x} but there is none -> badsession", .{sessionid[0..4]});
                return result(w, .sequence, .badsession);
            };
            if (!std.mem.eql(u8, sessionid, &ours)) {
                log("  SEQUENCE for session {x}, ours is {x} -> badsession", .{ sessionid[0..4], ours[0..4] });
                return result(w, .sequence, .badsession);
            }
            log("  SEQUENCE slot {d}/{d} seq {d} cachethis={}", .{ slotid, highest, sequenceid, cachethis });
            _ = try result(w, .sequence, .ok);
            try w.fixed(sessionid);
            try w.word(sequenceid);
            try w.word(slotid);
            try w.word(s.granted.?.maxrequests - 1);
            try w.word(s.granted.?.maxrequests - 1);
            try w.word(0); // sr_status_flags
            return .ok;
        }
    };
};

// ---------------------------------------------------------------- the daemon

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt ++ "\n", args);
}

fn serve(io: Io, server: *Nfs4.Server, stream: Io.net.Stream, in_buf: []u8, out_buf: []u8) !void {
    var read_buf: [4096]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);

    while (true) {
        const record = Rpc.readRecord(&reader.interface, in_buf) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        var w: Xdr.Writer = .{ .buf = out_buf };
        const call = Rpc.parseCall(record) catch |err| switch (err) {
            error.RpcVersion => {
                const xid = std.mem.readInt(u32, record[0..4], .big);
                log("call {x}: RPC version is not 2 -> denied", .{xid});
                try Rpc.denied(&w, xid, .rpc_mismatch);
                try Rpc.writeRecord(&writer.interface, w.written());
                continue;
            },
            else => return err,
        };

        if (call.prog != Nfs4.program) {
            log("call {x}: program {d} -> prog_unavail", .{ call.xid, call.prog });
            try Rpc.accepted(&w, call.xid, .prog_unavail);
        } else if (call.vers != Nfs4.version) {
            log("call {x}: NFS version {d} -> prog_mismatch, we speak 4", .{ call.xid, call.vers });
            try Rpc.accepted(&w, call.xid, .prog_mismatch);
            try w.word(Nfs4.version);
            try w.word(Nfs4.version);
        } else switch (@as(Nfs4.Proc, @enumFromInt(call.proc))) {
            .null => {
                log("NULL", .{});
                try Rpc.accepted(&w, call.xid, .success);
            },
            .compound => {
                try Rpc.accepted(&w, call.xid, .success);
                const before = w.pos;
                server.compound(call, &w) catch |err| switch (err) {
                    error.Truncated, error.BadLength => {
                        log("  arguments did not decode ({t}) -> garbage_args", .{err});
                        w.pos = before - 4;
                        try w.word(@intFromEnum(Rpc.AcceptStat.garbage_args));
                    },
                    else => return err,
                };
            },
            _ => {
                log("call {x}: procedure {d} -> proc_unavail", .{ call.xid, call.proc });
                try Rpc.accepted(&w, call.xid, .proc_unavail);
            },
        }
        try Rpc.writeRecord(&writer.interface, w.written());
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var port: u16 = 20490;
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |arg| port = try std.fmt.parseInt(u16, arg, 10);

    const limits: Nfs4.Limits = .{};
    const in_buf = try std.heap.page_allocator.alloc(u8, limits.max_request);
    const out_buf = try std.heap.page_allocator.alloc(u8, limits.max_response);

    const now = Io.Clock.Timestamp.now(io, .real);
    const seconds: u64 = @intCast(@divTrunc(now.raw.nanoseconds, std.time.ns_per_s));
    var server: Nfs4.Server = .{ .limits = limits, .boot = seconds & 0xffff_ffff };

    const addr = try Io.net.IpAddress.parse("0.0.0.0", port);
    var listener = try addr.listen(io, .{ .reuse_address = false });
    defer listener.deinit(io);
    log("barge: NFSv4.1 on {f}, granting up to {d}-byte requests and replies, {d} slots", .{ addr, limits.max_request, limits.slots });

    while (true) {
        const stream = try listener.accept(io);
        log("connection from {f}", .{stream.socket.address});
        serve(io, &server, stream, in_buf, out_buf) catch |err| log("connection error: {t}", .{err});
        stream.close(io);
        log("connection closed", .{});
    }
}


test "a SEQUENCE that is not first gets NFS4ERR_SEQUENCE_POS and stops the compound" {
    const sid: [16]u8 = @splat(0xab);
    var server: Nfs4.Server = .{ .boot = 1, .session = sid };
    server.granted = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 0, .maxoperations = 8, .maxrequests = 64, .rdma_ird = null };

    var args_buf: [256]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("two_sequence");
    try a.word(Nfs4.minor);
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
    try server.compound(.{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = a.written() }, &w);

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

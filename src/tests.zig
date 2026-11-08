const std = @import("std");
const Io = std.Io;
const Xdr = @import("xdr.zig");
const Rpc = @import("rpc.zig");
const Nfs4 = @import("nfs/protocol.zig");
const Export = @import("export.zig");
const Connection = @import("transport.zig").Connection;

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
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        for ([_]u32{ 1, 0, 0, 0 }) |v| try a.word(v);
    }
    try a.word(@backingInt(Nfs4.Op.reclaim_complete));
    try a.word(0);

    var out_buf: [256]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(testCall(a.written()), &w, &conn);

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
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.getfh));

    var out_buf: [64]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out_buf };
    _ = try server.compound(testCall(a.written()), &w, &conn);

    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(@backingInt(Nfs4.Status.op_not_in_session), try r.word());
    try std.testing.expectEqualStrings("putrootfh", try r.bytes());
    try std.testing.expectEqual(1, try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Op.putrootfh), try r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.op_not_in_session), try r.word());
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
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        try a.word(nextSeq(&server));
        for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        for (0..nops - 2) |_| try a.word(@backingInt(Nfs4.Op.getfh));

        var out_buf: [512]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &out_buf };
        _ = try server.compound(testCall(a.written()), &w, &conn);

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
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        try a.word(first_seq);
        for ([_]u32{ 0, 0, 1 }) |v| try a.word(v); // slot 0, highest 0, cachethis
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        for (0..c.getfhs) |_| try a.word(@backingInt(Nfs4.Op.getfh));

        var out_buf: [512]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &out_buf };
        _ = try server.compound(testCall(a.written()), &w, &conn);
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
            try a.word(@backingInt(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(nextSeq(srv));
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
            _ = try srv.compound(testCall(a.written()), &w, cn);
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
            try a.word(@backingInt(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(nextSeq(srv));
            for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
            try a.word(@backingInt(Nfs4.Op.putrootfh));
            try a.word(@backingInt(Nfs4.Op.open));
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
        fn close(srv: *Nfs4.Server, cn: *Connection, name: []const u8, st: Nfs4.Server.Stateid) !u32 {
            var args_buf: [256]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args_buf };
            try a.bytes("close");
            try a.word(1);
            try a.word(4);
            try a.word(@backingInt(Nfs4.Op.sequence));
            try a.fixed(&srv.clients[0].?.session.?.id);
            try a.word(nextSeq(srv));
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
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), try Run.close(&server, &conn, "f", a1));
    try std.testing.expectEqual(2, Run.used(&server));
}

fn compoundWithStateid(server: *Nfs4.Server, conn: *Connection, fh: Export.Fh, op: Nfs4.Op, boot: u32, slot: u32, gen: u32) !Nfs4.Status {
    var args_buf: [256]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("sid");
    try a.word(1);
    try a.word(3);
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&server.clients[0].?.session.?.id);
    try a.word(nextSeq(server));
    for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes(fh.wire());
    try a.word(@backingInt(op));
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
    return @fromBackingInt(@intCast(try r.word()));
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
    try a.word(@backingInt(Nfs4.Op.sequence));
    try a.fixed(&server.clients[0].?.session.?.id);
    try a.word(nextSeq(server));
    for ([_]u32{ 0, 0, 0 }) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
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
    try std.testing.expectEqual(@backingInt(Nfs4.Status.badsession), try compoundSequence(&server, &conn));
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

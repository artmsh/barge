const std = @import("std");
const Io = std.Io;
const Xdr = @import("xdr.zig");
const Rpc = @import("rpc.zig");
const Nfs4 = @import("nfs/protocol.zig");
const AttrMod = @import("nfs/attributes.zig");
const Export = @import("export.zig");
const Exports = @import("exports.zig");
const Connection = @import("transport.zig").Connection;
const worker_stack = @import("transport.zig").worker_stack;

// ---------------------------------------------------------------------------
// Tests. The repository's tests from Parts 3-6 and their exercises, carried
// onto the Part 13 code, then the production work's (issues #2-#9, #23). The ones about path handles and statfs attributes
// are gone with the designs they tested: Part 10
// made handles the kernel's, and #23 holds one shared descriptor per open inode.

/// A server with one client that has one session, as CREATE_SESSION leaves it.
pub fn testSession(server: *Nfs4.Server, sid: [16]u8, maxops: u32) void {
    const granted: Nfs4.ChannelAttrs = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 4096, .maxoperations = maxops, .maxrequests = 64, .rdma_ird = null };
    server.clients[0] = .{ .verifier = @splat(0), .owner = undefined, .owner_len = 0, .clientid = 1, .create_seq = 2, .renewed = server.now(), .reclaimed = true, .session = .{ .id = sid, .clientid = 1, .granted = granted, .csr_flags = 0, .back_attrs = granted } };
}

/// The connection a test compound arrives on: nothing in these tests reaches the socket.
pub fn testConn(server: *Nfs4.Server) Connection {
    return .{ .io = server.io, .server = server, .pool = undefined, .stream = undefined, .reader = undefined, .writer = undefined };
}

pub fn testExport(dir: Io.Dir) !Export {
    dir.createDir(std.testing.io, "barge.clients", .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    return Export.init(dir, ".", @splat(0));
}

pub fn testCall(args: []const u8) Rpc.Call {
    return .{ .xid = 1, .prog = Nfs4.program, .vers = Nfs4.version, .proc = 1, .cred = .{ .flavor = .none }, .args = args };
}

/// The next sequence id on slot 0 of the test session.
pub fn nextSeq(server: *Nfs4.Server) u32 {
    return server.clients[0].?.session.?.slots[0].seq +% 1;
}

test "a SEQUENCE that is not first gets NFS4ERR_SEQUENCE_POS and stops the compound" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 8);
    var conn = testConn(server);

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
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, @splat(0xab), 8);
    var conn = testConn(server);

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

test "an RFC 8276 xattr operation is NFS4ERR_NOTSUPP under its own number, an unknown one NFS4ERR_OP_ILLEGAL under OP_ILLEGAL" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 8);
    var conn = testConn(server);

    // RFC 8276 §8.4: a server that knows GETXATTR (72) but has no xattr_support says NOTSUPP;
    // 76 is in no RFC, so it is OP_ILLEGAL, answered under OP_ILLEGAL's number (RFC 8881 §18.52)
    for ([_]struct { op: u32, resop: u32, status: Nfs4.Status }{
        .{ .op = @backingInt(Nfs4.Op.getxattr), .resop = 72, .status = .notsupp },
        .{ .op = 76, .resop = @backingInt(Nfs4.Op.illegal), .status = .op_illegal },
    }) |case| {
        var args_buf: [128]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args_buf };
        try a.bytes("");
        try a.word(1);
        try a.word(2);
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        for ([_]u32{ nextSeq(server), 0, 0, 0 }) |v| try a.word(v);
        try a.word(case.op);

        var out_buf: [128]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &out_buf };
        _ = try server.compound(testCall(a.written()), &w, &conn);

        var r: Xdr.Reader = .{ .buf = w.written() };
        try std.testing.expectEqual(@backingInt(case.status), try r.word());
        _ = try r.bytes(); // tag
        try std.testing.expectEqual(2, try r.word());
        try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
        try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try r.word());
        _ = try r.fixed(16 + 5 * 4);
        try std.testing.expectEqual(case.resop, try r.word());
        try std.testing.expectEqual(@backingInt(case.status), try r.word());
        try std.testing.expectEqual(0, r.remaining());
    }
}

test "more operations than the granted ca_maxoperations gets NFS4ERR_TOO_MANY_OPS on the SEQUENCE and nothing runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 3);
    var conn = testConn(server);

    // Three operations fit; four do not.
    for ([_]u32{ 3, 4 }) |nops| {
        var args_buf: [256]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args_buf };
        try a.bytes("ops");
        try a.word(1);
        try a.word(nops);
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&sid);
        try a.word(nextSeq(server));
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
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 8);
    var conn = testConn(server);

    const first_seq = nextSeq(server);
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
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, "file", .{})).close(io);
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.symLink(io, "sub/../file", "rel", .{});
    try tmp.dir.symLink(io, "/etc", "abs", .{});

    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 8);
    var conn = testConn(server);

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
    var res = try Run.go(server, &conn, "rel", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.ok, res[0]);
    try std.testing.expectEqualStrings("sub/../file", res[1]);
    res = try Run.go(server, &conn, "abs", .readlink, "", &text);
    try std.testing.expectEqualStrings("/etc", res[1]);
    res = try Run.go(server, &conn, "file", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.wrong_type, res[0]);
    res = try Run.go(server, &conn, "sub", .readlink, "", &text);
    try std.testing.expectEqual(Nfs4.Status.isdir, res[0]);
    // abs -> /etc: LOOKUP "hosts" below the link must not reach /etc/hosts
    res = try Run.go(server, &conn, "abs", .lookup, "hosts", &text);
    try std.testing.expectEqual(Nfs4.Status.symlink, res[0]);
    res = try Run.go(server, &conn, "file", .lookup, "x", &text);
    try std.testing.expectEqual(Nfs4.Status.notdir, res[0]);
}

test "a second OPEN by the same owner shares the slot and bumps seqid, CLOSE releases it once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, "f", .{})).close(io);
    (try tmp.dir.createFile(io, "g", .{})).close(io);

    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 8);
    var conn = testConn(server);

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

    const a1 = try Run.open(server, &conn, "owner-a", "f");
    const a2 = try Run.open(server, &conn, "owner-a", "f");
    try std.testing.expectEqual(1, a1.seqid);
    try std.testing.expectEqual(2, a2.seqid);
    try std.testing.expectEqualSlices(u8, &a1.other, &a2.other);
    try std.testing.expectEqual(1, Run.used(server));

    // Another owner, or another file, each get their own state.
    const b = try Run.open(server, &conn, "owner-b", "f");
    const d = try Run.open(server, &conn, "owner-a", "g");
    for ([_]Nfs4.Server.Stateid{ b, d }) |x| {
        try std.testing.expectEqual(1, x.seqid);
        try std.testing.expect(!std.mem.eql(u8, &a1.other, &x.other));
    }
    try std.testing.expectEqual(3, Run.used(server));

    // One CLOSE releases the shared open; the second finds nothing.
    try std.testing.expectEqual(0, try Run.close(server, &conn, "f", a2));
    try std.testing.expectEqual(2, Run.used(server));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), try Run.close(server, &conn, "f", a1));
    try std.testing.expectEqual(2, Run.used(server));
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
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789abcdef" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 8);
    var conn = testConn(server);

    const fh = try server.rootExport().child(server.rootExport().root, "f");
    const slot = server.allocOpen(fh, 1, 0, 1, "owner").?;
    const gen = server.opens[slot].?.gen;
    for ([_]Nfs4.Op{ .read, .close }) |op| {
        // This run's boot, the live slot and generation: ours (the CLOSE below frees it).
        if (op == .read) try std.testing.expectEqual(Nfs4.Status.ok, try compoundWithStateid(server, &conn, fh, op, 7, @intCast(slot), gen));
        // Another boot word names an open this instance never made: §8.2.4's table lookup finds nothing.
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(server, &conn, fh, op, 6, @intCast(slot), gen));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(server, &conn, fh, op, 0, 999, 0));
        // This run, but nothing there: wrong generation, slot out of range, slot never opened.
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(server, &conn, fh, op, 7, @intCast(slot), gen + 1));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(server, &conn, fh, op, 7, 999, 0));
        try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(server, &conn, fh, op, 7, @intCast(slot + 1), 0));
    }
    // CLOSE frees the slot once; the same stateid is then BAD.
    try std.testing.expectEqual(Nfs4.Status.ok, try compoundWithStateid(server, &conn, fh, .close, 7, @intCast(slot), gen));
    try std.testing.expectEqual(Nfs4.Status.bad_stateid, try compoundWithStateid(server, &conn, fh, .close, 7, @intCast(slot), gen));
}

test "a CREATE_SESSION retried after its session was destroyed gets the first result again (§18.36.4), until a newer one or a restart replaces it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    var conn = testConn(server);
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
            const status = try srv.createSession(&r, &w, cn, 1);
            return .{ status, w.written() };
        }
    };

    var first_buf: [128]u8 = undefined;
    var again_buf: [128]u8 = undefined;
    const st1, const first = try Run.create(server, &conn, 1, &first_buf);
    try std.testing.expectEqual(Nfs4.Status.ok, st1);
    const old_id = server.clients[0].?.session.?.id;

    // The session goes (what DESTROY_SESSION does to the record); the retry still gets the same bytes.
    server.clients[0].?.session = null;
    const st2, const again = try Run.create(server, &conn, 1, &again_buf);
    try std.testing.expectEqual(Nfs4.Status.ok, st2);
    try std.testing.expectEqualSlices(u8, first, again);
    try std.testing.expectEqualSlices(u8, &old_id, again[8..24]);
    try std.testing.expectEqual(null, server.clients[0].?.session);
    try std.testing.expectEqual(2, server.clients[0].?.create_seq);

    // A skipped number is misordered; the next one makes a new session and replaces the cached result.
    var junk: [128]u8 = undefined;
    try std.testing.expectEqual(Nfs4.Status.seq_misordered, (try Run.create(server, &conn, 4, &junk))[0]);
    const st3, const second = try Run.create(server, &conn, 2, &junk);
    try std.testing.expectEqual(Nfs4.Status.ok, st3);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expectEqual(Nfs4.Status.seq_misordered, (try Run.create(server, &conn, 1, &again_buf))[0]);

    // A restart (EXCHANGE_ID case 5) starts the slot over with nothing to replay.
    server.clients[0].?.create_seq = 1;
    server.clients[0].?.create_reply_len = 0;
    try std.testing.expectEqual(Nfs4.Status.seq_misordered, (try Run.create(server, &conn, 0, &again_buf))[0]);
}

pub fn testClient(server: *Nfs4.Server, record: usize, clientid: u64, idle: i64) void {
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
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 8);
    var conn = testConn(server);
    const slot = server.allocOpen(.{}, 1, 0, 1, "owner").?;

    // Silent for one lease and a second: courtesy, nothing released.
    server.clients[0].?.renewed = server.now() - 4;
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(server.clients[0].?.courtesy);
    try std.testing.expect(server.clients[0].?.session != null);
    try std.testing.expect(server.opens[slot] != null);

    // The next SEQUENCE is answered ok, renews, and the open from before the silence is still there.
    try std.testing.expectEqual(0, try compoundSequence(server, &conn));
    try std.testing.expect(!server.clients[0].?.courtesy);
    try std.testing.expect(server.now() - server.clients[0].?.renewed <= 1);
    try std.testing.expect(server.opens[slot] != null);
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(!server.clients[0].?.courtesy);
}

test "a courtesy client holding nothing is released after ten leases; one holding an open is kept without a time limit and renewed by its SEQUENCE (#7); past its limit a SEQUENCE is BADSESSION" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 8);
    var conn = testConn(server);

    // Holding nothing: inside ten leases is still courtesy; past them is not.
    server.clients[0].?.renewed = server.now() - 25;
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(server.clients[0].?.courtesy);
    server.clients[0].?.renewed = server.now() - 32;
    try std.testing.expectEqual(1, server.expire());
    try std.testing.expect(server.clients[0] == null);

    // Holding an open, as a Mac asleep with a file open does: kept past ten
    // leases, and its SEQUENCE renews it with the open, so it never has to
    // reclaim outside a grace period.
    testSession(server, @splat(0xab), 8);
    const slot = server.allocOpen(.{}, 1, 0, 1, "owner").?;
    server.clients[0].?.renewed = server.now() - 40;
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(server.clients[0].?.courtesy);
    try std.testing.expectEqual(0, try compoundSequence(server, &conn));
    try std.testing.expect(!server.clients[0].?.courtesy);
    try std.testing.expect(server.opens[slot] != null);

    // A week of silence, a Mac asleep over a long weekend: still kept, and
    // renewed with its open, as nfsd's reaper keeps it.
    server.clients[0].?.renewed = server.now() - 7 * 24 * 60 * 60;
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(server.clients[0].?.courtesy);
    try std.testing.expectEqual(0, try compoundSequence(server, &conn));
    try std.testing.expect(server.opens[slot] != null);
    server.clients[0] = null;
    server.opens[slot] = null;

    // Holding nothing, a SEQUENCE that gets there before the sweeper does
    // finds its client released.
    testSession(server, @splat(0xab), 8);
    server.clients[0].?.renewed = server.now() - 40;
    try std.testing.expectEqual(@backingInt(Nfs4.Status.badsession), try compoundSequence(server, &conn));
    try std.testing.expect(server.clients[0] == null);
}

test "a courtesy client gives way: another client's conflicting LOCK or OPEN releases it, a live one still refuses (#7)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    const fh: Export.Fh = .{};
    const all = std.math.maxInt(u64);
    const Hold = struct {
        // client 2 in record 1 holds an open and a write lock on the whole file
        fn lock(srv: *Nfs4.Server, idle: i64) void {
            testClient(srv, 1, 2, idle);
            const open = srv.allocOpen(.{}, 3, 0, 2, "sleeper").?;
            srv.locks[0] = .{ .fh = .{}, .gen = 1, .clientid = 2, .owner = undefined, .owner_len = 0, .open = open, .seqid = 1 };
            srv.ranges[0] = .{ .state = 0, .start = 0, .last = std.math.maxInt(u64), .write = true };
        }
    };

    // live: the lock refuses client 1's, and nothing is released
    Hold.lock(server, 0);
    try std.testing.expect(server.conflict(fh, 0, 10, true, 1, "me") != null);
    try std.testing.expect(server.clients[1] != null);
    // its lease ran out: the lock gives way, and the client goes with its open and lock
    server.clients[1].?.renewed = server.now() - 4;
    try std.testing.expect(server.conflict(fh, 0, all, false, 1, "me") == null);
    try std.testing.expect(server.clients[1] == null);
    try std.testing.expect(server.locks[0] == null and server.ranges[0] == null);
    for (&server.opens) |*o| try std.testing.expect(o.* == null);

    // OPEN: a courtesy client's read open with deny read refuses a reader until it is released
    testClient(server, 1, 2, 4);
    const deny_open = server.allocOpen(.{}, 1, 1, 2, "sleeper").?;
    try std.testing.expect(server.shareConflict(fh, 1, 0));
    server.releaseCourtesyShares(fh, 1, 0, 1);
    try std.testing.expect(server.clients[1] == null and server.opens[deny_open] == null);
    try std.testing.expect(!server.shareConflict(fh, 1, 0));
    // a live one keeps its reservation
    testClient(server, 1, 2, 0);
    _ = server.allocOpen(.{}, 1, 1, 2, "awake").?;
    server.releaseCourtesyShares(fh, 1, 0, 1);
    try std.testing.expect(server.clients[1] != null and server.shareConflict(fh, 1, 0));
}

test "a full open, lock or range table releases the courtesy client idle longest that holds a slot in it; with only live clients OPEN is RESOURCE and LOCK SERVERFAULT (#7)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "data" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 16); // client 1, record 0
    var conn = testConn(server);
    var c: Comp = .{};
    const half = Nfs4.Server.max_opens / 2;

    // opens: clients 2 (idle 5 s) and 3 (idle 9 s) hold half each; client 3 goes
    testClient(server, 1, 2, 5);
    testClient(server, 2, 3, 9);
    for (0..Nfs4.Server.max_opens) |i| _ = server.allocOpen(.{}, 1, 0, if (i < half) 2 else 3, "z").?;
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "o", "f", 3, null)).status);
    try std.testing.expect(server.clients[2] == null and server.clients[1] != null);
    try std.testing.expectEqual(half, server.countOpens(2));
    // a live holder keeps its opens: RESOURCE
    server.opens = @splat(null);
    testClient(server, 1, 2, 0);
    for (0..Nfs4.Server.max_opens) |_| _ = server.allocOpen(.{}, 1, 0, 2, "z").?;
    try std.testing.expectEqual(@backingInt(Nfs4.Status.resource), (try openAs(&c, server, &conn, "o", "f", 3, null)).status);
    try std.testing.expect(server.clients[1] != null);

    // lock states: client 2, courtesy, holds them all
    server.opens = @splat(null);
    const mine = try openAs(&c, server, &conn, "o", "f", 3, null);
    try std.testing.expectEqual(0, mine.status);
    server.clients[1].?.renewed = server.now() - 5;
    const theirs = server.allocOpen(.{}, 1, 0, 2, "z").?;
    for (&server.locks) |*l| l.* = .{ .fh = .{}, .gen = 1, .clientid = 2, .owner = undefined, .owner_len = 0, .open = theirs, .seqid = 1 };
    try std.testing.expectEqual(0, (try lockNew(&c, server, &conn, "f", mine.sid, "lo", true, 0, 10)).status);
    try std.testing.expect(server.clients[1] == null);

    // ranges: client 2, courtesy, holds them all under one lock state on another file
    server.locks = @splat(null);
    server.ranges = @splat(null);
    testClient(server, 1, 2, 5);
    const other = server.allocOpen(.{}, 1, 0, 2, "z").?;
    server.locks[0] = .{ .fh = .{}, .gen = 1, .clientid = 2, .owner = undefined, .owner_len = 0, .open = other, .seqid = 1 };
    for (&server.ranges, 0..) |*r, i| r.* = .{ .state = 0, .start = 2 * i, .last = 2 * i, .write = true };
    try std.testing.expectEqual(0, (try lockNew(&c, server, &conn, "f", mine.sid, "lo2", true, 20, 10)).status);
    try std.testing.expect(server.clients[1] == null);
    // a live holder keeps its ranges: SERVERFAULT
    server.locks = @splat(null);
    server.ranges = @splat(null);
    testClient(server, 1, 2, 0);
    server.locks[0] = .{ .fh = .{}, .gen = 1, .clientid = 2, .owner = undefined, .owner_len = 0, .open = other, .seqid = 1 };
    for (&server.ranges, 0..) |*r, i| r.* = .{ .state = 0, .start = 2 * i, .last = 2 * i, .write = true };
    try std.testing.expectEqual(@backingInt(Nfs4.Status.serverfault), (try lockNew(&c, server, &conn, "f", mine.sid, "lo3", true, 40, 10)).status);
    try std.testing.expect(server.clients[1] != null);
}

test "a new EXCHANGE_ID with a full table takes the record of the courtesy client holding the fewest opens, longest idle first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    // All live clients: no record to give.
    for (0..Nfs4.Server.max_clients) |i| testClient(server, i, i + 1, 0);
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
    testClient(server, 5, 20, 0);
    try std.testing.expect(server.freeRecord().? == &server.clients[3]);
    // Record 0 goes last, and its open goes with it.
    testClient(server, 3, 30, 0);
    try std.testing.expect(server.freeRecord().? == &server.clients[0]);
    for (server.opens) |o| try std.testing.expect(o == null);
}

// ---------------------------------------------------------------------------
// Issue #2: barge as the NAS's primary server -- CREATE, REMOVE, RENAME,
// LINK, OPEN's create attributes, locks, stateid housekeeping, ACCESS
// for writers, and all_squash's rights.

/// A compound on the test session's slot 0: SEQUENCE, then what `ops`
/// writes. Returns the reply's reader past the SEQUENCE result.
pub const Comp = struct {
    args: [4096]u8 = undefined,
    out: [8192]u8 = undefined,
    a: Xdr.Writer = undefined,
    /// The record of the client that sends it.
    client: usize = 0,

    pub fn begin(c: *Comp, srv: *Nfs4.Server, nops: u32) !*Xdr.Writer {
        const session = &srv.clients[c.client].?.session.?;
        c.a = .{ .buf = &c.args };
        try c.a.bytes("t");
        try c.a.word(1);
        try c.a.word(nops + 1);
        try c.a.word(@backingInt(Nfs4.Op.sequence));
        try c.a.fixed(&session.id);
        try c.a.word(session.slots[0].seq +% 1);
        for ([_]u32{ 0, 0, 0 }) |v| try c.a.word(v);
        return &c.a;
    }

    /// Run it; the reader is at the first result after SEQUENCE, and the
    /// compound's status is returned with it.
    pub fn run(c: *Comp, srv: *Nfs4.Server, conn: *Connection) !struct { status: u32, r: Xdr.Reader } {
        var w: Xdr.Writer = .{ .buf = &c.out };
        const trailer = try srv.compound(testCall(c.a.written()), &w, conn);
        if (trailer) |t| t.file.close(srv.io);
        var r: Xdr.Reader = .{ .buf = w.written() };
        const status = try r.word();
        _ = try r.bytes();
        _ = try r.word();
        try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
        try std.testing.expectEqual(0, try r.word());
        _ = try r.fixed(16 + 5 * 4);
        return .{ .status = status, .r = r };
    }
};

pub fn expectOp(r: *Xdr.Reader, op: Nfs4.Op, status: Nfs4.Status) !void {
    try std.testing.expectEqual(@backingInt(op), try r.word());
    try std.testing.expectEqual(@backingInt(status), try r.word());
}

fn emptyAttrs(a: *Xdr.Writer) !void {
    try a.word(0); // bitmap4 of no words
    try a.bytes("");
}

fn modeAttrs(a: *Xdr.Writer, mode: u32) !void {
    try a.word(2);
    try a.word(0);
    try a.word(1 << 1); // bit 33: mode
    var v: [4]u8 = undefined;
    std.mem.writeInt(u32, &v, mode, .big);
    try a.bytes(&v);
}

pub fn lookupPath(a: *Xdr.Writer, names: []const []const u8) !void {
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    for (names) |n| {
        try a.word(@backingInt(Nfs4.Op.lookup));
        try a.bytes(n);
    }
}

test "CREATE makes directories and symlinks, LINK and RENAME move names, REMOVE takes them away" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "data" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};

    // CREATE d (mode 0750), then a symlink in it; the current fh follows each
    var a = try c.begin(server, 3);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.create));
    try a.word(2); // NF4DIR
    try a.bytes("d");
    try modeAttrs(a, 0o750);
    try a.word(@backingInt(Nfs4.Op.create));
    try a.word(5); // NF4LNK
    try a.bytes("../f");
    try a.bytes("l");
    try emptyAttrs(a);
    var res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .create, .ok);
    _ = try res.r.fixed(4 + 16); // change_info4
    try std.testing.expectEqual(3, try res.r.word()); // attrset: barge writes three words
    _ = try res.r.word();
    try std.testing.expectEqual(1 << 1, try res.r.word()); // mode was applied
    _ = try res.r.word();
    const dst = Export.statAt(tmp.dir.handle, "d") catch unreachable;
    try std.testing.expectEqual(.directory, dst.kind);
    try std.testing.expectEqual(0o750, dst.mode);
    var buf: [64]u8 = undefined;
    const n = try tmp.dir.readLink(io, "d/l", &buf);
    try std.testing.expectEqualStrings("../f", buf[0..n]);

    // LINK f as d/f2: SAVEFH the file, then the directory
    a = try c.begin(server, 6);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.savefh));
    try lookupPath(a, &.{"d"});
    try a.word(@backingInt(Nfs4.Op.link));
    try a.bytes("f2");
    res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try std.testing.expectEqual(2, (Export.statAt(tmp.dir.handle, "f") catch unreachable).nlink);

    // RENAME f in the root to d/g
    a = try c.begin(server, 5);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.savefh));
    try lookupPath(a, &.{"d"});
    try a.word(@backingInt(Nfs4.Op.rename));
    try a.bytes("f");
    try a.bytes("g");
    res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try std.testing.expectError(error.NoEnt, Export.statAt(tmp.dir.handle, "f"));
    try std.testing.expectEqual(2, (Export.statAt(tmp.dir.handle, "d/g") catch unreachable).nlink);

    // REMOVE d while it has entries: NOTEMPTY, and nothing goes
    a = try c.begin(server, 2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.remove));
    try a.bytes("d");
    res = try c.run(server, &conn);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.notempty), res.status);

    // empty it, then REMOVE d
    a = try c.begin(server, 7); // lookupPath is two ops
    try lookupPath(a, &.{"d"});
    for ([_][]const u8{ "g", "f2", "l" }) |name| {
        try a.word(@backingInt(Nfs4.Op.remove));
        try a.bytes(name);
    }
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.remove));
    try a.bytes("d");
    res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try std.testing.expectError(error.NoEnt, Export.statAt(tmp.dir.handle, "d"));

    // on a read-only export each is NFS4ERR_ROFS
    server.setWritable(false);
    a = try c.begin(server, 2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.create));
    try a.word(2);
    try a.bytes("e");
    try emptyAttrs(a);
    res = try c.run(server, &conn);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.rofs), res.status);
}

/// OPEN in the root by `owner`, with `access`; create (UNCHECKED) with
/// `attrs` when given. Returns the status, the stateid and the attrset's
/// first two words.
pub fn openAs(c: *Comp, srv: *Nfs4.Server, conn: *Connection, owner: []const u8, name: []const u8, access: u32, create: ?*const fn (*Xdr.Writer) anyerror!void) !struct { status: u32, sid: Nfs4.Server.Stateid, rflags: u32, attrset: [2]u32, deleg: u32 } {
    var a = try c.begin(srv, 2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0);
    try a.word(access);
    try a.word(0);
    try a.hyper(1);
    try a.bytes(owner);
    if (create) |f| {
        try a.word(1); // OPEN4_CREATE
        try a.word(0); // UNCHECKED4
        try f(a);
    } else try a.word(0);
    try a.word(0); // CLAIM_NULL
    try a.bytes(name);
    var res = try c.run(srv, conn);
    if (res.status != 0) return .{ .status = res.status, .sid = undefined, .rflags = 0, .attrset = .{ 0, 0 }, .deleg = 0 };
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .open, .ok);
    const sid = try Nfs4.Server.readStateid(&res.r);
    _ = try res.r.fixed(4 + 16);
    const rflags = try res.r.word();
    const words = try res.r.word();
    var set: [2]u32 = .{ 0, 0 };
    for (0..words) |i| {
        const x = try res.r.word();
        if (i < 2) set[i] = x;
    }
    return .{ .status = 0, .sid = sid, .rflags = rflags, .attrset = set, .deleg = try res.r.word() };
}

test "OPEN with create applies the mode and a size of 0, says so in attrset, and offers POSIX locks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "old", .data = "twelve bytes" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};

    const Attrs = struct {
        fn mode600(a: *Xdr.Writer) anyerror!void {
            try modeAttrs(a, 0o600);
        }
        fn size0(a: *Xdr.Writer) anyerror!void {
            try a.word(1);
            try a.word(1 << 4); // bit 4: size
            try a.bytes(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 });
        }
    };
    const made = try openAs(&c, server, &conn, "o", "new", 3, &Attrs.mode600);
    try std.testing.expectEqual(0, made.status);
    try std.testing.expectEqual(0x4, made.rflags & 0x4);
    try std.testing.expectEqual(1 << 1, made.attrset[1]);
    try std.testing.expectEqual(0o600, (Export.statAt(tmp.dir.handle, "new") catch unreachable).mode);

    const cut = try openAs(&c, server, &conn, "o", "old", 3, &Attrs.size0);
    try std.testing.expectEqual(0, cut.status);
    try std.testing.expectEqual(1 << 4, cut.attrset[0]);
    try std.testing.expectEqual(0, (Export.statAt(tmp.dir.handle, "old") catch unreachable).size);
}

pub fn lockNew(c: *Comp, srv: *Nfs4.Server, conn: *Connection, name: []const u8, open_sid: Nfs4.Server.Stateid, owner: []const u8, write: bool, offset: u64, length: u64) !struct { status: u32, r: Xdr.Reader } {
    var a = try c.begin(srv, 3);
    try lookupPath(a, &.{name});
    try a.word(@backingInt(Nfs4.Op.lock));
    try a.word(if (write) 2 else 1);
    try a.word(0); // reclaim
    try a.hyper(offset);
    try a.hyper(length);
    try a.word(1); // new lock owner
    try a.word(0);
    try a.word(open_sid.seqid);
    try a.fixed(&open_sid.other);
    try a.word(0);
    try a.hyper(1);
    try a.bytes(owner);
    var res = try c.run(srv, conn);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    try std.testing.expectEqual(@backingInt(Nfs4.Op.lock), try res.r.word());
    _ = try res.r.word();
    return .{ .status = res.status, .r = res.r };
}

pub fn sidOp(c: *Comp, srv: *Nfs4.Server, conn: *Connection, name: []const u8, op: Nfs4.Op, sid: Nfs4.Server.Stateid) !u32 {
    var a = try c.begin(srv, 3);
    try lookupPath(a, &.{name});
    try a.word(@backingInt(op));
    switch (op) {
        .close => try a.word(0),
        .locku => {
            try a.word(2);
            try a.word(0);
        },
        else => {},
    }
    try a.word(sid.seqid);
    try a.fixed(&sid.other);
    if (op == .locku) {
        try a.hyper(0);
        try a.hyper(std.math.maxInt(u64));
    }
    return (try c.run(srv, conn)).status;
}

test "a write lock refuses another owner's overlapping lock, LOCKT tests without holding, LOCKU frees, CLOSE and FREE_STATEID wait for the ranges to go" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789abcdef" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};

    const oa = try openAs(&c, server, &conn, "open-a", "f", 3, null);
    const ob = try openAs(&c, server, &conn, "open-b", "f", 3, null);
    try std.testing.expectEqual(0, oa.status);
    try std.testing.expectEqual(0, ob.status);

    var got = try lockNew(&c, server, &conn, "f", oa.sid, "lock-a", true, 0, 10);
    try std.testing.expectEqual(0, got.status);
    const la = try Nfs4.Server.readStateid(&got.r);
    try std.testing.expectEqual(1, la.seqid);

    // lock-b's read lock overlaps: DENIED, and the denial names lock-a's range
    got = try lockNew(&c, server, &conn, "f", ob.sid, "lock-b", false, 5, 1);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.denied), got.status);
    try std.testing.expectEqual(0, try got.r.hyper());
    try std.testing.expectEqual(10, try got.r.hyper());
    try std.testing.expectEqual(2, try got.r.word());
    _ = try got.r.hyper();
    try std.testing.expectEqualStrings("lock-a", try got.r.bytes());

    // LOCKT past the range: free
    var a = try c.begin(server, 3);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.lockt));
    try a.word(2);
    try a.hyper(10);
    try a.hyper(5);
    try a.hyper(1);
    try a.bytes("lock-b");
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);

    // CLOSE of open-a while lock-a holds a range: LOCKS_HELD; FREE_STATEID too
    try std.testing.expectEqual(@backingInt(Nfs4.Status.locks_held), try sidOp(&c, server, &conn, "f", .close, oa.sid));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.locks_held), try sidOp(&c, server, &conn, "f", .free_stateid, la));

    // LOCKU, and lock-b gets its lock
    try std.testing.expectEqual(0, try sidOp(&c, server, &conn, "f", .locku, la));
    got = try lockNew(&c, server, &conn, "f", ob.sid, "lock-b", false, 5, 1);
    try std.testing.expectEqual(0, got.status);
    const lb = try Nfs4.Server.readStateid(&got.r);

    // TEST_STATEID: lock-b's is good, lock-a's old seqid is old, a made-up one bad
    a = try c.begin(server, 1);
    try a.word(@backingInt(Nfs4.Op.test_stateid));
    try a.word(3);
    for ([_]Nfs4.Server.Stateid{ lb, la, .{ .seqid = 1, .other = @splat(7) } }) |x| {
        try a.word(x.seqid);
        try a.fixed(&x.other);
    }
    var res = try c.run(server, &conn);
    try expectOp(&res.r, .test_stateid, .ok);
    try std.testing.expectEqual(3, try res.r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try res.r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.old_stateid), try res.r.word());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), try res.r.word());

    // lock-a holds nothing now: FREE_STATEID ends it, and CLOSE of open-a goes through
    try std.testing.expectEqual(0, try sidOp(&c, server, &conn, "f", .free_stateid, .{ .seqid = 0, .other = la.other }));
    try std.testing.expectEqual(0, try sidOp(&c, server, &conn, "f", .close, oa.sid));
    // a lease that runs out takes lock-b's state with the client's opens
    _ = server.dropOpens(1);
    for (server.locks) |l| try std.testing.expect(l == null);
    for (server.ranges) |r| try std.testing.expect(r == null);
}

test "ACCESS grants modify, extend and delete on a writable export only" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};
    for ([_]bool{ false, true }) |writable| {
        server.setWritable(writable);
        var a = try c.begin(server, 3);
        try lookupPath(a, &.{"f"});
        try a.word(@backingInt(Nfs4.Op.access));
        try a.word(0x1f);
        var res = try c.run(server, &conn);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .access, .ok);
        try std.testing.expectEqual(0x1f, try res.r.word());
        try std.testing.expectEqual(@as(u32, if (writable) 0x1d else 0x01), try res.r.word());
    }
}

test "all_squash: the squashed ids' class of the mode decides the rights" {
    var e: Export = .{ .dir = undefined, .name = "", .key = @splat(0), .squash = .{ .uid = 501, .gid = 1000 } };
    const base: Export.Stat = .{ .kind = .file, .ino = 1, .mode = 0o754, .nlink = 1, .uid = 501, .gid = 1000, .size = 0, .atime = .{ .sec = 0, .nsec = 0 }, .mtime = .{ .sec = 0, .nsec = 0 }, .ctime = .{ .sec = 0, .nsec = 0 } };
    try std.testing.expectEqual(7, e.rights(base));
    var st = base;
    st.uid = 1002;
    try std.testing.expectEqual(5, e.rights(st)); // group class
    st.gid = 0;
    try std.testing.expectEqual(4, e.rights(st)); // other class
    e.squash = null;
    st.mode = 0o600;
    try std.testing.expectEqual(6, e.rights(st)); // barge's own ids: root reads and writes
}

test "data operations on a file ask as nfsd does with NFSD_MAY_OWNER_OVERRIDE: the owner passes whatever the mode, a read passes on the execute bit, a directory gets neither (#14)" {
    const e: Export = .{ .dir = undefined, .name = "", .key = @splat(0), .squash = .{ .uid = 501, .gid = 1000 } };
    var st: Export.Stat = .{ .kind = .file, .ino = 1, .mode = 0o000, .nlink = 1, .uid = 501, .gid = 1000, .size = 0, .atime = .{ .sec = 0, .nsec = 0 }, .mtime = .{ .sec = 0, .nsec = 0 }, .ctime = .{ .sec = 0, .nsec = 0 } };
    // the owner, mode 0 (created so, or chmod'ed after its OPEN): reads and writes
    try std.testing.expect(e.mayData(st, 4) and e.mayData(st, 2));
    // LOOKUP and READDIR ask the mode alone
    try std.testing.expectEqual(0, e.rights(st));
    st.uid = 1002;
    st.mode = 0o010; // group: execute only
    try std.testing.expect(e.mayData(st, 4) and !e.mayData(st, 2));
    st.mode = 0o060;
    try std.testing.expect(e.mayData(st, 4) and e.mayData(st, 2));
    st.gid = 0;
    st.mode = 0o674; // other: read only
    try std.testing.expect(e.mayData(st, 4) and !e.mayData(st, 2));
    st.mode = 0o770;
    try std.testing.expect(!e.mayData(st, 4) and !e.mayData(st, 2));
}

test "WRITE and READ with a lock stateid go to the open it was made under (the Linux client's choice once a process locks)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const o = try openAs(&c, server, &conn, "o", "f", 3, null);
    var got = try lockNew(&c, server, &conn, "f", o.sid, "l", true, 0, 4);
    try std.testing.expectEqual(0, got.status);
    const lsid = try Nfs4.Server.readStateid(&got.r);

    var a = try c.begin(server, 4);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.write));
    try a.word(lsid.seqid);
    try a.fixed(&lsid.other);
    try a.hyper(0);
    try a.word(2); // FILE_SYNC
    try a.bytes("AB");
    try a.word(@backingInt(Nfs4.Op.read));
    try a.word(lsid.seqid);
    try a.fixed(&lsid.other);
    try a.hyper(0);
    try a.word(4);
    const res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("AB23456789", try tmp.dir.readFile(io, "f", &buf));
}

test "SETATTR truncates under a write open, changes mode and times, and reports what it set" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const o = try openAs(&c, server, &conn, "o", "f", 3, null);

    // size 4 (bit 4), mode 0600 (bit 33), time_modify_set to the client's 1000000000.5 (bit 54)
    var vals: [64]u8 = undefined;
    var v: Xdr.Writer = .{ .buf = &vals };
    try v.hyper(4);
    try v.word(0o600);
    try v.word(1);
    try v.hyper(1_000_000_000);
    try v.word(500_000_000);
    const Run = struct {
        fn setattr(cc: *Comp, srv: *Nfs4.Server, cn: *Connection, st: Nfs4.Server.Stateid, values: []const u8) !struct { status: u32, set: [2]u32 } {
            var a = try cc.begin(srv, 3);
            try lookupPath(a, &.{"f"});
            try a.word(@backingInt(Nfs4.Op.setattr));
            try a.word(st.seqid);
            try a.fixed(&st.other);
            try a.word(2);
            try a.word(1 << 4);
            try a.word((1 << 1) | (1 << 22));
            try a.bytes(values);
            var res = try cc.run(srv, cn);
            try expectOp(&res.r, .putrootfh, .ok);
            try expectOp(&res.r, .lookup, .ok);
            try std.testing.expectEqual(@backingInt(Nfs4.Op.setattr), try res.r.word());
            _ = try res.r.word();
            try std.testing.expectEqual(3, try res.r.word());
            return .{ .status = res.status, .set = .{ try res.r.word(), try res.r.word() } };
        }
    };
    // a made-up stateid may not change the size, and nothing is set
    const bad = try Run.setattr(&c, server, &conn, .{ .seqid = 1, .other = @splat(7) }, v.written());
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), bad.status);
    try std.testing.expectEqual([2]u32{ 0, 0 }, bad.set);

    const good = try Run.setattr(&c, server, &conn, o.sid, v.written());
    try std.testing.expectEqual(0, good.status);
    try std.testing.expectEqual([2]u32{ 1 << 4, (1 << 1) | (1 << 22) }, good.set);
    const st = Export.statAt(tmp.dir.handle, "f") catch unreachable;
    try std.testing.expectEqual(4, st.size);
    try std.testing.expectEqual(0o600, st.mode);
    try std.testing.expectEqual(1_000_000_000, st.mtime.sec);
    try std.testing.expectEqual(500_000_000, st.mtime.nsec);
}

test "SETATTR owner and group on a squashed export are the squashed ids, numeric or user@domain (macOS); unsquashed, another owner is NFS4ERR_PERM, a name NFS4ERR_BADOWNER" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const before = try Export.statAt(tmp.dir.handle, "f");

    const Run = struct {
        /// SETATTR f owner and owner_group (bits 36, 37), anonymous stateid
        fn chown(cc: *Comp, srv: *Nfs4.Server, cn: *Connection, owner: []const u8, group: []const u8) !struct { status: u32, set: [2]u32 } {
            var a = try cc.begin(srv, 3);
            try lookupPath(a, &.{"f"});
            try a.word(@backingInt(Nfs4.Op.setattr));
            try a.word(0);
            try a.fixed(&@as([12]u8, @splat(0)));
            try a.word(2);
            try a.word(0);
            try a.word((1 << 4) | (1 << 5));
            var vals: [64]u8 = undefined;
            var v: Xdr.Writer = .{ .buf = &vals };
            try v.bytes(owner);
            try v.bytes(group);
            try a.bytes(v.written());
            var res = try cc.run(srv, cn);
            try expectOp(&res.r, .putrootfh, .ok);
            try expectOp(&res.r, .lookup, .ok);
            try std.testing.expectEqual(@backingInt(Nfs4.Op.setattr), try res.r.word());
            _ = try res.r.word();
            try std.testing.expectEqual(3, try res.r.word());
            const set: [2]u32 = .{ try res.r.word(), try res.r.word() };
            _ = try res.r.word();
            return .{ .status = res.status, .set = set };
        }
    };

    server.setSquash(.{ .uid = before.uid, .gid = before.gid });
    for ([_][2][]const u8{ .{ "4242", "4242" }, .{ "art@localdomain", "staff@localdomain" } }) |ids| {
        const squashed = try Run.chown(&c, server, &conn, ids[0], ids[1]);
        try std.testing.expectEqual(0, squashed.status);
        try std.testing.expectEqual([2]u32{ 0, (1 << 4) | (1 << 5) }, squashed.set);
        const after = try Export.statAt(tmp.dir.handle, "f");
        try std.testing.expectEqual(before.uid, after.uid);
        try std.testing.expectEqual(before.gid, after.gid);
    }

    server.setSquash(null);
    const named = try Run.chown(&c, server, &conn, "art@localdomain", "staff@localdomain");
    try std.testing.expectEqual(@backingInt(Nfs4.Status.badowner), named.status);
    try std.testing.expectEqual([2]u32{ 0, 0 }, named.set);

    // root may give a file away; the Linux build has no libc
    if ((if (@import("builtin").os.tag == .linux) std.os.linux.getuid() else std.c.getuid()) == 0) return;
    const own = try Run.chown(&c, server, &conn, "4242", "4242");
    try std.testing.expectEqual(@backingInt(Nfs4.Status.perm), own.status);
    try std.testing.expectEqual([2]u32{ 0, 0 }, own.set);
}

test "named attributes: OPENATTR, OPEN with create, WRITE, READ, READDIR and REMOVE keep a file's xattrs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "data" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};

    // PUTROOTFH LOOKUP f OPENATTR OPEN(create "com.test") WRITE READ
    var a = try c.begin(server, 6);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.openattr));
    try a.word(0);
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0);
    try a.word(3);
    try a.word(0);
    try a.hyper(1);
    try a.bytes("o");
    try a.word(1);
    try a.word(0);
    try emptyAttrs(a);
    try a.word(0);
    try a.bytes("com.test");
    try a.word(@backingInt(Nfs4.Op.write));
    for ([_]u32{ 1, 0, 0, 0 }) |v| try a.word(v); // the current stateid
    try a.hyper(0);
    try a.word(2);
    try a.bytes("hello");
    try a.word(@backingInt(Nfs4.Op.read));
    for ([_]u32{ 1, 0, 0, 0 }) |v| try a.word(v);
    try a.hyper(1);
    try a.word(100);
    var res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    try expectOp(&res.r, .openattr, .ok);
    try expectOp(&res.r, .open, .ok);
    _ = try Nfs4.Server.readStateid(&res.r);
    _ = try res.r.fixed(4 + 16 + 4);
    const words = try res.r.word();
    _ = try res.r.fixed(4 * words);
    try std.testing.expectEqual(0, try res.r.word()); // OPEN_DELEGATE_NONE
    try expectOp(&res.r, .write, .ok);
    _ = try res.r.fixed(4 + 4 + 8);
    try expectOp(&res.r, .read, .ok);
    try std.testing.expectEqual(1, try res.r.word()); // eof
    try std.testing.expectEqualStrings("ello", try res.r.bytes());

    // the value is the file's own xattr
    var buf: [Export.xattr_max]u8 = undefined;
    const fh = try server.rootExport().child(server.rootExport().root, "f");
    const n = try server.rootExport().xattrGet(fh, "com.test", &buf);
    try std.testing.expectEqualStrings("hello", buf[0..n]);

    // READDIR of the attribute directory names it; REMOVE takes it away
    a = try c.begin(server, 4);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.openattr));
    try a.word(0);
    try a.word(@backingInt(Nfs4.Op.readdir));
    try a.hyper(0);
    try a.fixed(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 });
    try a.word(4096);
    try a.word(4096);
    try a.word(0);
    res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    try expectOp(&res.r, .openattr, .ok);
    try expectOp(&res.r, .readdir, .ok);
    _ = try res.r.fixed(8);
    // macOS gives files attributes of its own (com.apple.provenance): look among them
    var seen = false;
    while (try res.r.word() == 1) {
        _ = try res.r.hyper();
        if (std.mem.eql(u8, try res.r.bytes(), "com.test")) seen = true;
        const nw = try res.r.word(); // fattr4: its bitmap, then its values
        _ = try res.r.fixed(4 * nw);
        _ = try res.r.bytes();
    }
    try std.testing.expect(seen);

    // The attribute directory is NF4ATTRDIR (8) and the attribute NF4NAMEDATTR (9). The macOS
    // client neither lists nor removes in an attribute directory whose type is anything else.
    a = try c.begin(server, 6);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.openattr));
    try a.word(0);
    for (0..2) |i| {
        if (i == 1) {
            try a.word(@backingInt(Nfs4.Op.lookup));
            try a.bytes("com.test");
        }
        try a.word(@backingInt(Nfs4.Op.getattr));
        try a.word(1);
        try a.word(@as(u32, 1) << Nfs4.nfs4.Attr.type);
    }
    res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    try expectOp(&res.r, .openattr, .ok);
    for ([_]Nfs4.nfs4.Ftype{ .attrdir, .namedattr }, 0..) |ftype, i| {
        if (i == 1) try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .getattr, .ok);
        const nw = try res.r.word(); // the answered bitmap: type alone
        try std.testing.expectEqual(@as(u32, 1) << Nfs4.nfs4.Attr.type, try res.r.word());
        for (1..nw) |_| try std.testing.expectEqual(0, try res.r.word());
        var v: Xdr.Reader = .{ .buf = try res.r.bytes() };
        try std.testing.expectEqual(@backingInt(ftype), try v.word());
    }

    a = try c.begin(server, 4);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.openattr));
    try a.word(0);
    try a.word(@backingInt(Nfs4.Op.remove));
    try a.bytes("com.test");
    res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try std.testing.expectError(error.NoAttr, server.rootExport().xattrGet(fh, "com.test", &buf));
}

test "named attributes: WRITE takes the open's stateid or the anonymous and bypass ones, READ these too, and the one CLOSE leaves is bad" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "data" });
    const sid: [16]u8 = @splat(0xab);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const anonymous = [_]u32{ 0, 0, 0, 0 };
    const bypass = [_]u32{ 0xffff_ffff, 0xffff_ffff, 0xffff_ffff, 0xffff_ffff };
    const current = [_]u32{ 1, 0, 0, 0 };

    // PUTROOTFH LOOKUP f OPENATTR OPEN(create "com.test") WRITE(open's) CLOSE READ(current = what CLOSE left)
    var a = try c.begin(server, 7);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.openattr));
    try a.word(0);
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0);
    try a.word(3);
    try a.word(0);
    try a.hyper(1);
    try a.bytes("o");
    try a.word(1);
    try a.word(0);
    try emptyAttrs(a);
    try a.word(0);
    try a.bytes("com.test");
    try a.word(@backingInt(Nfs4.Op.write));
    for (current) |v| try a.word(v);
    try a.hyper(0);
    try a.word(2);
    try a.bytes("hello");
    try a.word(@backingInt(Nfs4.Op.close));
    try a.word(0);
    for (current) |v| try a.word(v);
    try a.word(@backingInt(Nfs4.Op.read));
    for (current) |v| try a.word(v);
    try a.hyper(0);
    try a.word(100);
    var res = try c.run(server, &conn);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    try expectOp(&res.r, .openattr, .ok);
    try expectOp(&res.r, .open, .ok);
    _ = try Nfs4.Server.readStateid(&res.r);
    _ = try res.r.fixed(4 + 16 + 4);
    const words = try res.r.word();
    _ = try res.r.fixed(4 * words);
    try std.testing.expectEqual(0, try res.r.word()); // OPEN_DELEGATE_NONE
    try expectOp(&res.r, .write, .ok);
    _ = try res.r.fixed(4 + 4 + 8);
    try expectOp(&res.r, .close, .ok);
    _ = try Nfs4.Server.readStateid(&res.r);
    try expectOp(&res.r, .read, .bad_stateid);

    // WRITE with either special stateid: written, as a WRITE of the file is (§8.2.3; dk 1879)
    for ([_][4]u32{ anonymous, bypass }) |special| {
        a = try c.begin(server, 5);
        try lookupPath(a, &.{"f"});
        try a.word(@backingInt(Nfs4.Op.openattr));
        try a.word(0);
        try a.word(@backingInt(Nfs4.Op.lookup));
        try a.bytes("com.test");
        try a.word(@backingInt(Nfs4.Op.write));
        for (special) |v| try a.word(v);
        try a.hyper(0);
        try a.word(2);
        try a.bytes("HELLO");
        res = try c.run(server, &conn);
        try std.testing.expectEqual(0, res.status);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .openattr, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .write, .ok);
    }

    // READ with either: allowed (the macOS client reads named attributes this way)
    a = try c.begin(server, 6);
    try lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.openattr));
    try a.word(0);
    try a.word(@backingInt(Nfs4.Op.lookup));
    try a.bytes("com.test");
    for ([_][4]u32{ anonymous, bypass }) |special| {
        try a.word(@backingInt(Nfs4.Op.read));
        for (special) |v| try a.word(v);
        try a.hyper(0);
        try a.word(100);
    }
    res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    try expectOp(&res.r, .openattr, .ok);
    try expectOp(&res.r, .lookup, .ok);
    for (0..2) |_| {
        try expectOp(&res.r, .read, .ok);
        try std.testing.expectEqual(1, try res.r.word()); // eof
        try std.testing.expectEqualStrings("HELLO", try res.r.bytes());
    }
}

test "VERIFY and NVERIFY compare a fattr4 with the object's: size 10 matches, size 11 does not, rdattr_error is INVAL" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789" });
    const sid: [16]u8 = @splat(0xac);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const Case = struct { op: Nfs4.Op, bit: u5, size: u64, want: Nfs4.Status };
    for ([_]Case{
        .{ .op = .verify, .bit = 4, .size = 10, .want = .ok },
        .{ .op = .verify, .bit = 4, .size = 11, .want = .not_same },
        .{ .op = .nverify, .bit = 4, .size = 10, .want = .same },
        .{ .op = .nverify, .bit = 4, .size = 11, .want = .ok },
        .{ .op = .verify, .bit = 11, .size = 0, .want = .inval },
    }) |k| {
        var a = try c.begin(server, 3);
        try lookupPath(a, &.{"f"});
        try a.word(@backingInt(k.op));
        try a.word(1);
        try a.word(@as(u32, 1) << k.bit);
        var v: [8]u8 = undefined;
        std.mem.writeInt(u64, &v, k.size, .big);
        try a.bytes(&v);
        var res = try c.run(server, &conn);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, k.op, k.want);
    }
}

test "64 live owners keep distinct clientids, a full table reuses a known owner, and zero verifier is valid" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    const Run = struct {
        fn exchange(s: *Nfs4.Server, owner: []const u8, verifier: u8) !Nfs4.Status {
            var args: [256]u8 = undefined;
            var out: [512]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args };
            try a.fixed(&@as([8]u8, @splat(verifier)));
            try a.bytes(owner);
            for (0..3) |_| try a.word(0);
            var r: Xdr.Reader = .{ .buf = a.written() };
            var w: Xdr.Writer = .{ .buf = &out };
            return s.exchangeId(&r, &w);
        }
    };
    for (0..Nfs4.Server.max_clients) |i| {
        var name: [32]u8 = undefined;
        const owner = try std.fmt.bufPrint(&name, "owner-{d}", .{i});
        try std.testing.expectEqual(Nfs4.Status.ok, try Run.exchange(server, owner, 0));
        try std.testing.expectEqual((@as(u64, 7) << 32) | (i + 1), server.findOwner(owner).?.clientid);
    }
    try std.testing.expectEqual(Nfs4.Status.resource, try Run.exchange(server, "overflow", 1));
    const id = server.findOwner("owner-0").?.clientid;
    try std.testing.expectEqual(Nfs4.Status.ok, try Run.exchange(server, "owner-0", 0));
    try std.testing.expectEqual(id, server.findOwner("owner-0").?.clientid);
    try std.testing.expectEqual(Nfs4.Status.ok, try Run.exchange(server, "owner-0", 1));
    try std.testing.expect(id != server.findOwner("owner-0").?.clientid);
    try std.testing.expectEqual(Nfs4.Status.resource, try Run.exchange(server, "overflow", 1));
}

test "EXCHANGE_ID takes a client owner up to NFS4_OPAQUE_LIMIT (macOS 27 sends 151 bytes), longer is NFS4ERR_RESOURCE" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    const Run = struct {
        fn exchange(s: *Nfs4.Server, owner: []const u8) !Nfs4.Status {
            var args: [1100]u8 = undefined;
            var out: [512]u8 = undefined;
            var a: Xdr.Writer = .{ .buf = &args };
            try a.fixed(&@as([8]u8, @splat(1)));
            try a.bytes(owner);
            for (0..3) |_| try a.word(0);
            var r: Xdr.Reader = .{ .buf = a.written() };
            var w: Xdr.Writer = .{ .buf = &out };
            return s.exchangeId(&r, &w);
        }
    };
    var owner: [Nfs4.Server.max_client_owner + 1]u8 = undefined;
    for (&owner, 0..) |*b, i| b.* = @truncate(i);
    for ([_]usize{ 151, Nfs4.Server.max_client_owner }) |n| {
        try std.testing.expectEqual(Nfs4.Status.ok, try Run.exchange(server, owner[0..n]));
        try std.testing.expect(server.findOwner(owner[0..n]) != null);
    }
    try std.testing.expectEqual(Nfs4.Status.resource, try Run.exchange(server, &owner));
}

test "CREATE_SESSION minorversion survives into the encoded CB_COMPOUND behind its variable-length tag" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    var conn = testConn(server);
    for ([_]u32{ 1, 2 }) |minor| {
        testClient(server, 0, 5, 0);
        var args: [512]u8 = undefined;
        var out: [512]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args };
        try a.bytes("create");
        try a.word(minor);
        try a.word(1);
        try a.word(@backingInt(Nfs4.Op.create_session));
        try a.hyper(5);
        try a.word(1);
        try a.word(0);
        const attrs: Nfs4.ChannelAttrs = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 4096, .maxoperations = 16, .maxrequests = 4, .rdma_ird = null };
        try attrs.write(&a);
        try attrs.write(&a);
        try a.word(0);
        try a.word(0);
        var w: Xdr.Writer = .{ .buf = &out };
        _ = try server.compound(testCall(a.written()), &w, &conn);
        const session = &server.clients[0].?.session.?;
        try std.testing.expectEqual(minor, session.minor);
        server.delegs[0] = .{ .fh = server.rootExport().root, .gen = 10, .clientid = 5, .file = undefined };
        w.pos = 0;
        try @import("nfs/delegations.zig").encodeRecall(server, session, &server.delegs[0].?, 0, &w);
        var r: Xdr.Reader = .{ .buf = w.written() };
        for (0..6) |_| _ = try r.word(); // RPC call header
        _ = try r.word(); // credential flavor
        _ = try r.bytes(); // credential body
        _ = try r.word(); // verifier flavor
        _ = try r.bytes(); // verifier body
        try std.testing.expectEqualStrings("barge recall", try r.bytes());
        try std.testing.expectEqual(minor, try r.word());
        try std.testing.expectEqual(0, try r.word());
        try std.testing.expectEqual(2, try r.word());
        try std.testing.expectEqual(Nfs4.cb_sequence, try r.word());
        try std.testing.expectEqualSlices(u8, &session.id, try r.fixed(16));
    }
}

test "recovery records are lazy, failed grants stay unrecorded, and persistence is once per owner" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testClient(server, 0, 1, 0);
    const client = &server.clients[0].?;
    @memcpy(client.owner[0..5], "owner");
    client.owner_len = 5;
    try std.testing.expect(!server.hasRecord("owner"));
    try tmp.dir.deleteDir(server.io, "barge.clients");
    if (server.ensureRecord(client)) |_| return error.ExpectedRecordFailure else |_| {}
    try std.testing.expect(!client.persisted);
    try std.testing.expect(!client.recorded);
    try tmp.dir.createDir(server.io, "barge.clients", .default_dir);
    try server.ensureRecord(client);
    try std.testing.expect(client.persisted);
    try std.testing.expect(server.hasRecord("owner"));
    try std.testing.expect(!client.recorded); // no previous-boot eligibility was fabricated
    // Repeated grants must not perform I/O, even if the state directory is unavailable.
    const state_dir = server.state_dir;
    server.state_dir = .{ .handle = -1 };
    try server.ensureRecord(client);
    server.state_dir = state_dir;
}

test "SEQUENCE announces restart reclaim until global completion and never reopens a finished reclaim phase" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, @splat(0xab), 16);
    server.clients[0].?.recorded = true;
    server.clients[0].?.reclaimed = false;
    var conn = testConn(server);
    var c: Comp = .{};
    var a = try c.begin(server, 1);
    try a.word(@backingInt(Nfs4.Op.reclaim_complete));
    try a.word(0);
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    // SEQUENCE result starts after the compound status, tag and count.
    var r: Xdr.Reader = .{ .buf = &c.out };
    _ = try r.word();
    _ = try r.bytes();
    _ = try r.word();
    _ = try r.fixed(8 + 16 + 4 * 4);
    try std.testing.expectEqual(0x100, try r.word());
    try std.testing.expect(server.clients[0].?.reclaimed);
    try std.testing.expect(!server.clients[0].?.persisted);
    try std.testing.expect(!server.hasRecord(""));
    a = try c.begin(server, 1);
    try a.word(@backingInt(Nfs4.Op.reclaim_complete));
    try a.word(0);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.complete_already), (try c.run(server, &conn)).status);
    r = .{ .buf = &c.out };
    _ = try r.word();
    _ = try r.bytes();
    _ = try r.word();
    _ = try r.fixed(8 + 16 + 4 * 4);
    try std.testing.expectEqual(0, try r.word());
}

test "READ_PLUS encodes offsets and EOF within session/cache bounds; SEEK checks types and EOF" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "abcdefghij" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, @splat(0xab), 16);
    const fh = try server.rootExport().child(server.rootExport().root, "f");
    var conn = testConn(server);
    var seq: Nfs4.Server.Sequenced = .{ .body_at = 0, .count_at = 0, .conn = &conn, .clientid = 1, .minor = 2 };
    var args: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args };
    try a.fixed(&@as([16]u8, @splat(0))); // anonymous stateid
    try a.hyper(3);
    try a.word(1000);
    var r: Xdr.Reader = .{ .buf = a.written() };
    var w: Xdr.Writer = .{ .buf = &out };
    const extended = @import("nfs/extended.zig");
    try std.testing.expectEqual(Nfs4.Status.ok, try extended.readPlus(server, &r, &w, fh, &seq));
    r = .{ .buf = w.written() };
    try std.testing.expectEqual(@backingInt(Nfs4.Op.read_plus), try r.word());
    try std.testing.expectEqual(0, try r.word());
    try std.testing.expectEqual(1, try r.word()); // EOF
    try std.testing.expectEqual(1, try r.word()); // segment count
    try std.testing.expectEqual(0, try r.word()); // DATA
    try std.testing.expectEqual(3, try r.hyper());
    try std.testing.expectEqualStrings("defghij", try r.bytes());
    a.pos = 16;
    try a.hyper(11);
    try a.word(0);
    r = .{ .buf = a.written() };
    w.pos = 0;
    try std.testing.expectEqual(Nfs4.Status.nxio, try extended.seek(server, &r, &w, fh, &seq));
    r = .{ .buf = a.written() };
    w.pos = 0;
    try std.testing.expectEqual(Nfs4.Status.isdir, try extended.seek(server, &r, &w, server.rootExport().root, &seq));
    server.setWritable(false);
    a.pos = 16;
    try a.hyper(0);
    try a.hyper(10);
    r = .{ .buf = a.written() };
    w.pos = 0;
    try std.testing.expectEqual(Nfs4.Status.rofs, try extended.allocate(server, .allocate, &r, &w, fh, &seq));
}

test "record write, file sync and directory sync failures refuse OPEN without publishing state" {
    const Hooks = struct {
        var fail_write = false;
        var fail_sync: usize = 0;
        var sync_calls: usize = 0;
        fn write(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
            if (fail_write) return error.InputOutput;
            return std.testing.io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
        }
        fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
            sync_calls += 1;
            if (sync_calls == fail_sync) return error.InputOutput;
            return std.testing.io.vtable.fileSync(userdata, file);
        }
    };
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "data" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, @splat(0xab), 16);
    @memcpy(server.clients[0].?.owner[0..5], "owner");
    server.clients[0].?.owner_len = 5;
    var vtable = std.testing.io.vtable.*;
    vtable.fileWritePositional = Hooks.write;
    vtable.fileSync = Hooks.sync;
    server.io.vtable = &vtable;
    var conn = testConn(server);
    var c: Comp = .{};
    for (0..3) |failure| {
        Hooks.fail_write = failure == 0;
        Hooks.fail_sync = failure;
        Hooks.sync_calls = 0;
        const response = try openAs(&c, server, &conn, "o", "f", 1, null);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.serverfault), response.status);
        try std.testing.expect(!server.clients[0].?.persisted);
        for (server.opens) |entry| try std.testing.expect(entry == null);
    }
    Hooks.fail_write = false;
    Hooks.fail_sync = 0;
    Hooks.sync_calls = 0;
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "o", "f", 1, null)).status);
    try std.testing.expectEqual(2, Hooks.sync_calls);
    try std.testing.expect(server.clients[0].?.persisted);
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "o", "f", 1, null)).status);
    try std.testing.expectEqual(2, Hooks.sync_calls);
}

/// PUTROOTFH LOOKUP `name`, then WRITE `data` at offset 0 with `stable`
/// (when `sid` is given) or COMMIT of the whole file: the operation's
/// status and, when it is OK, the write verifier it returned.
fn writeOrCommit(c: *Comp, srv: *Nfs4.Server, conn: *Connection, name: []const u8, sid: ?Nfs4.Server.Stateid, stable: u32, data: []const u8) !struct { status: Nfs4.Status, verf: [8]u8 } {
    var a = try c.begin(srv, 3);
    try lookupPath(a, &.{name});
    if (sid) |s| {
        try a.word(@backingInt(Nfs4.Op.write));
        try a.word(s.seqid);
        try a.fixed(&s.other);
        try a.hyper(0);
        try a.word(stable);
        try a.bytes(data);
    } else {
        try a.word(@backingInt(Nfs4.Op.commit));
        try a.hyper(0);
        try a.word(0);
    }
    var res = try c.run(srv, conn);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    _ = try res.r.word(); // WRITE or COMMIT
    const status: Nfs4.Status = @fromBackingInt(try res.r.word());
    var verf: [8]u8 = @splat(0);
    if (status == .ok) {
        if (sid != null) _ = try res.r.fixed(4 + 4); // count, committed
        @memcpy(&verf, try res.r.fixed(8));
    }
    return .{ .status = status, .verf = verf };
}

test "a full disk, a quota and a failed sync reach the client as NOSPC, DQUOT, FBIG or IO, and move the write verifier (#15)" {
    const Hooks = struct {
        var write_err: ?Io.File.WritePositionalError = null;
        var sync_err: ?Io.File.SyncError = null;
        fn write(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
            if (write_err) |e| return e;
            return std.testing.io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
        }
        fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
            if (sync_err) |e| return e;
            return std.testing.io.vtable.fileSync(userdata, file);
        }
    };
    // one errno, whichever name it arrives under: barge's own (Export.check) or std's
    const fsStatus = @import("nfs/compound.zig").fsStatus;
    try std.testing.expectError(error.InputOutput, Export.check(.IO));
    try std.testing.expectError(error.NoSpace, Export.check(.NOSPC));
    const Case = struct { err: anyerror, status: Nfs4.Status };
    for ([_]Case{
        .{ .err = error.NoSpace, .status = .nospc },
        .{ .err = error.NoSpaceLeft, .status = .nospc },
        .{ .err = error.Quota, .status = .dquot },
        .{ .err = error.DiskQuota, .status = .dquot },
        .{ .err = error.FileTooBig, .status = .fbig },
        .{ .err = error.InputOutput, .status = .io },
        .{ .err = error.AccessDenied, .status = .access },
    }) |case| try std.testing.expectEqual(case.status, fsStatus(case.err));

    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "data" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src", .data = "source bytes" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, @splat(0xab), 16);
    var vtable = std.testing.io.vtable.*;
    vtable.fileWritePositional = Hooks.write;
    vtable.fileSync = Hooks.sync;
    server.io.vtable = &vtable;
    defer {
        Hooks.write_err = null;
        Hooks.sync_err = null;
    }
    var conn = testConn(server);
    var c: Comp = .{};
    const opened = try openAs(&c, server, &conn, "o", "f", 3, null);
    try std.testing.expectEqual(0, opened.status);
    const sid = opened.sid;
    const clientid = server.clients[0].?.clientid;

    // an UNSTABLE write and its COMMIT agree on the verifier
    const first = try writeOrCommit(&c, server, &conn, "f", sid, 0, "xy");
    try std.testing.expectEqual(Nfs4.Status.ok, first.status);
    var verf = first.verf;
    try std.testing.expectEqualSlices(u8, &verf, &(try writeOrCommit(&c, server, &conn, "f", null, 0, "")).verf);

    // each write failure is its own status, and each moves the verifier on
    const WriteCase = struct { err: Io.File.WritePositionalError, status: Nfs4.Status };
    for ([_]WriteCase{
        .{ .err = error.NoSpaceLeft, .status = .nospc },
        .{ .err = error.DiskQuota, .status = .dquot },
        .{ .err = error.FileTooBig, .status = .fbig },
        .{ .err = error.InputOutput, .status = .io },
    }) |case| {
        Hooks.write_err = case.err;
        try std.testing.expectEqual(case.status, (try writeOrCommit(&c, server, &conn, "f", sid, 0, "xy")).status);
        Hooks.write_err = null;
        const after = try writeOrCommit(&c, server, &conn, "f", null, 0, "");
        try std.testing.expectEqual(Nfs4.Status.ok, after.status);
        try std.testing.expect(!std.mem.eql(u8, &verf, &after.verf));
        verf = after.verf;
    }

    // a sync that fails: a FILE_SYNC write and a COMMIT both say so, never OK
    Hooks.sync_err = error.InputOutput;
    try std.testing.expectEqual(Nfs4.Status.io, (try writeOrCommit(&c, server, &conn, "f", sid, 2, "xy")).status);
    Hooks.sync_err = error.NoSpaceLeft;
    try std.testing.expectEqual(Nfs4.Status.nospc, (try writeOrCommit(&c, server, &conn, "f", null, 0, "")).status);
    Hooks.sync_err = null;
    const synced = try writeOrCommit(&c, server, &conn, "f", null, 0, "");
    try std.testing.expectEqual(Nfs4.Status.ok, synced.status);
    try std.testing.expect(!std.mem.eql(u8, &verf, &synced.verf));
    // the verifier is quiet when nothing fails, and the boot half has not moved
    try std.testing.expectEqualSlices(u8, &synced.verf, &(try writeOrCommit(&c, server, &conn, "f", null, 0, "")).verf);
    try std.testing.expectEqualSlices(u8, verf[0..4], synced.verf[0..4]);

    // the client's state outlived all of it: same clientid, the same open writes
    try std.testing.expectEqual(clientid, server.clients[0].?.clientid);
    const last = try writeOrCommit(&c, server, &conn, "f", sid, 2, "ok");
    try std.testing.expectEqual(Nfs4.Status.ok, last.status);
    try std.testing.expectEqualSlices(u8, &synced.verf, &last.verf);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("okta", try tmp.dir.readFile(std.testing.io, "f", &buf));

    // COPY into the file on a full disk: the macOS stand-in for
    // copy_file_range writes through Io (Linux's copy goes round it)
    if (@import("builtin").os.tag != .linux) {
        Hooks.write_err = error.NoSpaceLeft;
        var a = try c.begin(server, 6);
        std.mem.writeInt(u32, c.args[8..12], 2, .big); // COPY is minor version 2
        try lookupPath(a, &.{"src"});
        try a.word(@backingInt(Nfs4.Op.savefh));
        try lookupPath(a, &.{"f"});
        try a.word(@backingInt(Nfs4.Op.copy));
        try a.word(0); // source: the anonymous stateid
        try a.fixed(&@as([12]u8, @splat(0)));
        try a.word(sid.seqid);
        try a.fixed(&sid.other);
        for ([_]u64{ 0, 0, 0 }) |v| try a.hyper(v); // offsets, count 0: all of it
        for ([_]u32{ 1, 1, 0 }) |v| try a.word(v); // consecutive, synchronous, no source server
        var res = try c.run(server, &conn);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.nospc), res.status);
        for ([_]Nfs4.Op{ .putrootfh, .lookup, .savefh, .putrootfh, .lookup }) |op| try expectOp(&res.r, op, .ok);
        try expectOp(&res.r, .copy, .nospc);
        Hooks.write_err = null;
        try std.testing.expect(!std.mem.eql(u8, &synced.verf, &(try writeOrCommit(&c, server, &conn, "f", null, 0, "")).verf));
    }
}

test "grace purge revokes incomplete reclaimed state and session while preserving completed owners" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .purged = false, .reclaimers = 2 };
    testSession(server, @splat(0xab), 16);
    server.clients[0].?.owner_len = 1;
    server.clients[0].?.owner[0] = 'a';
    server.clients[0].?.reclaimed = false;
    server.clients[0].?.recorded = true;
    try server.ensureRecord(&server.clients[0].?);
    testClient(server, 1, 2, server.now());
    server.clients[1].?.owner_len = 1;
    server.clients[1].?.owner[0] = 'b';
    server.clients[1].?.reclaimed = true;
    try server.ensureRecord(&server.clients[1].?);
    _ = server.allocOpen(server.rootExport().root, 1, 0, 1, "o").?;
    server.purgeRecords();
    try std.testing.expect(server.clients[0] == null);
    try std.testing.expectEqual(0, server.countOpens(1));
    try std.testing.expect(!server.hasRecord("a"));
    try std.testing.expect(server.hasRecord("b"));
    try std.testing.expect(server.clients[1] != null);
}

/// BIND_CONN_TO_SESSION for the test session, alone or followed by
/// PUTROOTFH; returns the compound's status and the reader after it.
fn bindConnCompound(server: *Nfs4.Server, conn: *Connection, sid: [16]u8, dir: u32, also: bool, out: []u8) !struct { status: u32, r: Xdr.Reader } {
    var args_buf: [128]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &args_buf };
    try a.bytes("bind");
    try a.word(1);
    try a.word(if (also) 2 else 1);
    try a.word(@backingInt(Nfs4.Op.bind_conn_to_session));
    try a.fixed(&sid);
    try a.word(dir);
    try a.word(0); // no RDMA
    if (also) try a.word(@backingInt(Nfs4.Op.putrootfh));
    var w: Xdr.Writer = .{ .buf = out };
    _ = try server.compound(testCall(a.written()), &w, conn);
    var r: Xdr.Reader = .{ .buf = w.written() };
    const status = try r.word();
    _ = try r.bytes();
    _ = try r.word();
    return .{ .status = status, .r = r };
}

/// PUTROOTFH, LOOKUP each name of `path`, then `op` if given: READ with
/// `sid`, READDIR, LOOKUPP or OPENATTR+READDIR. The compound's status.
pub fn onPath(c: *Comp, srv: *Nfs4.Server, conn: *Connection, path: []const []const u8, op: ?Nfs4.Op, sid: Nfs4.Server.Stateid) !Nfs4.Status {
    const extra: u32 = if (op) |o| (if (o == .openattr) 2 else 1) else 0;
    var a = try c.begin(srv, @intCast(1 + path.len + extra));
    try lookupPath(a, path);
    if (op) |o| {
        try a.word(@backingInt(o));
        switch (o) {
            .read => {
                try a.word(sid.seqid);
                try a.fixed(&sid.other);
                try a.hyper(0);
                try a.word(64);
            },
            .readdir, .openattr => {
                if (o == .openattr) {
                    try a.word(0); // createdir false
                    try a.word(@backingInt(Nfs4.Op.readdir));
                }
                try a.hyper(0);
                try a.fixed(&@as([8]u8, @splat(0)));
                try a.word(1024);
                try a.word(4096);
                try a.word(0); // no attributes
            },
            .write => {
                try a.word(sid.seqid);
                try a.fixed(&sid.other);
                try a.hyper(0);
                try a.word(2); // FILE_SYNC4
                try a.bytes("XY");
            },
            .lookupp => {},
            else => unreachable,
        }
    }
    return @fromBackingInt((try c.run(srv, conn)).status);
}

test "with SQUASH, LOOKUP, LOOKUPP, READDIR, READ, the COPY source and named attributes ask the mode, as nfsd does; the anonymous stateid honours deny-read and grace, the bypass one neither (#14)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "closed", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "closed/inside", .data = "inside" });
    try tmp.dir.createDir(io, "search", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "search/f", .data = "searchable" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private", .data = "private" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared", .data = "shared" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dst", .data = "" });
    // squashed to another uid in the files' own group: the group bits decide
    for ([_]struct { []const u8, u32 }{ .{ "closed", 0o700 }, .{ "search", 0o710 }, .{ "private", 0o600 }, .{ "shared", 0o640 }, .{ "dst", 0o660 } }) |m|
        try tmp.dir.setFilePermissions(io, m[0], .fromMode(@intCast(m[1])), .{});
    const st = try Export.statAt(tmp.dir.handle, "shared");
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    server.setSquash(.{ .uid = st.uid +% 4242, .gid = st.gid });
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const anonymous: Nfs4.Server.Stateid = .{ .seqid = 0, .other = @splat(0) };
    const bypass: Nfs4.Server.Stateid = .{ .seqid = 0xffff_ffff, .other = @splat(0xff) };

    // search on the directory for LOOKUP and LOOKUPP, read for READDIR
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"closed"}, null, anonymous));
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{ "closed", "inside" }, null, anonymous));
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"closed"}, .lookupp, anonymous));
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"closed"}, .readdir, anonymous));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{ "search", "f" }, .read, anonymous));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"search"}, .lookupp, anonymous));
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"search"}, .readdir, anonymous));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{}, .readdir, anonymous));

    // read on the file, whichever stateid: the special ones and an open's
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"private"}, .read, anonymous));
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"private"}, .read, bypass));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"shared"}, .read, anonymous));
    const opened = try openAs(&c, server, &conn, "o", "shared", 1, null);
    try std.testing.expectEqual(0, opened.status);
    try tmp.dir.setFilePermissions(io, "shared", .fromMode(0o600), .{}); // after the OPEN
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"shared"}, .read, opened.sid));
    try tmp.dir.setFilePermissions(io, "shared", .fromMode(0o640), .{});
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"shared"}, .read, opened.sid));

    // named attributes are as readable as their file
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"private"}, .openattr, anonymous));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"shared"}, .openattr, anonymous));

    // the COPY source
    const dst = try openAs(&c, server, &conn, "o", "dst", 3, null);
    try std.testing.expectEqual(0, dst.status);
    for ([_]struct { []const u8, Nfs4.Status }{ .{ "private", .access }, .{ "shared", .ok } }) |case| {
        var a = try c.begin(server, 6);
        std.mem.writeInt(u32, c.args[8..12], 2, .big); // COPY is minor version 2
        try lookupPath(a, &.{case[0]});
        try a.word(@backingInt(Nfs4.Op.savefh));
        try lookupPath(a, &.{"dst"});
        try a.word(@backingInt(Nfs4.Op.copy));
        try a.word(anonymous.seqid);
        try a.fixed(&anonymous.other);
        try a.word(dst.sid.seqid);
        try a.fixed(&dst.sid.other);
        for ([_]u64{ 0, 0, 0 }) |v| try a.hyper(v);
        for ([_]u32{ 1, 1, 0 }) |v| try a.word(v);
        try std.testing.expectEqual(@backingInt(case[1]), (try c.run(server, &conn)).status);
    }

    // with no squash, barge's own ids read what any mode bit lets someone read
    server.setSquash(null);
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"private"}, .read, anonymous));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{ "closed", "inside" }, .read, anonymous));

    // a deny-read open refuses the anonymous stateid, not the bypass one
    {
        var a = try c.begin(server, 3);
        try lookupPath(a, &.{"search"});
        try a.word(@backingInt(Nfs4.Op.open));
        try a.word(0);
        try a.word(1); // OPEN4_SHARE_ACCESS_READ
        try a.word(1); // OPEN4_SHARE_DENY_READ
        try a.hyper(1);
        try a.bytes("denier");
        try a.word(0); // no create
        try a.word(0); // CLAIM_NULL
        try a.bytes("f");
        try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    }
    try std.testing.expectEqual(Nfs4.Status.share_denied, try onPath(&c, server, &conn, &.{ "search", "f" }, .read, anonymous));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{ "search", "f" }, .read, bypass));

    // and a grace period that protects reclaimed deny reservations holds the anonymous one off
    server.deny_grace = true;
    server.grace_end = server.now() + 60;
    try std.testing.expectEqual(Nfs4.Status.grace, try onPath(&c, server, &conn, &.{"shared"}, .read, anonymous));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"shared"}, .read, bypass));
    server.deny_grace = false;

    // As root, as on the NAS (elsewhere the kernel refuses these opens
    // itself): the owner reads a mode-0 file, another user in its group
    // reads one whose group may only execute, and neither lists a
    // directory the mode closes to them, as nfsd's owner override covers
    // files only.
    if ((if (@import("builtin").os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid()) != 0) return;
    try tmp.dir.setFilePermissions(io, "private", .fromMode(0o000), .{});
    try tmp.dir.setFilePermissions(io, "shared", .fromMode(0o610), .{});
    try tmp.dir.setFilePermissions(io, "closed", .fromMode(0o300), .{});
    server.setSquash(.{ .uid = st.uid, .gid = st.gid +% 4242 });
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"private"}, .read, anonymous));
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"closed"}, .readdir, anonymous));
    server.setSquash(.{ .uid = st.uid +% 4242, .gid = st.gid });
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"shared"}, .read, anonymous));
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"private"}, .read, anonymous));
}

test "WRITE and SETATTR of size with the bypass or anonymous stateid after the last CLOSE write, as the macOS client's write-back needs; grace, a deny-write open and the mode refuse them (dk 1879)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "f", "denied", "ro" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "hello" });
    try tmp.dir.setFilePermissions(io, "f", .fromMode(0o660), .{});
    try tmp.dir.setFilePermissions(io, "denied", .fromMode(0o660), .{});
    try tmp.dir.setFilePermissions(io, "ro", .fromMode(0o640), .{});
    const st = try Export.statAt(tmp.dir.handle, "f");
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    // squashed to another uid in the files' own group: the group bits decide
    server.setSquash(.{ .uid = st.uid +% 4242, .gid = st.gid });
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const anonymous: Nfs4.Server.Stateid = .{ .seqid = 0, .other = @splat(0) };
    const bypass: Nfs4.Server.Stateid = .{ .seqid = 0xffff_ffff, .other = @splat(0xff) };

    // the Mac's sequence: open, write, CLOSE, then the cached bytes go out with the bypass value
    const opened = try openAs(&c, server, &conn, "mac", "f", 3, null);
    try std.testing.expectEqual(0, opened.status);
    try std.testing.expectEqual(Nfs4.Status.ok, @as(Nfs4.Status, @fromBackingInt(try sidOp(&c, server, &conn, "f", .close, opened.sid))));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"f"}, .write, bypass));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("XYllo", try tmp.dir.readFile(io, "f", &buf));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"f"}, .write, anonymous));

    // a closed open's own stateid stays refused
    try std.testing.expectEqual(Nfs4.Status.bad_stateid, try onPath(&c, server, &conn, &.{"f"}, .write, opened.sid));

    // the mode: the squashed group may only read "ro"
    try std.testing.expectEqual(Nfs4.Status.access, try onPath(&c, server, &conn, &.{"ro"}, .write, bypass));
    // and only read its named attributes: a WRITE of one with either special value is refused too (dk 1931)
    try server.rootExport().xattrSetAs(null, try server.rootExport().child(server.rootExport().root, "ro"), "com.test", "v", .any);
    for ([_]Nfs4.Server.Stateid{ anonymous, bypass }) |special| {
        const a = try c.begin(server, 5);
        try lookupPath(a, &.{"ro"});
        try a.word(@backingInt(Nfs4.Op.openattr));
        try a.word(0);
        try a.word(@backingInt(Nfs4.Op.lookup));
        try a.bytes("com.test");
        try a.word(@backingInt(Nfs4.Op.write));
        try writeSid(a, special);
        try a.hyper(0);
        try a.word(2);
        try a.bytes("XY");
        try std.testing.expectEqual(@backingInt(Nfs4.Status.access), (try c.run(server, &conn)).status);
    }

    // another owner's deny-write open refuses both values
    {
        var a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.open));
        try a.word(0);
        try a.word(1); // OPEN4_SHARE_ACCESS_READ
        try a.word(2); // OPEN4_SHARE_DENY_WRITE
        try a.hyper(1);
        try a.bytes("denier");
        try a.word(0); // no create
        try a.word(0); // CLAIM_NULL
        try a.bytes("denied");
        try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    }
    try std.testing.expectEqual(Nfs4.Status.share_denied, try onPath(&c, server, &conn, &.{"denied"}, .write, anonymous));
    try std.testing.expectEqual(Nfs4.Status.share_denied, try onPath(&c, server, &conn, &.{"denied"}, .write, bypass));
    try std.testing.expectEqualStrings("hello", try tmp.dir.readFile(io, "denied", &buf));

    // SETATTR of size takes the same values, with the same checks
    const Size = struct {
        fn to(cc: *Comp, srv: *Nfs4.Server, cn: *Connection, name: []const u8, sid: Nfs4.Server.Stateid, size: u64) !u32 {
            var a = try cc.begin(srv, 3);
            try lookupPath(a, &.{name});
            try a.word(@backingInt(Nfs4.Op.setattr));
            try a.word(sid.seqid);
            try a.fixed(&sid.other);
            try a.word(1);
            try a.word(1 << 4); // size
            try a.word(8);
            try a.hyper(size);
            return (try cc.run(srv, cn)).status;
        }
    };
    try std.testing.expectEqual(0, try Size.to(&c, server, &conn, "f", bypass, 3));
    try std.testing.expectEqualStrings("XYl", try tmp.dir.readFile(io, "f", &buf));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.share_denied), try Size.to(&c, server, &conn, "denied", anonymous, 1));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.share_denied), try Size.to(&c, server, &conn, "denied", bypass, 1));
    try std.testing.expectEqualStrings("hello", try tmp.dir.readFile(io, "denied", &buf));

    // a grace period that protects reclaimed deny reservations holds both off; the bypass value reads past it
    server.deny_grace = true;
    server.grace_end = server.now() + 60;
    try std.testing.expectEqual(Nfs4.Status.grace, try onPath(&c, server, &conn, &.{"f"}, .write, bypass));
    try std.testing.expectEqual(Nfs4.Status.grace, try onPath(&c, server, &conn, &.{"f"}, .write, anonymous));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.grace), try Size.to(&c, server, &conn, "f", bypass, 1));
    try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, server, &conn, &.{"f"}, .read, bypass));
    server.deny_grace = false;
}

test "CLIENTS: hosts and CIDR networks are let in, the rest are not; empty lets every host in (#14)" {
    const Allow = @import("allow.zig");
    const peer = struct {
        fn of(text: []const u8) Io.net.IpAddress {
            return Io.net.IpAddress.parse(text, 2049) catch unreachable;
        }
    };
    const none: Allow = .{};
    try std.testing.expect(none.permits(peer.of("192.168.20.10")));
    try std.testing.expect(none.permits(peer.of("::1")));

    const allow = try Allow.parse("192.168.88.10,10.1.0.0/16 192.168.88.30/32");
    try std.testing.expectEqual(3, allow.len);
    for ([_][]const u8{ "192.168.88.10", "192.168.88.30", "10.1.0.1", "10.1.255.254" }) |ok| try std.testing.expect(allow.permits(peer.of(ok)));
    for ([_][]const u8{ "192.168.88.11", "192.168.20.10", "10.2.0.1", "127.0.0.1", "::ffff:192.168.88.10" }) |no| try std.testing.expect(!allow.permits(peer.of(no)));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("192.168.88.10/32,10.1.0.0/16,192.168.88.30/32", try std.fmt.bufPrint(&buf, "{f}", .{&allow}));
    try std.testing.expect((try Allow.parse("0.0.0.0/0")).permits(peer.of("8.8.8.8")));

    try std.testing.expectError(error.HostBitsSet, Allow.parse("192.168.88.5/24"));
    try std.testing.expectError(error.InvalidPrefix, Allow.parse("192.168.88.5/33"));
    try std.testing.expect(std.meta.isError(Allow.parse("192.168.88")));
    try std.testing.expect(std.meta.isError(Allow.parse("nas.example")));
    var list: [(Allow.max + 1) * 16]u8 = undefined;
    var n: usize = 0;
    for (0..Allow.max + 1) |i| n += (try std.fmt.bufPrint(list[n..], "10.0.{d}.1,", .{i})).len;
    try std.testing.expectError(error.TooManyClients, Allow.parse(list[0..n]));
}

test "a session id is the clientid and eight random bytes: one guessed from the clientid and a counter is BADSESSION (#14)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    var conn = testConn(server);
    var ids: [2][16]u8 = undefined;
    for (&ids, 0..) |*id, record| {
        const clientid: u64 = 5 + record;
        testClient(server, record, clientid, 0);
        var args: [512]u8 = undefined;
        var out: [512]u8 = undefined;
        var a: Xdr.Writer = .{ .buf = &args };
        try a.bytes("create");
        try a.word(1);
        try a.word(1);
        try a.word(@backingInt(Nfs4.Op.create_session));
        try a.hyper(clientid);
        try a.word(1); // csa_sequence
        try a.word(0); // no flags
        const attrs: Nfs4.ChannelAttrs = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 4096, .maxoperations = 16, .maxrequests = 4, .rdma_ird = null };
        try attrs.write(&a);
        try attrs.write(&a);
        try a.word(0);
        try a.word(0);
        var w: Xdr.Writer = .{ .buf = &out };
        _ = try server.compound(testCall(a.written()), &w, &conn);
        id.* = server.clients[record].?.session.?.id;
        try std.testing.expectEqual(clientid, std.mem.readInt(u64, id[0..8], .big));
        // what the second half used to be: csa_sequence, 1 for both clients
        try std.testing.expect(std.mem.readInt(u64, id[8..16], .big) != 1);
    }
    try std.testing.expect(!std.mem.eql(u8, ids[0][8..16], ids[1][8..16]));

    var out: [256]u8 = undefined;
    var guessed: [16]u8 = undefined;
    std.mem.writeInt(u64, guessed[0..8], 5, .big);
    std.mem.writeInt(u64, guessed[8..16], 1, .big);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.badsession), (try bindConnCompound(server, &conn, guessed, @backingInt(Nfs4.nfs4.ChannelDirFromClient.fore), false, &out)).status);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), (try bindConnCompound(server, &conn, ids[0], @backingInt(Nfs4.nfs4.ChannelDirFromClient.fore), false, &out)).status);
}

test "a compound fits the worker's stack: SEQUENCE, READ with the anonymous stateid, and EXCHANGE_ID over a full client table copy no table or client record onto it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "data" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 8);
    // every record taken, record 5 a courtesy client EXCHANGE_ID may take
    for (1..Nfs4.Server.max_clients) |i| testClient(server, i, i + 1, if (i == 5) 6 else 0);
    var conn = testConn(server);
    const Run = struct {
        fn go(srv: *Nfs4.Server, cn: *Connection, failed: *?anyerror) void {
            run(srv, cn) catch |err| {
                failed.* = err;
            };
        }
        fn run(srv: *Nfs4.Server, cn: *Connection) !void {
            var c: Comp = .{};
            const anonymous: Nfs4.Server.Stateid = .{ .seqid = 0, .other = @splat(0) };
            try std.testing.expectEqual(Nfs4.Status.ok, try onPath(&c, srv, cn, &.{"f"}, .read, anonymous));
            var a: Xdr.Writer = .{ .buf = &c.args };
            try a.bytes("x");
            try a.word(1);
            try a.word(1);
            try a.word(@backingInt(Nfs4.Op.exchange_id));
            try a.fixed(&@as([8]u8, @splat(1)));
            try a.bytes("new owner");
            for (0..3) |_| try a.word(0);
            var w: Xdr.Writer = .{ .buf = &c.out };
            _ = try srv.compound(testCall(a.written()), &w, cn);
            var r: Xdr.Reader = .{ .buf = w.written() };
            try std.testing.expectEqual(0, try r.word());
            try std.testing.expect(srv.findOwner("new owner").? == &srv.clients[5].?);
        }
    };
    var failed: ?anyerror = null;
    // A bus error here, not a failed expectation, is what a copy by value looks like.
    const thread = try std.Thread.spawn(.{ .stack_size = worker_stack }, Run.go, .{ server, &conn, &failed });
    thread.join();
    if (failed) |err| return err;
}

/// SEQUENCE's sr_status_flags for the test session.
pub fn sequenceFlags(server: *Nfs4.Server, conn: *Connection) !u32 {
    var c: Comp = .{};
    _ = try c.begin(server, 0);
    var w: Xdr.Writer = .{ .buf = &c.out };
    _ = try server.compound(testCall(c.a.written()), &w, conn);
    var r: Xdr.Reader = .{ .buf = w.written() };
    _ = try r.word();
    _ = try r.bytes();
    _ = try r.word();
    try std.testing.expectEqual(@backingInt(Nfs4.Op.sequence), try r.word());
    try std.testing.expectEqual(0, try r.word());
    _ = try r.fixed(16 + 4 * 4);
    return r.word();
}

test "a lost backchannel is CB_PATH_DOWN on SEQUENCE (not to apple.com), and BIND_CONN_TO_SESSION alone binds this connection" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    const sid: [16]u8 = @splat(0xcd);
    testSession(server, sid, 16);
    var conn = testConn(server);
    var out: [512]u8 = undefined;
    // a session made without CONN_BACK_CHAN never asked for one
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn));
    const session = &server.clients[0].?.session.?;
    session.csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan;
    session.back = .{ .program = 0x40000000, .seq = 9 };
    try std.testing.expectEqual(Nfs4.nfs4.seq4_status_cb_path_down, try sequenceFlags(server, &conn));
    server.clients[0].?.seq_flags = false; // macOS: SEQSTATUSERR and full recovery
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn));
    server.clients[0].?.seq_flags = true;

    // §18.34.3: only op of its compound, with or without a SEQUENCE before it
    var res = try bindConnCompound(server, &conn, sid, @backingInt(Nfs4.nfs4.ChannelDirFromClient.fore_or_both), true, &out);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.not_only_op), res.status);
    try expectOp(&res.r, .bind_conn_to_session, .not_only_op);
    var c: Comp = .{};
    var a = try c.begin(server, 1);
    try a.word(@backingInt(Nfs4.Op.bind_conn_to_session));
    try a.fixed(&sid);
    try a.word(@backingInt(Nfs4.nfs4.ChannelDirFromClient.fore_or_both));
    try a.word(0);
    const ran = try c.run(server, &conn);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.not_only_op), ran.status);
    try std.testing.expectEqual(@as(?*Connection, null), session.back.conn);
    res = try bindConnCompound(server, &conn, @splat(0xee), @backingInt(Nfs4.nfs4.ChannelDirFromClient.fore_or_both), false, &out);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.badsession), res.status);
    res = try bindConnCompound(server, &conn, sid, 5, false, &out);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.inval), res.status);

    res = try bindConnCompound(server, &conn, sid, @backingInt(Nfs4.nfs4.ChannelDirFromClient.fore_or_both), false, &out);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .bind_conn_to_session, .ok);
    try std.testing.expectEqualSlices(u8, &sid, try res.r.fixed(16));
    if (Nfs4.delegations) {
        try std.testing.expectEqual(@as(u32, @backingInt(Nfs4.nfs4.ChannelDirFromServer.both)), try res.r.word());
        try std.testing.expectEqual(@as(?*Connection, &conn), session.back.conn);
        // the slot's sequence id and the program carry over to the new connection
        try std.testing.expectEqual(9, session.back.seq);
        try std.testing.expectEqual(0x40000000, session.back.program);
    } else {
        try std.testing.expectEqual(@as(u32, @backingInt(Nfs4.nfs4.ChannelDirFromServer.fore)), try res.r.word());
        try std.testing.expectEqual(@as(?*Connection, null), session.back.conn);
    }
    try std.testing.expectEqual(0, try res.r.word());
    if (Nfs4.delegations) try std.testing.expectEqual(0, try sequenceFlags(server, &conn));
    // the connection closes: the flag comes back
    server.forget(&conn);
    try std.testing.expectEqual(@as(?*Connection, null), session.back.conn);
    try std.testing.expectEqual(Nfs4.nfs4.seq4_status_cb_path_down, try sequenceFlags(server, &conn));
}

test "a recall that lost its connection waits for the rebind with the same CB_SEQUENCE id; without a way back it is revoked" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, @splat(0xcd), 16);
    var conn = testConn(server);
    try tmp.dir.writeFile(server.io, .{ .sub_path = "f", .data = "x" });
    const session = &server.clients[0].?.session.?;
    session.csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan;
    // CB_RECALL with sequence id 5 is out on `conn`, delegation 3 of generation 11
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 5, .busy = true, .xid = 0x62000001, .pending = 3, .pending_gen = 11 };
    server.delegs[3] = .{ .fh = server.rootExport().root, .gen = 11, .clientid = 1, .file = try tmp.dir.openFile(server.io, "f", .{}), .state = .recalled, .since = server.millis() };
    server.forget(&conn);
    try std.testing.expectEqual(.breaking, server.delegs[3].?.state);
    try std.testing.expectEqual(4, session.back.seq); // callRecall adds one: 5 again
    try std.testing.expect(!session.back.busy);
    try std.testing.expectEqual(@as(?usize, null), session.back.pending);
    // CB_PATH_DOWN is out, so the recall waits for BIND_CONN_TO_SESSION
    server.sendRecalls(1);
    try std.testing.expect(server.delegs[3] != null);
    try std.testing.expectEqual(.breaking, server.delegs[3].?.state);
    // a client that cannot rebind has no way to be asked: revoked (§10.4.5) and parked
    server.clients[0].?.seq_flags = false;
    server.sendRecalls(1);
    try std.testing.expectEqual(.revoked, server.delegs[3].?.state);
    try std.testing.expectEqual(@as(?Io.File, null), server.delegs[3].?.file);
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn));
    server.freeDeleg(3);
    // a pending slot reused by another delegation is not touched
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 5, .busy = true, .xid = 0x62000001, .pending = 3, .pending_gen = 11 };
    server.delegs[3] = .{ .fh = server.rootExport().root, .gen = 12, .clientid = 1, .file = try tmp.dir.openFile(server.io, "f", .{}), .state = .recalled, .since = server.millis() };
    server.forget(&conn);
    try std.testing.expectEqual(.recalled, server.delegs[3].?.state);
    try std.testing.expectEqual(5, session.back.seq);
    server.freeDeleg(3);
}

/// The client's reply to a CB_COMPOUND whose CB_SEQUENCE got `seq_status`
/// and whose compound status is `status`.
pub fn callbackReplyRecord(buf: []u8, status: Nfs4.Status, seq_status: Nfs4.Status) ![]const u8 {
    var w: Xdr.Writer = .{ .buf = buf };
    try w.word(0x62000001); // xid
    try w.word(1); // REPLY
    try w.word(0); // MSG_ACCEPTED
    try w.word(0); // verifier AUTH_NONE
    try w.word(0);
    try w.word(0); // SUCCESS
    try w.word(@backingInt(status));
    try w.bytes("");
    try w.word(1);
    try w.word(Nfs4.cb_sequence);
    try w.word(@backingInt(seq_status));
    return w.written();
}

test "a CB_RECALL answered NFS4ERR_DELAY goes again later with the same CB_SEQUENCE id; a recognised retry keeps the slot's id" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, @splat(0xcd), 16);
    var conn = testConn(server);
    try tmp.dir.writeFile(server.io, .{ .sub_path = "f", .data = "x" });
    const session = &server.clients[0].?.session.?;
    session.csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan;
    var buf: [128]u8 = undefined;
    // CB_RECALL with sequence id 5 out: Linux mid BIND_CONN_TO_SESSION says DELAY at CB_SEQUENCE
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 5, .busy = true, .xid = 0x62000001, .pending = 2, .pending_gen = 11 };
    server.delegs[2] = .{ .fh = server.rootExport().root, .gen = 11, .clientid = 1, .file = try tmp.dir.openFile(server.io, "f", .{}), .state = .recalled, .since = server.millis() };
    server.callbackReply(&conn, try callbackReplyRecord(&buf, .delay, .delay));
    try std.testing.expectEqual(.breaking, server.delegs[2].?.state);
    try std.testing.expectEqual(4, session.back.seq);
    try std.testing.expect(!session.back.busy);
    try std.testing.expectEqual(100, session.back.backoff);
    try std.testing.expect(session.back.not_before > 0);
    // not before its time: recallsDue leaves it and says when
    try std.testing.expectEqual(session.back.not_before, server.recallsDue());
    // a second DELAY doubles the wait
    session.back.busy = true;
    session.back.seq = 5;
    session.back.pending = 2;
    server.delegs[2].?.state = .recalled;
    server.callbackReply(&conn, try callbackReplyRecord(&buf, .delay, .delay));
    try std.testing.expectEqual(200, session.back.backoff);
    // the client had it already: the slot moved, the recall is not sent again
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 5, .busy = true, .xid = 0x62000001, .pending = 2, .pending_gen = 11, .backoff = 200 };
    server.delegs[2].?.state = .recalled;
    server.callbackReply(&conn, try callbackReplyRecord(&buf, .retry_uncached_rep, .retry_uncached_rep));
    try std.testing.expectEqual(5, session.back.seq);
    try std.testing.expectEqual(.recalled, server.delegs[2].?.state);
    try std.testing.expectEqual(0, session.back.backoff);
    // CB_SEQUENCE fine, CB_RECALL DELAY: the slot moved, the recall waits
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 6, .busy = true, .xid = 0x62000001, .pending = 2, .pending_gen = 11 };
    server.callbackReply(&conn, try callbackReplyRecord(&buf, .delay, .ok));
    try std.testing.expectEqual(6, session.back.seq);
    try std.testing.expectEqual(.breaking, server.delegs[2].?.state);
    server.freeDeleg(2);
}

test "every handle open that reads or writes data asks for O_LARGEFILE, which a 32-bit kernel needs past 2 GiB (#31)" {
    if (@hasField(std.os.linux.O, "LARGEFILE")) {
        try std.testing.expect(Export.handleFlags(.read).LARGEFILE);
        try std.testing.expect(Export.handleFlags(.write).LARGEFILE);
        try std.testing.expect(!Export.handleFlags(.look).LARGEFILE);
    }
}

const ExclCreateAttrs = union(enum) { none, empty, mode: u32, time_modify };

fn openExcl(c: *Comp, srv: *Nfs4.Server, conn: *Connection, owner: []const u8, name: []const u8, access: u32, deny: u32, createmode: u32, verf: [8]u8, attrs: ExclCreateAttrs) !struct { status: u32, sid: Nfs4.Server.Stateid, attrset: [2]u32 } {
    var a = try c.begin(srv, 2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0);
    try a.word(access);
    try a.word(deny);
    try a.hyper(1);
    try a.bytes(owner);
    try a.word(1); // OPEN4_CREATE
    try a.word(createmode);
    try a.fixed(&verf);
    switch (attrs) {
        .none => {},
        .empty => try emptyAttrs(a),
        .mode => |m| {
            try a.word(2);
            try a.word(0);
            try a.word(1 << (Nfs4.nfs4.Attr.mode - 32));
            var v: [4]u8 = undefined;
            std.mem.writeInt(u32, &v, m, .big);
            try a.bytes(&v);
        },
        .time_modify => {
            try a.word(2);
            try a.word(0);
            try a.word(1 << (Nfs4.nfs4.Attr.time_modify_set - 32));
            var v: [4]u8 = undefined;
            std.mem.writeInt(u32, &v, 0, .big); // SET_TO_SERVER_TIME4
            try a.bytes(&v);
        },
    }
    try a.word(0); // CLAIM_NULL
    try a.bytes(name);
    var res = try c.run(srv, conn);
    if (res.status != 0) return .{ .status = res.status, .sid = undefined, .attrset = .{ 0, 0 } };
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .open, .ok);
    const sid = try Nfs4.Server.readStateid(&res.r);
    _ = try res.r.fixed(4 + 16);
    _ = try res.r.word();
    const words = try res.r.word();
    var set: [2]u32 = .{ 0, 0 };
    for (0..words) |i| {
        const x = try res.r.word();
        if (i < 2) set[i] = x;
    }
    return .{ .status = 0, .sid = sid, .attrset = set };
}

fn lookupFh(c: *Comp, srv: *Nfs4.Server, conn: *Connection, name: []const u8, buf: []u8) ![]const u8 {
    var a = try c.begin(srv, 3);
    try lookupPath(a, &.{name});
    try a.word(@backingInt(Nfs4.Op.getfh));
    var res = try c.run(srv, conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .lookup, .ok);
    try expectOp(&res.r, .getfh, .ok);
    const wire = try res.r.bytes();
    @memcpy(buf[0..wire.len], wire);
    return buf[0..wire.len];
}

test "EXCLUSIVE4_1 and EXCLUSIVE4 store the verifier in atime/mtime so retries across a new session or restart succeed, keeping #14's mode exemption (#19)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};

    const verf1: [8]u8 = .{ 0x89, 0xab, 0xcd, 0xef, 0xf1, 0x23, 0x45, 0x67 };
    const verf2: [8]u8 = .{ 0x09, 0xab, 0xcd, 0xee, 0xf1, 0x23, 0x45, 0x67 };
    const want_mtime: i64 = 0x09ab_cdef;
    const want_atime: i64 = 0x7123_4567;
    const excl4_mask: u32 = (@as(u32, 1) << (Nfs4.nfs4.Attr.time_access - 32)) | (@as(u32, 1) << (Nfs4.nfs4.Attr.time_modify - 32));
    const excl41_mask: u32 = excl4_mask | (@as(u32, 1) << (Nfs4.nfs4.Attr.mode - 32));

    // EXCLUSIVE4_1 creates the file with masked verifier times, mode 0444, and returns {mode, time_access, time_modify}.
    const r1 = try openExcl(&c, server, &conn, "o1", "excl1", 2, 0, 3, verf1, .{ .mode = 0o444 });
    try std.testing.expectEqual(0, r1.status);
    try std.testing.expectEqual([2]u32{ 0, excl41_mask }, r1.attrset);
    const st1 = try Export.statAt(tmp.dir.handle, "excl1");
    try std.testing.expectEqual(0o444, st1.mode);
    try std.testing.expectEqual(0, st1.size);
    try std.testing.expectEqual(want_atime, st1.atime.sec);
    try std.testing.expectEqual(0, st1.atime.nsec);
    try std.testing.expectEqual(want_mtime, st1.mtime.sec);
    try std.testing.expectEqual(0, st1.mtime.nsec);
    var fh1_buf: [128]u8 = undefined;
    const fh1 = try lookupFh(&c, server, &conn, "excl1", &fh1_buf);

    // Retry on a new session (slot cache bypassed, write access against 0444 file) -> OK, same handle.
    testSession(server, @splat(0xbc), 16);
    const r_sess = try openExcl(&c, server, &conn, "o2", "excl1", 2, 0, 3, verf1, .{ .mode = 0o444 });
    try std.testing.expectEqual(0, r_sess.status);
    try std.testing.expectEqual([2]u32{ 0, excl41_mask }, r_sess.attrset);
    var fh_retry_buf: [128]u8 = undefined;
    try std.testing.expectEqualSlices(u8, fh1, try lookupFh(&c, server, &conn, "excl1", &fh_retry_buf));

    // Retry on a restarted server against the same directory -> OK, same handle.
    server.* = .{ .boot = 8, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, @splat(0xcd), 16);
    const r_restart = try openExcl(&c, server, &conn, "o3", "excl1", 2, 0, 3, verf1, .{ .mode = 0o444 });
    try std.testing.expectEqual(0, r_restart.status);
    try std.testing.expectEqual([2]u32{ 0, excl41_mask }, r_restart.attrset);
    try std.testing.expectEqualSlices(u8, fh1, try lookupFh(&c, server, &conn, "excl1", &fh_retry_buf));

    // A different verifier gets EXIST.
    const r_diff = try openExcl(&c, server, &conn, "o4", "excl1", 2, 0, 3, verf2, .{ .mode = 0o444 });
    try std.testing.expectEqual(@backingInt(Nfs4.Status.exist), r_diff.status);

    // Non-zero size with matching verifier times gets EXIST.
    try tmp.dir.writeFile(io, .{ .sub_path = "sized", .data = "abc" });
    {
        var s = try Export.Setter.init(server.rootExport(), try server.rootExport().child(server.rootExport().root, "sized"));
        defer s.deinit();
        try s.utimes(.{ .at = .{ .sec = want_atime, .nsec = 0 } }, .{ .at = .{ .sec = want_mtime, .nsec = 0 } });
    }
    try std.testing.expectEqual(@backingInt(Nfs4.Status.exist), (try openExcl(&c, server, &conn, "o4", "sized", 2, 0, 3, verf1, .{ .mode = 0o644 })).status);

    // Symlink gets EXIST even if its target is size-0 with matching times.
    try tmp.dir.symLink(io, "excl1", "sym", .{});
    try std.testing.expectEqual(@backingInt(Nfs4.Status.exist), (try openExcl(&c, server, &conn, "o4", "sym", 2, 0, 3, verf1, .{ .mode = 0o644 })).status);

    // Once times are updated (as Linux/Mac SETATTR after create does), the old verifier gets EXIST.
    {
        var s = try Export.Setter.init(server.rootExport(), try server.rootExport().child(server.rootExport().root, "excl1"));
        defer s.deinit();
        try s.utimes(.{ .at = .{ .sec = 12345, .nsec = 0 } }, .{ .at = .{ .sec = 12345, .nsec = 0 } });
    }
    try std.testing.expectEqual(@backingInt(Nfs4.Status.exist), (try openExcl(&c, server, &conn, "o4", "excl1", 2, 0, 3, verf1, .{ .mode = 0o444 })).status);

    // EXCLUSIVE4_1 cannot set time_access_set or time_modify_set in createattrs (§18.16.4).
    try std.testing.expectEqual(@backingInt(Nfs4.Status.inval), (try openExcl(&c, server, &conn, "o5", "badtime", 2, 0, 3, verf1, .time_modify)).status);
    try std.testing.expectError(error.NoEnt, Export.statAt(tmp.dir.handle, "badtime"));

    // EXCLUSIVE4 stores verifier times without modeAttrs, returns {time_access, time_modify}, and accepts matching retries.
    const e4 = try openExcl(&c, server, &conn, "e1", "excl4", 2, 0, 2, verf1, .none);
    try std.testing.expectEqual(0, e4.status);
    try std.testing.expectEqual([2]u32{ 0, excl4_mask }, e4.attrset);
    const st4 = try Export.statAt(tmp.dir.handle, "excl4");
    try std.testing.expectEqual(want_atime, st4.atime.sec);
    try std.testing.expectEqual(0, st4.atime.nsec);
    try std.testing.expectEqual(want_mtime, st4.mtime.sec);
    try std.testing.expectEqual(0, st4.mtime.nsec);
    var fh4_buf: [128]u8 = undefined;
    const fh4 = try lookupFh(&c, server, &conn, "excl4", &fh4_buf);
    testSession(server, @splat(0xde), 16);
    const e4_retry = try openExcl(&c, server, &conn, "e2", "excl4", 2, 0, 2, verf1, .none);
    try std.testing.expectEqual(0, e4_retry.status);
    try std.testing.expectEqual([2]u32{ 0, excl4_mask }, e4_retry.attrset);
    try std.testing.expectEqualSlices(u8, fh4, try lookupFh(&c, server, &conn, "excl4", &fh_retry_buf));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.exist), (try openExcl(&c, server, &conn, "e3", "excl4", 2, 0, 2, verf2, .none)).status);
}

test "OPEN with create checks grace before creating so refused opens leave no file behind (#19)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const verf1: [8]u8 = .{ 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0 };

    // Before RECLAIM_COMPLETE: GRACE, and no file created on disk.
    server.clients[0].?.reclaimed = false;
    try std.testing.expectEqual(@backingInt(Nfs4.Status.grace), (try openExcl(&c, server, &conn, "o", "before_rc", 2, 0, 3, verf1, .{ .mode = 0o644 })).status);
    try std.testing.expectError(error.NoEnt, Export.statAt(tmp.dir.handle, "before_rc"));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.grace), (try openAs(&c, server, &conn, "o", "before_rc_u", 2, emptyAttrs)).status);
    try std.testing.expectError(error.NoEnt, Export.statAt(tmp.dir.handle, "before_rc_u"));

    // After RECLAIM_COMPLETE (outside deny_grace), create succeeds.
    server.clients[0].?.reclaimed = true;
    try std.testing.expectEqual(0, (try openExcl(&c, server, &conn, "o", "before_rc", 2, 0, 3, verf1, .{ .mode = 0o644 })).status);

    // During grace with deny_grace or deny_read: GRACE, and no file created on disk.
    server.grace_end = server.now() + 60;
    server.deny_grace = true;
    try std.testing.expectEqual(@backingInt(Nfs4.Status.grace), (try openExcl(&c, server, &conn, "o", "in_deny_grace", 2, 0, 3, verf1, .{ .mode = 0o644 })).status);
    try std.testing.expectError(error.NoEnt, Export.statAt(tmp.dir.handle, "in_deny_grace"));

    server.deny_grace = false;
    try std.testing.expectEqual(@backingInt(Nfs4.Status.grace), (try openExcl(&c, server, &conn, "o", "with_deny", 2, 1, 3, verf1, .{ .mode = 0o644 })).status);
    try std.testing.expectError(error.NoEnt, Export.statAt(tmp.dir.handle, "with_deny"));
}

test "EXCLUSIVE4_1 under all_squash creates the file and verifier times as the squashed user (#19)" {
    if (@import("builtin").os.tag != .linux) return;
    if (std.os.linux.geteuid() != 0) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    {
        var s = try Export.Setter.init(server.rootExport(), server.rootExport().root);
        defer s.deinit();
        try s.chmod(0o777);
    }
    server.setSquash(.{ .uid = 1234, .gid = 5678 });
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};

    const verf: [8]u8 = .{ 0x81, 0x00, 0x00, 0x02, 0x80, 0x00, 0x00, 0x03 };
    try std.testing.expectEqual(0, (try openExcl(&c, server, &conn, "sq", "squashed", 2, 0, 3, verf, .{ .mode = 0o444 })).status);
    const st = try Export.statAt(tmp.dir.handle, "squashed");
    try std.testing.expectEqual(1234, st.uid);
    try std.testing.expectEqual(5678, st.gid);
    try std.testing.expectEqual(0o444, st.mode);
    try std.testing.expectEqual(0x0100_0002, st.mtime.sec);
    try std.testing.expectEqual(0, st.mtime.nsec);
    try std.testing.expectEqual(0x0000_0003, st.atime.sec);
    try std.testing.expectEqual(0, st.atime.nsec);

    testSession(server, @splat(0xbc), 16);
    try std.testing.expectEqual(0, (try openExcl(&c, server, &conn, "sq2", "squashed", 2, 0, 3, verf, .{ .mode = 0o444 })).status);
}

fn fdAlive(fd: i32) bool {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        return linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) == .SUCCESS;
    }
    return std.c.fcntl(fd, std.c.F.GETFD) >= 0;
}

fn heldInodeSlot(server: *const Nfs4.Server) ?usize {
    var found: ?usize = null;
    for (server.inodes, 0..) |entry, i| {
        if (entry != null) {
            if (found != null) return null;
            found = i;
        }
    }
    return found;
}

fn closeOpen(c: *Comp, server: *Nfs4.Server, conn: *Connection, name: []const u8, sid: Nfs4.Server.Stateid) !u32 {
    var a = try c.begin(server, 3);
    try lookupPath(a, &.{name});
    try a.word(@backingInt(Nfs4.Op.close));
    try a.word(sid.seqid);
    try a.word(sid.seqid);
    try a.fixed(&sid.other);
    return (try c.run(server, conn)).status;
}

fn openAndRemove(c: *Comp, server: *Nfs4.Server, conn: *Connection) !struct { fh_buf: [Export.Fh.max_len]u8, fh_len: usize, sid: Nfs4.Server.Stateid, inode_slot: usize, fd: i32 } {
    var a = try c.begin(server, 3);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0); // seqid
    try a.word(3); // READ | WRITE
    try a.word(0); // deny none
    try a.hyper(1);
    try a.bytes("open-unlinked");
    try a.word(1); // OPEN4_CREATE
    try a.word(0); // UNCHECKED4
    try modeAttrs(a, 0o600);
    try a.word(0); // CLAIM_NULL
    try a.bytes("f");
    try a.word(@backingInt(Nfs4.Op.getfh));
    var res = try c.run(server, conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .open, .ok);
    const open_sid = try Nfs4.Server.readStateid(&res.r);
    _ = try res.r.fixed(4 + 16); // change_info
    _ = try res.r.word(); // rflags
    const attr_words = try res.r.word();
    for (0..attr_words) |_| _ = try res.r.word();
    try std.testing.expectEqual(0, try res.r.word()); // OPEN_DELEGATE_NONE
    try expectOp(&res.r, .getfh, .ok);
    const raw_fh = try res.r.bytes();
    var fh_buf: [Export.Fh.max_len]u8 = undefined;
    @memcpy(fh_buf[0..raw_fh.len], raw_fh);

    // Write through the handle
    a = try c.begin(server, 2);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes(fh_buf[0..raw_fh.len]);
    try a.word(@backingInt(Nfs4.Op.write));
    try a.word(open_sid.seqid);
    try a.fixed(&open_sid.other);
    try a.hyper(0);
    try a.word(2); // FILE_SYNC4
    try a.bytes("hello");
    res = try c.run(server, conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putfh, .ok);
    try expectOp(&res.r, .write, .ok);

    // Unlink "f" while still open
    a = try c.begin(server, 2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.remove));
    try a.bytes("f");
    res = try c.run(server, conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putrootfh, .ok);
    try expectOp(&res.r, .remove, .ok);

    const inode_slot = heldInodeSlot(server).?;
    const fd = server.inodes[inode_slot].?.fd;
    try std.testing.expect(fdAlive(fd));
    return .{ .fh_buf = fh_buf, .fh_len = raw_fh.len, .sid = open_sid, .inode_slot = inode_slot, .fd = fd };
}

test "unlinked open file holds O_PATH descriptor: PUTFH, READ, GETATTR numlinks=0 and CLOSE succeed, then PUTFH is STALE (#23)" {
    if (@import("builtin").os.tag != .linux) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0x23);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};

    const st = try openAndRemove(&c, server, &conn);
    const fh = st.fh_buf[0..st.fh_len];

    // PUTFH, READ, GETATTR (numlinks = 0), CLOSE on the unlinked held handle
    var a = try c.begin(server, 4);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes(fh);
    try a.word(@backingInt(Nfs4.Op.read));
    try a.word(st.sid.seqid);
    try a.fixed(&st.sid.other);
    try a.hyper(0);
    try a.word(16);
    try a.word(@backingInt(Nfs4.Op.getattr));
    try a.word(2);
    try a.word(0);
    try a.word(@as(u32, 1) << (Nfs4.nfs4.Attr.numlinks - 32));
    try a.word(@backingInt(Nfs4.Op.close));
    try a.word(st.sid.seqid);
    try a.word(st.sid.seqid);
    try a.fixed(&st.sid.other);
    var res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .putfh, .ok);
    try expectOp(&res.r, .read, .ok);
    try std.testing.expectEqual(1, try res.r.word()); // eof
    try std.testing.expectEqualStrings("hello", try res.r.bytes());
    try expectOp(&res.r, .getattr, .ok);
    const nwords = try res.r.word();
    for (0..nwords) |_| _ = try res.r.word();
    const vals = try res.r.bytes();
    try std.testing.expectEqual(4, vals.len);
    try std.testing.expectEqual(0, std.mem.readInt(u32, vals[0..4], .big));
    try expectOp(&res.r, .close, .ok);

    try std.testing.expect(server.inodes[st.inode_slot] == null);
    try std.testing.expect(!fdAlive(st.fd));

    // After CLOSE, PUTFH answers STALE
    a = try c.begin(server, 1);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes(fh);
    res = try c.run(server, &conn);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.stale), res.status);
}

test "unlinked open file releases descriptor and returns PUTFH STALE when expired client is released (#23)" {
    if (@import("builtin").os.tag != .linux) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const sid: [16]u8 = @splat(0x24);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};

    const st = try openAndRemove(&c, server, &conn);
    const fh = st.fh_buf[0..st.fh_len];

    // Lease runs out -> courtesy client keeps open, then a 65th EXCHANGE_ID releases it
    server.clients[0].?.renewed = server.now() - server.limits.lease - 1;
    try std.testing.expectEqual(0, server.expire());
    try std.testing.expect(server.clients[0].?.courtesy);
    try std.testing.expect(fdAlive(st.fd));

    for (1..Nfs4.Server.max_clients) |i| testClient(server, i, i + 1, 0);
    var ex: Xdr.Writer = .{ .buf = &c.args };
    try ex.bytes("x");
    try ex.word(1);
    try ex.word(1);
    try ex.word(@backingInt(Nfs4.Op.exchange_id));
    try ex.fixed(&@as([8]u8, @splat(1)));
    try ex.bytes("evictor");
    for (0..3) |_| try ex.word(0);
    var w: Xdr.Writer = .{ .buf = &c.out };
    if (try server.compound(testCall(ex.written()), &w, &conn)) |t| t.file.close(io);
    var r: Xdr.Reader = .{ .buf = w.written() };
    try std.testing.expectEqual(0, try r.word());

    try std.testing.expect(server.inodes[st.inode_slot] == null);
    try std.testing.expect(!fdAlive(st.fd));

    // Fresh session on record 0: PUTFH on the unlinked released handle answers STALE
    testSession(server, @splat(0x25), 16);
    const a = try c.begin(server, 1);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes(fh);
    const res = try c.run(server, &conn);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.stale), res.status);
}

test "two opens of one inode share one descriptor and close it at the second CLOSE (#23)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "abc" });
    const sid: [16]u8 = @splat(0x25);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, sid, 16);
    var conn = testConn(server);
    var c: Comp = .{};

    const o1 = try openAs(&c, server, &conn, "owner-1", "f", 1, null);
    try std.testing.expectEqual(0, o1.status);
    const slot = heldInodeSlot(server).?;
    const fd = server.inodes[slot].?.fd;
    try std.testing.expectEqual(1, server.inodes[slot].?.refs);
    try std.testing.expect(fdAlive(fd));

    const o2 = try openAs(&c, server, &conn, "owner-2", "f", 1, null);
    try std.testing.expectEqual(0, o2.status);
    try std.testing.expectEqual(slot, heldInodeSlot(server).?);
    try std.testing.expectEqual(fd, server.inodes[slot].?.fd);
    try std.testing.expectEqual(2, server.inodes[slot].?.refs);
    try std.testing.expect(fdAlive(fd));

    // First CLOSE drops refcount to 1 and keeps the shared descriptor alive
    try std.testing.expectEqual(0, try closeOpen(&c, server, &conn, "f", o1.sid));
    try std.testing.expectEqual(slot, heldInodeSlot(server).?);
    try std.testing.expectEqual(1, server.inodes[slot].?.refs);
    try std.testing.expect(fdAlive(fd));

    // Second CLOSE frees the inode entry and closes the descriptor
    try std.testing.expectEqual(0, try closeOpen(&c, server, &conn, "f", o2.sid));
    try std.testing.expect(server.inodes[slot] == null);
    try std.testing.expect(!fdAlive(fd));
}

test "startWriteback invokes Linux sync_file_range with SYNC_FILE_RANGE_WRITE without error (#30)" {
    const io = std.testing.io;
    const files = @import("nfs/files.zig");
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "w", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "hello world", 0);

    try files.startWriteback(file.handle, 0, 11);
    try files.startWriteback(file.handle, 0, 0);
    // Offset past 4 GiB exercises both 32-bit halves on ARM32 EABI (syscall 341).
    try files.startWriteback(file.handle, @as(u64, 1) << 32, 4096);
    if (@import("builtin").os.tag == .linux) {
        try std.testing.expectError(error.Invalid, files.startWriteback(file.handle, @as(u64, std.math.maxInt(i64)) + 1, 1));
        try std.testing.expectError(error.Invalid, files.startWriteback(file.handle, std.math.maxInt(i64), 1));
    }
}

test "UNSTABLE WRITE starts writeback without blocking on fsync and keeps COMMIT and verifier rotation intact (#30)" {
    const Hooks = struct {
        var sync_calls: usize = 0;
        var sync_err: ?Io.File.SyncError = null;
        fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
            sync_calls += 1;
            if (sync_err) |e| return e;
            return std.testing.io.vtable.fileSync(userdata, file);
        }
    };
    const Write = struct {
        fn at(c: *Comp, srv: *Nfs4.Server, conn: *Connection, name: []const u8, sid: Nfs4.Server.Stateid, offset: u64, stable: u32, data: []const u8) !struct { status: Nfs4.Status, count: u32, committed: u32, verf: [8]u8 } {
            var a = try c.begin(srv, 3);
            try lookupPath(a, &.{name});
            try a.word(@backingInt(Nfs4.Op.write));
            try a.word(sid.seqid);
            try a.fixed(&sid.other);
            try a.hyper(offset);
            try a.word(stable);
            try a.bytes(data);
            var res = try c.run(srv, conn);
            try expectOp(&res.r, .putrootfh, .ok);
            try expectOp(&res.r, .lookup, .ok);
            _ = try res.r.word();
            const status: Nfs4.Status = @fromBackingInt(try res.r.word());
            if (status != .ok) return .{ .status = status, .count = 0, .committed = 0, .verf = @splat(0) };
            const count = try res.r.word();
            const committed = try res.r.word();
            var verf: [8]u8 = undefined;
            @memcpy(&verf, try res.r.fixed(8));
            return .{ .status = status, .count = count, .committed = committed, .verf = verf };
        }
    };

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, @splat(0xab), 16);
    var vtable = io.vtable.*;
    vtable.fileSync = Hooks.sync;
    server.io.vtable = &vtable;
    Hooks.sync_calls = 0;
    Hooks.sync_err = null;
    defer {
        Hooks.sync_calls = 0;
        Hooks.sync_err = null;
    }

    var conn = testConn(server);
    var c: Comp = .{};
    const opened = try openAs(&c, server, &conn, "o", "f", 3, null);
    try std.testing.expectEqual(0, opened.status);
    Hooks.sync_calls = 0; // openAs fsyncs the client record and its directory

    // Two UNSTABLE writes at distinct offsets do not call fsync.
    const w1 = try Write.at(&c, server, &conn, "f", opened.sid, 0, 0, "hello ");
    try std.testing.expectEqual(Nfs4.Status.ok, w1.status);
    try std.testing.expectEqual(6, w1.count);
    try std.testing.expectEqual(0, w1.committed);
    const w2 = try Write.at(&c, server, &conn, "f", opened.sid, 6, 0, "world!");
    try std.testing.expectEqual(Nfs4.Status.ok, w2.status);
    try std.testing.expectEqual(6, w2.count);
    try std.testing.expectEqual(0, w2.committed);
    try std.testing.expectEqualSlices(u8, &w1.verf, &w2.verf);
    try std.testing.expectEqual(0, Hooks.sync_calls);

    // COMMIT still fsyncs and keeps the same verifier when healthy.
    const cm1 = try writeOrCommit(&c, server, &conn, "f", null, 0, "");
    try std.testing.expectEqual(Nfs4.Status.ok, cm1.status);
    try std.testing.expectEqualSlices(u8, &w1.verf, &cm1.verf);
    try std.testing.expectEqual(1, Hooks.sync_calls);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hello world!", try tmp.dir.readFile(io, "f", &buf));

    // A writeback failure surfaced at COMMIT still maps via fsStatus and rotates the verifier.
    const w3 = try Write.at(&c, server, &conn, "f", opened.sid, 0, 0, "HELLO ");
    try std.testing.expectEqual(Nfs4.Status.ok, w3.status);
    try std.testing.expectEqual(1, Hooks.sync_calls);
    Hooks.sync_err = error.InputOutput;
    try std.testing.expectEqual(Nfs4.Status.io, (try writeOrCommit(&c, server, &conn, "f", null, 0, "")).status);
    Hooks.sync_err = null;
    const cm2 = try writeOrCommit(&c, server, &conn, "f", null, 0, "");
    try std.testing.expectEqual(Nfs4.Status.ok, cm2.status);
    try std.testing.expect(!std.mem.eql(u8, &w3.verf, &cm2.verf));
    try std.testing.expectEqualSlices(u8, w3.verf[0..4], cm2.verf[0..4]);

    // A stable WRITE still fsyncs directly.
    const w4 = try Write.at(&c, server, &conn, "f", opened.sid, 6, 2, "WORLD!");
    try std.testing.expectEqual(Nfs4.Status.ok, w4.status);
    try std.testing.expectEqual(2, w4.committed);
    try std.testing.expectEqualSlices(u8, &cm2.verf, &w4.verf);
    try std.testing.expectEqual(4, Hooks.sync_calls);
    try std.testing.expectEqualStrings("HELLO WORLD!", try tmp.dir.readFile(io, "f", &buf));
}

pub fn delegStateid(srv: *const Nfs4.Server, slot: usize, gen: u32) Nfs4.Server.Stateid {
    var other: [12]u8 = undefined;
    std.mem.writeInt(u32, other[0..4], @truncate(srv.boot), .big);
    std.mem.writeInt(u32, other[4..8], @intCast(Nfs4.Server.max_opens + slot), .big);
    std.mem.writeInt(u32, other[8..12], gen, .big);
    return .{ .seqid = 1, .other = other };
}

fn beginV42(c: *Comp, srv: *Nfs4.Server, nops: u32) !*Xdr.Writer {
    c.a = .{ .buf = &c.args };
    try c.a.bytes("t");
    try c.a.word(2);
    try c.a.word(nops + 1);
    try c.a.word(@backingInt(Nfs4.Op.sequence));
    try c.a.fixed(&srv.clients[0].?.session.?.id);
    try c.a.word(nextSeq(srv));
    for ([_]u32{ 0, 0, 0 }) |v| try c.a.word(v);
    return &c.a;
}

pub fn writeSid(a: *Xdr.Writer, sid: Nfs4.Server.Stateid) !void {
    try a.word(sid.seqid);
    try a.fixed(&sid.other);
}

fn testStateidStatus(c: *Comp, srv: *Nfs4.Server, conn: *Connection, sid: Nfs4.Server.Stateid) !u32 {
    const a = try c.begin(srv, 1);
    try a.word(@backingInt(Nfs4.Op.test_stateid));
    try a.word(1);
    try writeSid(a, sid);
    var res = try c.run(srv, conn);
    try std.testing.expectEqual(0, res.status);
    try expectOp(&res.r, .test_stateid, .ok);
    try std.testing.expectEqual(1, try res.r.word());
    return try res.r.word();
}

test "revoking a non-Apple delegation closes its fd, parks .revoked, announces 0x40, and frees on FREE_STATEID or DELEGRETURN (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false) };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const fh = try server.rootExport().child(server.rootExport().root, "f");

    // Active delegation cannot be freed with FREE_STATEID -> LOCKS_HELD
    server.delegs[0] = .{
        .fh = fh,
        .gen = 11,
        .clientid = 1,
        .file = try tmp.dir.openFile(server.io, "f", .{}),
        .state = .recalled,
        .since = server.millis() - (@as(i64, server.limits.lease) * 1000 + 50),
        .why = "the kernel broke the lease",
    };
    const sid0 = delegStateid(server, 0, 11);
    {
        const a = try c.begin(server, 1);
        try a.word(@backingInt(Nfs4.Op.free_stateid));
        try writeSid(a, sid0);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.locks_held), (try c.run(server, &conn)).status);
    }

    // Sweep revokes after a lease: fd closes, slot stays .revoked, 0x40 is set
    server.sweepDelegs();
    try std.testing.expect(server.delegs[0] != null);
    try std.testing.expectEqual(.revoked, server.delegs[0].?.state);
    try std.testing.expectEqual(@as(?Io.File, null), server.delegs[0].?.file);
    try std.testing.expectEqual(Nfs4.seq4_status_recallable_state_revoked, try sequenceFlags(server, &conn) & Nfs4.seq4_status_recallable_state_revoked);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.deleg_revoked), try testStateidStatus(&c, server, &conn, sid0));

    // FREE_STATEID frees .revoked -> OK, clears 0x40, subsequent TEST_STATEID -> BAD_STATEID
    {
        const a = try c.begin(server, 1);
        try a.word(@backingInt(Nfs4.Op.free_stateid));
        try writeSid(a, sid0);
        try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    }
    try std.testing.expectEqual(@as(?Nfs4.Server.Deleg, null), server.delegs[0]);
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn) & Nfs4.seq4_status_recallable_state_revoked);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), try testStateidStatus(&c, server, &conn, sid0));

    // DELEGRETURN also frees a .revoked record -> OK, clears 0x40, BAD_STATEID afterward
    server.delegs[1] = .{ .fh = fh, .gen = 12, .clientid = 1, .state = .revoked, .revoked_at = server.millis(), .why = "the kernel broke the lease" };
    const sid1 = delegStateid(server, 1, 12);
    try std.testing.expectEqual(Nfs4.seq4_status_recallable_state_revoked, try sequenceFlags(server, &conn) & Nfs4.seq4_status_recallable_state_revoked);
    try std.testing.expectEqual(0, try sidOp(&c, server, &conn, "f", .delegreturn, sid1));
    try std.testing.expectEqual(@as(?Nfs4.Server.Deleg, null), server.delegs[1]);
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn) & Nfs4.seq4_status_recallable_state_revoked);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.bad_stateid), try testStateidStatus(&c, server, &conn, sid1));
}

test "a revoked delegation stateid answers DELEG_REVOKED on TEST_STATEID, READ, SEEK, READ_PLUS, COPY source, and OPEN claim 2 and 5 (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello world\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dst", .data = "" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};
    const dst = try openAs(&c, server, &conn, "w", "dst", 2, null);
    try std.testing.expectEqual(0, dst.status);
    const fh = try server.rootExport().child(server.rootExport().root, "f");
    server.delegs[0] = .{ .fh = fh, .gen = 11, .clientid = 1, .state = .revoked, .revoked_at = server.millis() };
    const sid = delegStateid(server, 0, 11);
    const revoked_code = @backingInt(Nfs4.Status.deleg_revoked);

    // TEST_STATEID
    try std.testing.expectEqual(revoked_code, try testStateidStatus(&c, server, &conn, sid));

    // READ
    try std.testing.expectEqual(Nfs4.Status.deleg_revoked, try onPath(&c, server, &conn, &.{"f"}, .read, sid));

    // SEEK (v4.2)
    {
        const a = try beginV42(&c, server, 3);
        try lookupPath(a, &.{"f"});
        try a.word(@backingInt(Nfs4.Op.seek));
        try writeSid(a, sid);
        try a.hyper(0);
        try a.word(0);
        try std.testing.expectEqual(revoked_code, (try c.run(server, &conn)).status);
    }

    // READ_PLUS (v4.2)
    {
        const a = try beginV42(&c, server, 3);
        try lookupPath(a, &.{"f"});
        try a.word(@backingInt(Nfs4.Op.read_plus));
        try writeSid(a, sid);
        try a.hyper(0);
        try a.word(64);
        try std.testing.expectEqual(revoked_code, (try c.run(server, &conn)).status);
    }

    // COPY source (v4.2)
    {
        const a = try beginV42(&c, server, 7);
        try lookupPath(a, &.{"f"});
        try a.word(@backingInt(Nfs4.Op.savefh));
        try lookupPath(a, &.{"dst"});
        try a.word(@backingInt(Nfs4.Op.copy));
        try writeSid(a, sid);
        try writeSid(a, dst.sid);
        try a.hyper(0);
        try a.hyper(0);
        try a.hyper(5);
        try a.word(1);
        try a.word(1);
        try a.word(0);
        try std.testing.expectEqual(revoked_code, (try c.run(server, &conn)).status);
    }

    // OPEN claim 5 (CLAIM_DELEG_CUR_FH) and claim 2 (CLAIM_DELEGATE_CUR)
    for ([_]u32{ 5, 2 }) |claim| {
        const a = try c.begin(server, if (claim == 5) 3 else 2);
        if (claim == 5) try lookupPath(a, &.{"f"}) else try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.open));
        try a.word(0); // seqid
        try a.word(1); // access read
        try a.word(0); // deny
        try a.hyper(1); // clientid
        try a.bytes("o");
        try a.word(0); // OPEN4_NOCREATE
        try a.word(claim);
        try writeSid(a, sid);
        if (claim == 2) try a.bytes("f");
        try std.testing.expectEqual(revoked_code, (try c.run(server, &conn)).status);
    }
}

test "apple.com keeps a revoked delegation past courtesy_leases with SEQUENCE flags 0 until DELEGRETURN or client release (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 16);
    server.clients[0].?.seq_flags = false;
    var conn = testConn(server);
    var c: Comp = .{};
    const opened = try openAs(&c, server, &conn, "o", "f", 1, null);
    try std.testing.expectEqual(0, opened.status);
    const fh = try server.rootExport().child(server.rootExport().root, "f");

    server.delegs[0] = .{
        .fh = fh,
        .gen = 11,
        .clientid = 1,
        .state = .revoked,
        .since = server.millis(),
        .revoked_at = server.millis() - (@as(i64, Nfs4.Server.courtesy_leases) + 2) * 3 * 1000,
        .why = "it was revoked",
    };
    const sid = delegStateid(server, 0, 11);

    // Past courtesy_leases: still parked for apple.com, SEQUENCE flags stay 0, stateid answers DELEG_REVOKED
    server.sweepDelegs();
    try std.testing.expect(server.delegs[0] != null);
    try std.testing.expectEqual(.revoked, server.delegs[0].?.state);
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.deleg_revoked), try testStateidStatus(&c, server, &conn, sid));
    try std.testing.expectEqual(Nfs4.Status.deleg_revoked, try onPath(&c, server, &conn, &.{"f"}, .read, sid));

    // Freed by DELEGRETURN
    try std.testing.expectEqual(0, try sidOp(&c, server, &conn, "f", .delegreturn, sid));
    try std.testing.expectEqual(@as(?Nfs4.Server.Deleg, null), server.delegs[0]);

    // Also freed when the client record is released
    server.delegs[0] = .{ .fh = fh, .gen = 12, .clientid = 1, .state = .revoked, .revoked_at = server.millis() };
    server.releaseClient(0, "test", 0);
    try std.testing.expectEqual(@as(?Nfs4.Server.Deleg, null), server.delegs[0]);
}

test "a parked revoked delegation does not block shareConflict or a new grant on the same file (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .delegations_enabled = true };
    testSession(server, @splat(0xab), 16);
    const fh = try server.rootExport().child(server.rootExport().root, "f");

    server.delegs[0] = .{ .fh = fh, .gen = 11, .clientid = 1, .state = .revoked, .revoked_at = server.millis() };
    try std.testing.expect(!server.shareConflict(fh, 0x1, Nfs4.Server.deny_read));

    if (Nfs4.delegations) {
        const linux = std.os.linux;
        const nfd = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(nfd));
        server.notify = @intCast(nfd);
        defer _ = linux.close(server.notify);
        var conn2 = testConn(server);
        const granted_attrs: Nfs4.ChannelAttrs = .{ .headerpadsize = 0, .maxrequestsize = 4096, .maxresponsesize = 4096, .maxresponsesize_cached = 0, .maxoperations = 16, .maxrequests = 64, .rdma_ird = null };
        server.clients[1] = .{ .verifier = @splat(2), .owner = undefined, .owner_len = 0, .clientid = 2, .create_seq = 1, .renewed = server.now(), .session = .{
            .id = @splat(0xbc),
            .clientid = 2,
            .minor = 1,
            .granted = granted_attrs,
            .csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan,
            .back_attrs = granted_attrs,
            .back = .{ .conn = &conn2, .program = 0x40000000, .seq = 0 },
        } };
        var seq2: Nfs4.Server.Sequenced = .{ .body_at = 0, .count_at = 0, .conn = &conn2, .clientid = 2, .slot = 0 };
        const granted = server.grant(fh, 0, &seq2);
        try std.testing.expect(granted != null);
        try std.testing.expect(granted.? != 0);
        try std.testing.expectEqual(.revoked, server.delegs[0].?.state);
        try std.testing.expectEqual(.held, server.delegs[granted.?].?.state);
        server.freeDeleg(granted.?);
    }
}

test "CB_RECALL rejected with BADHANDLE or BAD_STATEID frees on revocation only if the granting OPEN slot moved on (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    const session = &server.clients[0].?.session.?;
    const fh = try server.rootExport().child(server.rootExport().root, "f");
    var buf: [128]u8 = undefined;

    // Case 1: granting slot already moved on before BADHANDLE -> freed instead of parked
    session.slots[0].seq = 2;
    server.delegs[0] = .{ .fh = fh, .gen = 11, .clientid = 1, .state = .recalled, .since = server.millis(), .open_slot = 0, .open_seq = 1 };
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 5, .busy = true, .xid = 0x62000001, .pending = 0, .pending_gen = 11 };
    server.callbackReply(&conn, try callbackReplyRecord(&buf, .badhandle, .ok));
    server.delegs[0].?.since -= 4000;
    server.sweepDelegs();
    try std.testing.expectEqual(@as(?Nfs4.Server.Deleg, null), server.delegs[0]);
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn));

    // Case 2: granting slot had NOT moved on when BADHANDLE arrived -> parked even if slot moves later
    const seq_before = session.slots[0].seq;
    server.delegs[0] = .{ .fh = fh, .gen = 12, .clientid = 1, .state = .recalled, .since = server.millis(), .open_slot = 0, .open_seq = seq_before };
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 6, .busy = true, .xid = 0x62000001, .pending = 0, .pending_gen = 12 };
    server.callbackReply(&conn, try callbackReplyRecord(&buf, .badhandle, .ok));
    _ = try sequenceFlags(server, &conn); // slot moves on after the reply
    server.delegs[0].?.since -= 4000;
    server.sweepDelegs();
    try std.testing.expect(server.delegs[0] != null);
    try std.testing.expectEqual(.revoked, server.delegs[0].?.state);
    try std.testing.expectEqual(Nfs4.seq4_status_recallable_state_revoked, try sequenceFlags(server, &conn) & Nfs4.seq4_status_recallable_state_revoked);
    server.freeDeleg(0);

    // Case 3: BAD_STATEID after slot moved on -> also freed rather than parked
    const open_seq = session.slots[0].seq;
    _ = try sequenceFlags(server, &conn);
    server.delegs[0] = .{ .fh = fh, .gen = 13, .clientid = 1, .state = .recalled, .since = server.millis(), .open_slot = 0, .open_seq = open_seq };
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 7, .busy = true, .xid = 0x62000001, .pending = 0, .pending_gen = 13 };
    server.callbackReply(&conn, try callbackReplyRecord(&buf, .bad_stateid, .ok));
    server.delegs[0].?.since -= 4000;
    server.sweepDelegs();
    try std.testing.expectEqual(@as(?Nfs4.Server.Deleg, null), server.delegs[0]);
}

test "a non-Apple parked revoked delegation is dropped after courtesy_leases leases and clears 0x40 (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    const fh = try server.rootExport().child(server.rootExport().root, "f");

    server.delegs[0] = .{
        .fh = fh,
        .gen = 11,
        .clientid = 1,
        .state = .revoked,
        .revoked_at = server.millis() - (@as(i64, Nfs4.Server.courtesy_leases) * 3 - 1) * 1000,
    };
    server.sweepDelegs();
    try std.testing.expect(server.delegs[0] != null);
    try std.testing.expectEqual(Nfs4.seq4_status_recallable_state_revoked, try sequenceFlags(server, &conn) & Nfs4.seq4_status_recallable_state_revoked);

    server.delegs[0].?.revoked_at = server.millis() - (@as(i64, Nfs4.Server.courtesy_leases) * 3 + 1) * 1000;
    server.sweepDelegs();
    try std.testing.expectEqual(@as(?Nfs4.Server.Deleg, null), server.delegs[0]);
    try std.testing.expectEqual(0, try sequenceFlags(server, &conn) & Nfs4.seq4_status_recallable_state_revoked);
}

test "revoking a courtesy client's delegation preserves courtesy state and exposes 0x40 and DELEG_REVOKED (unless apple.com) (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "o", "f", 1, null)).status);
    const fh = try server.rootExport().child(server.rootExport().root, "f");

    for ([_]bool{ true, false }) |seq_flags| {
        server.clients[0].?.seq_flags = seq_flags;
        server.delegs[0] = .{ .fh = fh, .gen = if (seq_flags) 11 else 12, .clientid = 1, .state = .recalled, .since = server.millis() };
        const sid = delegStateid(server, 0, server.delegs[0].?.gen);
        server.clients[0].?.renewed = server.now() - 4;
        _ = server.expire();
        try std.testing.expect(server.clients[0].?.courtesy);

        server.delegs[0].?.since -= 4000;
        server.sweepDelegs();
        try std.testing.expectEqual(.revoked, server.delegs[0].?.state);
        try std.testing.expectEqual(@as(u32, 0), server.expire());
        try std.testing.expect(server.clients[0].?.courtesy);

        const flags = try sequenceFlags(server, &conn);
        try std.testing.expect(!server.clients[0].?.courtesy);
        try std.testing.expectEqual(if (seq_flags) Nfs4.seq4_status_recallable_state_revoked else @as(u32, 0), flags & Nfs4.seq4_status_recallable_state_revoked);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.deleg_revoked), try testStateidStatus(&c, server, &conn, sid));
        server.freeDeleg(0);
    }
}

test "a CB_RECALL is left to the connection's thread; its write failure calls loseBackchannel and leaves delegation breaking with CB_PATH_DOWN (#18)" {
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "hello" });
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), false), .limits = .{ .lease = 3 } };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    const session = &server.clients[0].?.session.?;
    session.csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan;
    session.back = .{ .conn = &conn, .program = 0x40000000, .seq = 5 };
    const fh = try server.rootExport().child(server.rootExport().root, "f");

    server.delegs[0] = .{
        .fh = fh,
        .gen = 11,
        .clientid = 1,
        .file = try tmp.dir.openFile(server.io, "f", .{}),
        .state = .breaking,
        .since = server.millis(),
    };
    server.sendRecalls(1);
    try std.testing.expect(session.back.busy and session.back.call_len != 0 and conn.calls.isSet());
    try std.testing.expectEqual(6, session.back.seq);
    server.callFailed(&conn, session.back.xid, error.WriteFailed);
    try std.testing.expectEqual(5, session.back.seq);
    try std.testing.expectEqual(@as(?*Connection, null), session.back.conn);
    try std.testing.expect(!session.back.busy);
    try std.testing.expect(server.delegs[0] != null);
    try std.testing.expectEqual(.breaking, server.delegs[0].?.state);
    try std.testing.expectEqual(Nfs4.nfs4.seq4_status_cb_path_down, try sequenceFlags(server, &conn) & Nfs4.nfs4.seq4_status_cb_path_down);

    server.delegs[0].?.since -= 4000;
    server.sweepDelegs();
    try std.testing.expectEqual(.revoked, server.delegs[0].?.state);
    try std.testing.expectEqual(Nfs4.nfs4.seq4_status_cb_path_down | Nfs4.seq4_status_recallable_state_revoked, try sequenceFlags(server, &conn));
    server.freeDeleg(0);
}

/// A server with delegations on, an inotify descriptor and a test
/// session with a back channel whose writes fail, as the dk 1879 tests
/// need. Linux builds only.
pub fn delegServer(server: *Nfs4.Server, dir: Io.Dir, conn: *Connection) !void {
    server.* = .{ .boot = 7, .io = std.testing.io, .state_dir = dir, .exports = Exports.single(try testExport(dir), true), .delegations_enabled = true };
    testSession(server, @splat(0xab), 16);
    conn.* = testConn(server);
    conn.writer.interface = .failing;
    const linux = std.os.linux;
    const nfd = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(nfd));
    server.notify = @intCast(nfd);
    const session = &server.clients[0].?.session.?;
    session.csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan;
    session.back = .{ .conn = conn, .program = 0x40000000, .seq = 0 };
}

pub fn heldDeleg(server: *const Nfs4.Server, fh: Export.Fh) ?usize {
    for (&server.delegs, 0..) |entry, i| if (entry) |d| if (d.fh.eql(&fh)) return i;
    return null;
}

test "no read delegation beside a write open: the open an OPEN upgrades, or another owner's (dk 1879)" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "plain", "up", "other" }) |name| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "hello" });
    var conn: Connection = undefined;
    try delegServer(server, tmp.dir, &conn);
    defer _ = std.os.linux.close(server.notify);
    var c: Comp = .{};

    // a read open with no writer anywhere gets one
    const plain = try openAs(&c, server, &conn, "r", "plain", 1, null);
    try std.testing.expectEqual(0, plain.status);
    try std.testing.expectEqual(1, plain.deleg); // OPEN_DELEGATE_READ

    // the Mac's case: one owner, a writer first, then a reader; the OPEN upgrades the write open
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "mac", "up", 3, null)).deleg);
    const up = try openAs(&c, server, &conn, "mac", "up", 1, null);
    try std.testing.expectEqual(0, up.status);
    try std.testing.expectEqual(0, up.deleg);

    // another owner's write open, which barge holds no descriptor for
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "w", "other", 2, null)).deleg);
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "r", "other", 1, null)).deleg);

    for (&server.delegs, 0..) |entry, i| if (entry != null) server.freeDeleg(i);
}

test "the holder's own WRITE, SETATTR and RENAME keep its delegation; a writer left open at the end, or another client's change, recalls it (dk 1879)" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    const linux = std.os.linux;
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "h", "n" }) |name| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "hello" });
    var conn: Connection = undefined;
    try delegServer(server, tmp.dir, &conn);
    defer _ = linux.close(server.notify);
    var c: Comp = .{};

    const read = try openAs(&c, server, &conn, "mac", "h", 1, null);
    try std.testing.expectEqual(1, read.deleg);
    const fh = try server.rootExport().child(server.rootExport().root, "h");
    const i = heldDeleg(server, fh).?;
    // the same owner opens it for writing: the delegation stays
    const rw = try openAs(&c, server, &conn, "mac", "h", 3, null);
    try std.testing.expectEqual(0, rw.status);

    // WRITE: without the fix the kernel breaks barge's lease and this process gets the lease signal
    var a = try c.begin(server, 3);
    try lookupPath(a, &.{"h"});
    try a.word(@backingInt(Nfs4.Op.write));
    try writeSid(a, rw.sid);
    try a.hyper(5);
    try a.word(2); // FILE_SYNC4
    try a.bytes(" world");
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    try std.testing.expectEqual(.held, server.delegs[i].?.state);
    try std.testing.expect(!server.delegs[i].?.unleased);
    try std.testing.expectEqual(@as(usize, linux.F.RDLCK), linux.fcntl(server.delegs[i].?.file.?.handle, linux.F.GETLEASE, 0));

    // SETATTR of the mode moves ctime and fires IN_ATTRIB; the event is the holder's own
    a = try c.begin(server, 3);
    try lookupPath(a, &.{"h"});
    try a.word(@backingInt(Nfs4.Op.setattr));
    try writeSid(a, rw.sid);
    try modeAttrs(a, 0o600);
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    server.fileChanged(server.delegs[i].?.watch, "had its links, mode or times changed");
    server.sweepDelegs();
    try std.testing.expectEqual(.held, server.delegs[i].?.state);

    // RENAME by the holder fires IN_MOVE_SELF
    a = try c.begin(server, 4);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.savefh));
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.rename));
    try a.bytes("h");
    try a.bytes("h2");
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    // The rename consumed its own MOVE_SELF before returning.
    try std.testing.expectEqual(.held, server.delegs[i].?.state);

    // a named attribute made and written by the holder (xattr -w on a namedattr mount) moves the file's ctime
    a = try c.begin(server, 5);
    try lookupPath(a, &.{"h2"});
    try a.word(@backingInt(Nfs4.Op.openattr));
    try a.word(1); // createdir
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0);
    try a.word(3);
    try a.word(0);
    try a.hyper(1);
    try a.bytes("mac");
    try a.word(1); // OPEN4_CREATE
    try a.word(0); // UNCHECKED4
    try emptyAttrs(a);
    try a.word(0); // CLAIM_NULL
    try a.bytes("com.example.h");
    try a.word(@backingInt(Nfs4.Op.write));
    for ([_]u32{ 1, 0, 0, 0 }) |v| try a.word(v); // the current stateid
    try a.hyper(0);
    try a.word(2);
    try a.bytes("1234");
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    server.fileChanged(server.delegs[i].?.watch, "had its links, mode or times changed");
    server.sweepDelegs();
    try std.testing.expectEqual(.held, server.delegs[i].?.state);

    // another client changes the file while the holder's change runs: DELAY, and a recall
    const mine = try server.changeBegin(fh, 1, .data);
    try std.testing.expect(server.delegs[i].?.unleased);
    try std.testing.expectError(error.WouldBlock, server.changeBegin(fh, 2, .data));
    try std.testing.expect(server.delegs[i].?.state != .held);
    server.changeEnd(mine);
    server.freeDeleg(i);

    // a writer on the NAS that still has the file open when the holder's
    // change ends; the failed CB_RECALL above took the back channel down
    server.clients[0].?.session.?.back = .{ .conn = &conn, .program = 0x40000000, .seq = 0 };
    const again = try openAs(&c, server, &conn, "mac2", "n", 1, null);
    try std.testing.expectEqual(1, again.deleg);
    const fh2 = try server.rootExport().child(server.rootExport().root, "n");
    const j = heldDeleg(server, fh2).?;
    const change = try server.changeBegin(fh2, 1, .data);
    const nas = try tmp.dir.openFile(std.testing.io, "n", .{ .mode = .write_only });
    server.changeEnd(change);
    nas.close(std.testing.io);
    try std.testing.expect(server.delegs[j].?.state != .held);
    server.freeDeleg(j);

    // a recall for someone else's change (that NAS writer) holds off new
    // delegations on the file for a while, as nfsd's block_delegations does
    server.clients[0].?.session.?.back = .{ .conn = &conn, .program = 0x40000000, .seq = 0 };
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "mac5", "n", 1, null)).deleg);
    server.recalled_files = @splat(null);

    // another client's change that began first: no grant while it runs
    const theirs = try server.changeBegin(fh2, 2, .data);
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "mac3", "n", 1, null)).deleg);
    server.changeEnd(theirs);
    try std.testing.expectEqual(1, (try openAs(&c, server, &conn, "mac4", "n", 1, null)).deleg);
    const k = heldDeleg(server, fh2).?;
    const after = try server.changeBegin(fh2, 1, .data);
    try std.testing.expect(server.delegs[k].?.unleased);
    server.changeEnd(after);
    try std.testing.expect(!server.delegs[k].?.unleased);
    // another client's change while the lease is in place (a RENAME or a
    // chmod breaks none): DELAY, and the delegation is recalled first
    try std.testing.expectError(error.WouldBlock, server.changeBegin(fh2, 2, .meta));
    try std.testing.expect(server.delegs[k].?.state != .held);
    for (server.changing) |entry| try std.testing.expect(entry == null);
    server.freeDeleg(k);
    // the holder returned it; reopening gets no new delegation, so the
    // other client's retry goes through instead of waiting on the next one
    server.clients[0].?.session.?.back = .{ .conn = &conn, .program = 0x40000000, .seq = 0 };
    try std.testing.expectEqual(0, (try openAs(&c, server, &conn, "mac6", "n", 1, null)).deleg);
    const retry = try server.changeBegin(fh2, 2, .meta);
    server.changeEnd(retry);
}

test "COMMIT syncs a regular file even one its owner may only read, and refuses a directory without opening it (dk 1931)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ro", .data = "hello" });
    try tmp.dir.setFilePermissions(io, "ro", .fromMode(0o444), .{});
    try tmp.dir.createDir(io, "d", .default_dir);
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 7, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try testExport(tmp.dir), true) };
    testSession(server, @splat(0xab), 16);
    var conn = testConn(server);
    var c: Comp = .{};
    for ([_]struct { []const u8, Nfs4.Status }{ .{ "ro", .ok }, .{ "d", .isdir } }) |case| {
        const a = try c.begin(server, 3);
        try lookupPath(a, &.{case[0]});
        try a.word(@backingInt(Nfs4.Op.commit));
        try a.hyper(0);
        try a.word(0);
        try std.testing.expectEqual(@backingInt(case[1]), (try c.run(server, &conn)).status);
    }
}

fn sizeZeroAttrs(a: *Xdr.Writer) !void {
    try a.word(1);
    try a.word(1 << 4); // bit 4: size
    try a.bytes(&@as([8]u8, @splat(0)));
}

/// Another client's (clientid 2) held read delegation on `fh`, with a
/// descriptor and lease of its own, as grant leaves one.
fn otherDeleg(server: *Nfs4.Server, fh: Export.Fh) !usize {
    const file = try server.rootExport().openFile(server.io, fh);
    try std.testing.expect(Nfs4.Server.lease(file));
    const watch = server.watchInode(file).?;
    for (&server.delegs, 0..) |*entry, i| if (entry.* == null) {
        entry.* = .{ .fh = fh, .gen = server.next_gen, .clientid = 2, .file = file, .watch = watch, .seen = Nfs4.Server.seenOf(file).? };
        server.next_gen += 1;
        return i;
    };
    return error.NoSpace;
}

/// WRITE "x" at `offset` of root's `name` with `sid`, FILE_SYNC4; the compound's status.
fn writeAt(c: *Comp, server: *Nfs4.Server, conn: *Connection, name: []const u8, sid: Nfs4.Server.Stateid, offset: u64) !u32 {
    const a = try c.begin(server, 3);
    try lookupPath(a, &.{name});
    try a.word(@backingInt(Nfs4.Op.write));
    try writeSid(a, sid);
    try a.hyper(offset);
    try a.word(2);
    try a.bytes("x");
    return (try c.run(server, conn)).status;
}

fn expectLeased(server: *const Nfs4.Server, i: usize) !void {
    const linux = std.os.linux;
    const d = server.delegs[i].?;
    try std.testing.expectEqual(.held, d.state);
    try std.testing.expect(!d.unleased);
    try std.testing.expectEqual(@as(usize, linux.F.RDLCK), linux.fcntl(d.file.?.handle, linux.F.GETLEASE, 0));
}

test "the holder's COMMIT, truncating OPEN, failed WRITE and LINK keep its delegation and lease; an event from before the grant is ignored, a chmod from outside after the holder's change is not; the holder's REMOVE of the last name recalls it (dk 1931)" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    const linux = std.os.linux;
    const io = std.testing.io;
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "x", "y" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "hello" });
    var conn: Connection = undefined;
    try delegServer(server, tmp.dir, &conn);
    defer _ = linux.close(server.notify);
    var c: Comp = .{};
    const exp = server.rootExport();

    // a chmod before the grant whose inotify event is read after it: the inode is as the grant recorded it
    try tmp.dir.setFilePermissions(io, "a", .fromMode(0o640), .{});
    try std.testing.expectEqual(1, (try openAs(&c, server, &conn, "mac", "a", 1, null)).deleg);
    const fa = try exp.child(exp.root, "a");
    const i = heldDeleg(server, fa).?;
    server.fileChanged(server.delegs[i].?.watch, "had its links, mode or times changed");
    try expectLeased(server, i);

    // COMMIT fsyncs a read-only descriptor: no change, and the lease never moves
    var a = try c.begin(server, 3);
    try lookupPath(a, &.{"a"});
    try a.word(@backingInt(Nfs4.Op.commit));
    try a.hyper(0);
    try a.word(0);
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    try expectLeased(server, i);

    // OPEN with size 0 truncates under a lifted lease and takes it back
    const rw = try openAs(&c, server, &conn, "mac", "a", 3, sizeZeroAttrs);
    try std.testing.expectEqual(0, rw.status);
    try std.testing.expectEqual(0, (try Export.statAt(tmp.dir.handle, "a")).size);
    try expectLeased(server, i);

    // a WRITE that fails once the lease is lifted (past the largest file) still takes it back
    try std.testing.expect(try writeAt(&c, server, &conn, "a", rw.sid, 1 << 62) != 0);
    try expectLeased(server, i);
    try std.testing.expectEqual(0, try writeAt(&c, server, &conn, "a", rw.sid, 0));
    try expectLeased(server, i);

    // LINK by the holder moves the link count: its event is the holder's own
    a = try c.begin(server, 5);
    try lookupPath(a, &.{"a"});
    try a.word(@backingInt(Nfs4.Op.savefh));
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.link));
    try a.bytes("a2");
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    server.fileChanged(server.delegs[i].?.watch, "had its links, mode or times changed");
    server.sweepDelegs();
    try expectLeased(server, i);
    // a change that breaks no lease (RENAME, LINK, chmod, a named attribute) keeps it in place while it runs
    const meta = try server.changeBegin(fa, 1, .meta);
    try expectLeased(server, i);
    server.changeEnd(meta);
    try expectLeased(server, i);

    // a chmod on the NAS after it moves the mode the holder's change left: not the holder's
    try tmp.dir.setFilePermissions(io, "a", .fromMode(0o600), .{});
    server.fileChanged(server.delegs[i].?.watch, "had its links, mode or times changed");
    try std.testing.expect(server.delegs[i].?.state != .held);
    server.freeDeleg(i);
    server.recalled_files = @splat(null);
    server.clients[0].?.session.?.back = .{ .conn = &conn, .program = 0x40000000, .seq = 0 };

    // REMOVE of the file's last name by the holder: recalled, so the inode is freed, but no hold-off on new grants
    try std.testing.expectEqual(1, (try openAs(&c, server, &conn, "mac", "b", 1, null)).deleg);
    const fb = try exp.child(exp.root, "b");
    const j = heldDeleg(server, fb).?;
    a = try c.begin(server, 2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.remove));
    try a.bytes("b");
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    try std.testing.expect(server.delegs[j].?.state != .held);
    try std.testing.expectEqualStrings("its holder removed the file", server.delegs[j].?.why);
    for (server.recalled_files) |entry| try std.testing.expect(entry == null);
    server.freeDeleg(j);
    server.clients[0].?.session.?.back = .{ .conn = &conn, .program = 0x40000000, .seq = 0 };

    // RENAME of another file over the holder's: its last name gone, recalled too
    try std.testing.expectEqual(1, (try openAs(&c, server, &conn, "mac", "x", 1, null)).deleg);
    const fx = try exp.child(exp.root, "x");
    const x = heldDeleg(server, fx).?;
    a = try c.begin(server, 4);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.savefh));
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.rename));
    try a.bytes("y");
    try a.bytes("x");
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    try std.testing.expect(server.delegs[x].?.state != .held);
    try std.testing.expectEqualStrings("its holder removed the file", server.delegs[x].?.why);
    server.freeDeleg(x);
    for (server.changing) |entry| try std.testing.expect(entry == null);
}

test "a second holder is recalled before the holder's WRITE, which then goes ahead with the delegation kept; the holder writes back during its own recall; a full table of changes and a directory's mode refuse before any recall (dk 1931)" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    const linux = std.os.linux;
    const io = std.testing.io;
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c", .data = "hello" });
    try tmp.dir.createDir(io, "locked", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "locked/f", .data = "hello" });
    var conn: Connection = undefined;
    try delegServer(server, tmp.dir, &conn);
    defer _ = linux.close(server.notify);
    var c: Comp = .{};
    const exp = server.rootExport();
    const delay = @backingInt(Nfs4.Status.delay);

    try std.testing.expectEqual(1, (try openAs(&c, server, &conn, "mac", "c", 1, null)).deleg);
    const rw = try openAs(&c, server, &conn, "mac", "c", 3, null);
    try std.testing.expectEqual(0, rw.status);
    const fc = try exp.child(exp.root, "c");
    const k = heldDeleg(server, fc).?;
    const o = try otherDeleg(server, fc);

    // COMMIT changes nothing: the other client's delegation stays
    var a = try c.begin(server, 3);
    try lookupPath(a, &.{"c"});
    try a.word(@backingInt(Nfs4.Op.commit));
    try a.hyper(0);
    try a.word(0);
    try std.testing.expectEqual(0, (try c.run(server, &conn)).status);
    try std.testing.expectEqual(.held, server.delegs[o].?.state);

    // the other holder is recalled first and the WRITE waits; the holder's delegation stays
    try std.testing.expectEqual(delay, try writeAt(&c, server, &conn, "c", rw.sid, 0));
    try std.testing.expect(server.delegs[o].?.state != .held);
    try expectLeased(server, k);
    // it returns its delegation; the retry writes and the holder keeps its own
    server.freeDeleg(o);
    try std.testing.expectEqual(0, try writeAt(&c, server, &conn, "c", rw.sid, 0));
    try expectLeased(server, k);

    // a recall of the holder's own delegation: its cached writes still go ahead, the lease let go
    try std.testing.expectError(error.WouldBlock, server.changeBegin(fc, 2, .meta));
    try std.testing.expect(server.delegs[k].?.state != .held);
    try std.testing.expectEqual(0, try writeAt(&c, server, &conn, "c", rw.sid, 1));
    try std.testing.expect(server.delegs[k].?.unleased);
    try std.testing.expectEqual(@as(usize, linux.F.UNLCK), linux.fcntl(server.delegs[k].?.file.?.handle, linux.F.GETLEASE, 0));
    try std.testing.expectEqual(0, try writeAt(&c, server, &conn, "c", rw.sid, 2));
    server.freeDeleg(k);
    server.recalled_files = @splat(null);
    server.clients[0].?.session.?.back = .{ .conn = &conn, .program = 0x40000000, .seq = 0 };

    // every entry of the changes table taken: DELAY
    const ff = try exp.child(try exp.child(exp.root, "locked"), "f");
    server.changing = @splat(.{ .fh = ff, .clientid = 9, .n = 1 });
    try std.testing.expectEqual(delay, try writeAt(&c, server, &conn, "c", rw.sid, 0));
    server.changing = @splat(null);

    // another client's REMOVE in a directory whose mode refuses it: ACCESS, and nothing recalled
    const st = try Export.statAt(tmp.dir.handle, "locked");
    try tmp.dir.setFilePermissions(io, "locked", .fromMode(0o750), .{});
    try tmp.dir.setFilePermissions(io, "locked/f", .fromMode(0o640), .{});
    const p = try otherDeleg(server, ff);
    server.setSquash(.{ .uid = st.uid +% 4242, .gid = st.gid });
    a = try c.begin(server, 3);
    try lookupPath(a, &.{"locked"});
    try a.word(@backingInt(Nfs4.Op.remove));
    try a.bytes("f");
    try std.testing.expectEqual(@backingInt(Nfs4.Status.access), (try c.run(server, &conn)).status);
    try std.testing.expectEqual(.held, server.delegs[p].?.state);
    // a REMOVE with the delegated file itself as the directory: NOTDIR, and nothing recalled
    a = try c.begin(server, 4);
    try lookupPath(a, &.{ "locked", "f" });
    try a.word(@backingInt(Nfs4.Op.remove));
    try a.bytes("x");
    try std.testing.expectEqual(@backingInt(Nfs4.Status.notdir), (try c.run(server, &conn)).status);
    try std.testing.expectEqual(.held, server.delegs[p].?.state);
    server.freeDeleg(p);
    for (server.changing) |entry| try std.testing.expect(entry == null);
}

fn ip4Addr(a: u8, b: u8, c: u8, d: u8) Io.net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ a, b, c, d }, .port = 2049 } };
}

fn connFrom(server: *Nfs4.Server, peer: Io.net.IpAddress) Connection {
    var conn = testConn(server);
    conn.peer = peer;
    return conn;
}

fn lookupWire(c: *Comp, srv: *Nfs4.Server, conn: *Connection, path: []const []const u8, out: []u8) !struct { status: u32, fh: []const u8 } {
    const a = try c.begin(srv, @intCast(path.len + 2));
    try lookupPath(a, path);
    try a.word(@backingInt(Nfs4.Op.getfh));
    var res = try c.run(srv, conn);
    if (res.status != 0) return .{ .status = res.status, .fh = "" };
    try expectOp(&res.r, .putrootfh, .ok);
    for (path) |_| try expectOp(&res.r, .lookup, .ok);
    try expectOp(&res.r, .getfh, .ok);
    const wire = try res.r.bytes();
    @memcpy(out[0..wire.len], wire);
    return .{ .status = 0, .fh = out[0..wire.len] };
}

fn openAtFh(c: *Comp, srv: *Nfs4.Server, conn: *Connection, dir_fh: []const u8, owner: []const u8, name: []const u8, access: u32, create_mode: ?u32, buf: []u8) !struct { status: u32, sid: Nfs4.Server.Stateid, fh: []const u8 } {
    const nops: u32 = if (create_mode != null) 3 else 3;
    const a = try c.begin(srv, nops);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes(dir_fh);
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0);
    try a.word(access);
    try a.word(0);
    try a.hyper(1);
    try a.bytes(owner);
    if (create_mode) |mode| {
        try a.word(1); // OPEN4_CREATE
        try a.word(0); // UNCHECKED4
        try modeAttrs(a, mode);
    } else {
        try a.word(0); // OPEN4_NOCREATE
    }
    try a.word(0); // CLAIM_NULL
    try a.bytes(name);
    try a.word(@backingInt(Nfs4.Op.getfh));
    var res = try c.run(srv, conn);
    if (res.status != 0) return .{ .status = res.status, .sid = .{ .seqid = 0, .other = @splat(0) }, .fh = "" };
    try expectOp(&res.r, .putfh, .ok);
    try expectOp(&res.r, .open, .ok);
    const sid = try Nfs4.Server.readStateid(&res.r);
    _ = try res.r.fixed(8); // cinfo: atomic(1)+before(2)? no: atomic(4)+before(8)+after(8) = 20 bytes
    _ = try res.r.fixed(12);
    _ = try res.r.word(); // rflags
    const nw = try res.r.word();
    for (0..nw) |_| _ = try res.r.word();
    const dtype = try res.r.word();
    try std.testing.expectEqual(@as(u32, 0), dtype);
    try expectOp(&res.r, .getfh, .ok);
    const wire = try res.r.bytes();
    @memcpy(buf[0..wire.len], wire);
    return .{ .status = 0, .sid = sid, .fh = buf[0..wire.len] };
}

test "exports parser handles rules, specificity, continuations, quotes, duplicate paths, and errors (#27)" {
    const content =
        \\# Comment line
        \\
        \\/mnt/pub 192.168.88.10(rw,all_squash,anonuid=501,anongid=1000) \
        \\    192.168.88.0/24(ro,no_all_squash,sync,no_subtree_check) *(ro,all_squash)
        \\"/mnt/with spaces" 10.0.0.5(rw,all_squash,anonuid=1001,anongid=1002)
        \\/mnt/pub 172.16.0.0/16(rw,no_root_squash)
        \\
    ;
    const spec = try Exports.parseText(content);
    try std.testing.expectEqual(@as(u8, 2), spec.count);
    try std.testing.expectEqualStrings("/mnt/pub", spec.pathOf(0));
    try std.testing.expectEqualStrings("/mnt/with spaces", spec.pathOf(1));

    const pub_rules = spec.rulesOf(0);
    try std.testing.expectEqual(@as(usize, 4), pub_rules.len);

    // Specificity ordering: /32 > /24 > /16 > *
    var entry: Exports.Entry = .{ .exp = undefined, .rule_start = 0, .rule_len = 4 };
    const r_host = entry.ruleFor(&spec.rules, ip4Addr(192, 168, 88, 10)).?;
    try std.testing.expect(r_host.writable);
    try std.testing.expectEqual(@as(?Export.Ids, .{ .uid = 501, .gid = 1000 }), r_host.squash);

    const r_net = entry.ruleFor(&spec.rules, ip4Addr(192, 168, 88, 99)).?;
    try std.testing.expect(!r_net.writable);
    try std.testing.expectEqual(@as(?Export.Ids, null), r_net.squash);

    const r_dup = entry.ruleFor(&spec.rules, ip4Addr(172, 16, 5, 6)).?;
    try std.testing.expect(r_dup.writable);
    try std.testing.expectEqual(@as(?Export.Ids, null), r_dup.squash);

    const r_wild = entry.ruleFor(&spec.rules, ip4Addr(8, 8, 8, 8)).?;
    try std.testing.expect(!r_wild.writable);
    try std.testing.expectEqual(@as(?Export.Ids, Exports.default_anon), r_wild.squash);

    // Bare host without options defaults to ro; unclosed paren errors
    const bare_spec = try Exports.parseText("/mnt/pub 10.0.0.1\n");
    try std.testing.expect(!bare_spec.rules[0].writable);
    try std.testing.expectEqual(@as(?Export.Ids, null), bare_spec.rules[0].squash);

    // Error cases: empty, unclosed paren, unknown option, bad CIDR
    try std.testing.expectError(error.NoExports, Exports.parseText("# only comments\n\n"));
    try std.testing.expectError(error.BadRule, Exports.parseText("/mnt/pub 10.0.0.1(rw\n"));
    try std.testing.expectError(error.UnknownOption, Exports.parseText("/mnt/pub *(bogus_opt)\n"));
    try std.testing.expectError(error.BadHost, Exports.parseText("/mnt/pub 10.0.0.0/99(ro)\n"));
    try std.testing.expectError(error.UnterminatedQuote, Exports.parseText("\"/mnt/pub *(ro)\n"));
}

test "pseudo-root READDIR, GETATTR, ACCESS, LOOKUP, LOOKUPP, SECINFO, nested exports, and read-only enforcement (#27)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "ro_share", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ro_share/hello", .data = "world" });
    try tmp.dir.createDir(io, "rw_share", .default_dir);
    try tmp.dir.createDir(io, "Media", .default_dir);
    try tmp.dir.createDir(io, "Media/icloud", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "Media/m.txt", .data = "media" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Media/icloud/ic.txt", .data = "icloud" });
    try tmp.dir.createDir(io, "deep", .default_dir);
    try tmp.dir.createDir(io, "deep/secret", .default_dir);

    var base_buf: [1024]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    var cfg_buf: [2048]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf,
        \\"{s}/ro_share" *(ro,all_squash,anonuid=1000,anongid=1000)
        \\"{s}/rw_share" 10.0.0.10(rw,all_squash,anonuid=501,anongid=20) 10.0.0.0/24(ro)
        \\"{s}/Media" *(rw,no_all_squash)
        \\"{s}/Media/icloud" 10.0.0.10(rw,all_squash,anonuid=502,anongid=20)
        \\"{s}/deep/secret" 10.0.0.10(rw)
        \\
    , .{ base, base, base, base, base });

    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{
        .boot = 7,
        .io = io,
        .state_dir = tmp.dir,
        .exports = try Exports.fromText(io, cfg, base, @splat(0x33), &.{}),
    };
    defer server.exports.deinit(io);
    testSession(server, @splat(0xab), 16);

    // TCP allowlist union: 10.0.0.10 and any wildcard host match (wildcard * covers all)
    try std.testing.expect(server.exports.permitsTcp(ip4Addr(10, 0, 0, 10)));
    try std.testing.expect(server.exports.permitsTcp(ip4Addr(192, 168, 1, 5)));

    var conn10 = connFrom(server, ip4Addr(10, 0, 0, 10));
    var conn50 = connFrom(server, ip4Addr(10, 0, 0, 50));
    var c: Comp = .{};

    // PUTROOTFH + GETATTR + ACCESS on pseudo-root /
    {
        const a = try c.begin(server, 3);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.getattr));
        var bm: AttrMod.Bitmap = .{};
        bm.set(AttrMod.A.type);
        bm.set(AttrMod.A.fsid);
        bm.set(AttrMod.A.fileid);
        bm.set(AttrMod.A.lease_time);
        try bm.write(a);
        try a.word(@backingInt(Nfs4.Op.access));
        try a.word(AttrMod.access_all);
        var res = try c.run(server, &conn10);
        try std.testing.expectEqual(@as(u32, 0), res.status);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .getattr, .ok);
        const got_bm = try AttrMod.readBitmap(&res.r);
        try std.testing.expect(got_bm.has(AttrMod.A.type));
        try std.testing.expect(got_bm.has(AttrMod.A.fsid));
        var val_r: Xdr.Reader = .{ .buf = try res.r.bytes() };
        try std.testing.expectEqual(@backingInt(Nfs4.nfs4.Ftype.dir), try val_r.word()); // type
        try std.testing.expectEqual(@as(u64, 0x6261_7267), try val_r.hyper()); // fsid.major
        try std.testing.expectEqual(@as(u64, 0), try val_r.hyper()); // fsid.minor = 0 for pseudo-fs
        try std.testing.expectEqual(server.limits.lease, try val_r.word()); // lease_time
        try std.testing.expectEqual(Exports.pseudoFileId(0), try val_r.hyper()); // fileid
        try expectOp(&res.r, .access, .ok);
        _ = try res.r.word(); // supported
        const granted = try res.r.word();
        try std.testing.expectEqual(AttrMod.access_read | AttrMod.access_lookup, granted);
    }

    // READDIR / from 10.0.0.10 sees ro_share, rw_share, Media, deep
    // READDIR / from 10.0.0.50 omits `deep` because its only leaf (`deep/secret`) denies 10.0.0.50
    for ([_]struct { conn: *Connection, want: []const []const u8, forbid: ?[]const u8 }{
        .{ .conn = &conn10, .want = &.{ "ro_share", "rw_share", "Media", "deep" }, .forbid = null },
        .{ .conn = &conn50, .want = &.{ "ro_share", "rw_share", "Media" }, .forbid = "deep" },
    }) |tc| {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.readdir));
        try a.hyper(0); // cookie
        try a.fixed(&@as([8]u8, @splat(0)));
        try a.word(4096);
        try a.word(8192);
        var bm: AttrMod.Bitmap = .{};
        bm.set(AttrMod.A.type);
        bm.set(AttrMod.A.fsid);
        bm.set(AttrMod.A.fileid);
        bm.set(AttrMod.A.mounted_on_fileid);
        try bm.write(a);
        var res = try c.run(server, tc.conn);
        try std.testing.expectEqual(@as(u32, 0), res.status);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .readdir, .ok);
        _ = try res.r.fixed(8);
        var seen: [8][32]u8 = undefined;
        var seen_lens: [8]usize = undefined;
        var n_seen: usize = 0;
        while ((try res.r.word()) != 0) {
            const cookie = try res.r.hyper();
            try std.testing.expect(cookie >= 3);
            const name = try res.r.bytes();
            if (tc.forbid) |bad| try std.testing.expect(!std.mem.eql(u8, name, bad));
            @memcpy(seen[n_seen][0..name.len], name);
            seen_lens[n_seen] = name.len;
            n_seen += 1;
            _ = try AttrMod.readBitmap(&res.r);
            var vr: Xdr.Reader = .{ .buf = try res.r.bytes() };
            try std.testing.expectEqual(@backingInt(Nfs4.nfs4.Ftype.dir), try vr.word());
            try std.testing.expectEqual(@as(u64, 0x6261_7267), try vr.hyper());
            const fsid_minor = try vr.hyper();
            const fileid = try vr.hyper();
            const mounted = try vr.hyper();
            if (std.mem.eql(u8, name, "deep")) {
                try std.testing.expectEqual(@as(u64, 0), fsid_minor);
                try std.testing.expectEqual(fileid, mounted);
            } else {
                try std.testing.expect(fsid_minor > 0);
                try std.testing.expect(fileid != mounted);
            }
        }
        try std.testing.expectEqual(@as(u32, 1), try res.r.word()); // eof = true
        try std.testing.expectEqual(tc.want.len, n_seen);
        for (tc.want) |wname| {
            var found = false;
            for (0..n_seen) |idx| {
                if (std.mem.eql(u8, seen[idx][0..seen_lens[idx]], wname)) found = true;
            }
            try std.testing.expect(found);
        }
    }

    // LOOKUP intermediate pseudo-dir denied for 10.0.0.50 -> NFS4ERR_ACCESS
    {
        const a = try c.begin(server, 2);
        try lookupPath(a, &.{"deep"});
        const res = try c.run(server, &conn50);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.access), res.status);
    }

    // LOOKUP / -> deep -> secret -> LOOKUPP -> deep -> LOOKUPP -> / -> LOOKUPP -> NOENT
    {
        var root_fh: [Export.Fh.max_len]u8 = undefined;
        var cur_fh: [Export.Fh.max_len]u8 = undefined;
        const rroot = try lookupWire(&c, server, &conn10, &.{}, &root_fh);
        const a = try c.begin(server, 6);
        try lookupPath(a, &.{ "deep", "secret" });
        try a.word(@backingInt(Nfs4.Op.lookupp));
        try a.word(@backingInt(Nfs4.Op.lookupp));
        try a.word(@backingInt(Nfs4.Op.getfh));
        var res = try c.run(server, &conn10);
        try std.testing.expectEqual(@as(u32, 0), res.status);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .lookupp, .ok);
        try expectOp(&res.r, .lookupp, .ok);
        try expectOp(&res.r, .getfh, .ok);
        const w2 = try res.r.bytes();
        @memcpy(cur_fh[0..w2.len], w2);
        try std.testing.expectEqualSlices(u8, rroot.fh, cur_fh[0..w2.len]);

        // LOOKUPP at pseudo-root -> NOENT
        const b = try c.begin(server, 2);
        try b.word(@backingInt(Nfs4.Op.putrootfh));
        try b.word(@backingInt(Nfs4.Op.lookupp));
        try std.testing.expectEqual(@backingInt(Nfs4.Status.noent), (try c.run(server, &conn10)).status);
    }

    // Nested export Media -> icloud crossing: distinct fsid/export index, LOOKUPP returns to Media
    {
        var media_buf: [Export.Fh.max_len]u8 = undefined;
        var icloud_buf: [Export.Fh.max_len]u8 = undefined;
        const m = try lookupWire(&c, server, &conn10, &.{"Media"}, &media_buf);
        const ic = try lookupWire(&c, server, &conn10, &.{ "Media", "icloud" }, &icloud_buf);
        try std.testing.expect(m.fh[1] != ic.fh[1]);

        const a = try c.begin(server, 4);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(ic.fh);
        try a.word(@backingInt(Nfs4.Op.lookupp));
        try a.word(@backingInt(Nfs4.Op.getfh));
        try a.word(@backingInt(Nfs4.Op.lookupp));
        var res = try c.run(server, &conn10);
        try std.testing.expectEqual(@as(u32, 0), res.status);
        try expectOp(&res.r, .putfh, .ok);
        try expectOp(&res.r, .lookupp, .ok);
        try expectOp(&res.r, .getfh, .ok);
        try std.testing.expectEqualSlices(u8, m.fh, try res.r.bytes());
        try expectOp(&res.r, .lookupp, .ok);
    }

    // SECINFO_NO_NAME and SECINFO on pseudo-root
    {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.secinfo_no_name));
        try a.word(0);
        var res = try c.run(server, &conn10);
        try std.testing.expectEqual(@as(u32, 0), res.status);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .secinfo_no_name, .ok);
        try std.testing.expectEqual(@as(u32, 1), try res.r.word());
        try std.testing.expectEqual(@backingInt(Rpc.AuthFlavor.sys), try res.r.word());

        const b = try c.begin(server, 2);
        try b.word(@backingInt(Nfs4.Op.putrootfh));
        try b.word(@backingInt(Nfs4.Op.secinfo));
        try b.bytes("ro_share");
        try std.testing.expectEqual(@as(u32, 0), (try c.run(server, &conn10)).status);

        const d = try c.begin(server, 2);
        try d.word(@backingInt(Nfs4.Op.putrootfh));
        try d.word(@backingInt(Nfs4.Op.secinfo));
        try d.bytes("deep");
        try std.testing.expectEqual(@backingInt(Nfs4.Status.access), (try c.run(server, &conn50)).status);
    }

    // Mutations on pseudo-root -> ROFS
    {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.create));
        try a.word(@backingInt(Nfs4.nfs4.Ftype.dir));
        try a.bytes("nope");
        try emptyAttrs(a);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.rofs), (try c.run(server, &conn10)).status);

        const b = try c.begin(server, 2);
        try b.word(@backingInt(Nfs4.Op.putrootfh));
        try b.word(@backingInt(Nfs4.Op.remove));
        try b.bytes("ro_share");
        try std.testing.expectEqual(@backingInt(Nfs4.Status.rofs), (try c.run(server, &conn10)).status);
    }
}

test "per-share rw/ro, hosts access checks, and tampered/gone export index -> STALE (#27)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "ro", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ro/f", .data = "readonly" });
    try tmp.dir.createDir(io, "flex", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "flex/f", .data = "hello" });
    // Let non-root squash UIDs (501) create inside `flex` when tests run as root on Linux.
    if (@import("builtin").os.tag == .linux) {
        try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.fchmodat(tmp.dir.handle, "flex", 0o777)));
    }

    var base_buf: [1024]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    var cfg_buf: [1024]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf,
        \\"{s}/ro" *(ro,all_squash)
        \\"{s}/flex" 10.0.0.10(rw,all_squash,anonuid=501,anongid=20) 10.0.0.0/24(ro)
        \\
    , .{ base, base });

    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{
        .boot = 7,
        .io = io,
        .state_dir = tmp.dir,
        .exports = try Exports.fromText(io, cfg, base, @splat(0x77), &.{}),
    };
    defer server.exports.deinit(io);
    testSession(server, @splat(0xab), 16);

    var conn10 = connFrom(server, ip4Addr(10, 0, 0, 10));
    var conn50 = connFrom(server, ip4Addr(10, 0, 0, 50));
    var conn99 = connFrom(server, ip4Addr(192, 168, 9, 9));
    var c: Comp = .{};

    var ro_fh_buf: [Export.Fh.max_len]u8 = undefined;
    var flex_fh_buf: [Export.Fh.max_len]u8 = undefined;
    const ro_res = try lookupWire(&c, server, &conn10, &.{"ro"}, &ro_fh_buf);
    const flex_res = try lookupWire(&c, server, &conn10, &.{"flex"}, &flex_fh_buf);

    // ro export rejects CREATE from 10.0.0.10 -> ROFS
    {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(ro_res.fh);
        try a.word(@backingInt(Nfs4.Op.create));
        try a.word(@backingInt(Nfs4.nfs4.Ftype.dir));
        try a.bytes("d");
        try emptyAttrs(a);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.rofs), (try c.run(server, &conn10)).status);
    }

    // flex allows 10.0.0.10 (/32 rw) to CREATE, while 10.0.0.50 (/24 ro) gets ROFS
    {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(flex_res.fh);
        try a.word(@backingInt(Nfs4.Op.create));
        try a.word(@backingInt(Nfs4.nfs4.Ftype.dir));
        try a.bytes("created_by_10");
        try emptyAttrs(a);
        try std.testing.expectEqual(@as(u32, 0), (try c.run(server, &conn10)).status);

        const b = try c.begin(server, 2);
        try b.word(@backingInt(Nfs4.Op.putfh));
        try b.bytes(flex_res.fh);
        try b.word(@backingInt(Nfs4.Op.create));
        try b.word(@backingInt(Nfs4.nfs4.Ftype.dir));
        try b.bytes("blocked_for_50");
        try emptyAttrs(b);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.rofs), (try c.run(server, &conn50)).status);
    }

    // Denied client (192.168.9.9) gets ACCESS on both LOOKUP and PUTFH of `flex`
    {
        var dummy: [Export.Fh.max_len]u8 = undefined;
        try std.testing.expectEqual(@backingInt(Nfs4.Status.access), (try lookupWire(&c, server, &conn99, &.{"flex"}, &dummy)).status);

        const a = try c.begin(server, 1);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(flex_res.fh);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.access), (try c.run(server, &conn99)).status);
    }

    // Tampered export byte -> SipHash verification fails -> NFS4ERR_STALE
    {
        var tampered: [Export.Fh.max_len]u8 = undefined;
        @memcpy(tampered[0..flex_res.fh.len], flex_res.fh);
        tampered[1] ^= 0x01;
        const a = try c.begin(server, 1);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(tampered[0..flex_res.fh.len]);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.stale), (try c.run(server, &conn10)).status);
    }

    // Validly signed handle for an export index that is no longer in the config -> NFS4ERR_STALE
    {
        var gone_exp = server.exports.entries[1].exp;
        gone_exp.index = 9;
        const gone_fh = gone_exp.sign(gone_exp.root.buf[0], gone_exp.root.buf[2 .. gone_exp.root.len - Export.Fh.tag_len]);
        const a = try c.begin(server, 1);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(gone_fh.wire());
        try std.testing.expectEqual(@backingInt(Nfs4.Status.stale), (try c.run(server, &conn10)).status);
    }
}

test "per-share squash UID/GID on ACCESS and file creation (#27)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "s1", .default_dir);
    try tmp.dir.createDir(io, "s2", .default_dir);
    try tmp.dir.createDir(io, "barge.clients", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "s1/own", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "s2/own", .data = "b" });
    // World mode 0o600 owned by current uid/gid vs non-matching anonuid:
    const st1_base = try Export.statAt(tmp.dir.handle, "s1/own");

    var base_buf: [1024]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    // Give s1 the file owner's uid as anonuid, and s2 a different anonuid (st1_base.uid + 100)
    const uid_match = st1_base.uid;
    const gid_match = st1_base.gid;
    const uid_other = st1_base.uid +% 100;
    const gid_other = st1_base.gid +% 100;
    var cfg_buf: [1024]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf,
        \\"{s}/s1" *(rw,all_squash,anonuid={d},anongid={d})
        \\"{s}/s2" *(rw,all_squash,anonuid={d},anongid={d})
        \\
    , .{ base, uid_match, gid_match, base, uid_other, gid_other });

    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{
        .boot = 7,
        .io = io,
        .state_dir = tmp.dir,
        .exports = try Exports.fromText(io, cfg, base, @splat(0x44), &.{}),
    };
    defer server.exports.deinit(io);
    testSession(server, @splat(0xab), 16);
    var conn = connFrom(server, ip4Addr(10, 0, 0, 1));
    var c: Comp = .{};

    // Set both files to 0o600: s1 grants READ/MODIFY to its matched squashed uid; s2 grants none to its mismatched squashed uid
    {
        const s1_dir = try tmp.dir.openDir(io, "s1", .{});
        defer s1_dir.close(io);
        var f1 = try s1_dir.openFile(io, "own", .{});
        defer f1.close(io);
        try f1.setPermissions(io, .fromMode(0o600));
        const s2_dir = try tmp.dir.openDir(io, "s2", .{});
        defer s2_dir.close(io);
        var f2 = try s2_dir.openFile(io, "own", .{});
        defer f2.close(io);
        try f2.setPermissions(io, .fromMode(0o600));
    }

    for ([_]struct { dir: []const u8, expect_granted: u32 }{
        .{ .dir = "s1", .expect_granted = AttrMod.access_read | AttrMod.access_modify | AttrMod.access_extend | AttrMod.access_delete },
        .{ .dir = "s2", .expect_granted = 0 },
    }) |tc| {
        const a = try c.begin(server, 4);
        try lookupPath(a, &.{ tc.dir, "own" });
        try a.word(@backingInt(Nfs4.Op.access));
        try a.word(AttrMod.access_all);
        var res = try c.run(server, &conn);
        try std.testing.expectEqual(@as(u32, 0), res.status);
        try expectOp(&res.r, .putrootfh, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .lookup, .ok);
        try expectOp(&res.r, .access, .ok);
        _ = try res.r.word();
        try std.testing.expectEqual(tc.expect_granted, try res.r.word());
    }

    // On Linux as root, OPEN(create) in two differently-squashed shares writes with distinct uid:gid,
    // and a 0o640 file owned by 1002:1000 is readable through 1002:1000 and refused through 501:2000.
    if (@import("builtin").os.tag == .linux and std.os.linux.geteuid() == 0) {
        const L = std.os.linux;
        try std.testing.expectEqual(L.E.SUCCESS, L.errno(L.fchmodat(tmp.dir.handle, "s1", 0o777)));
        try std.testing.expectEqual(L.E.SUCCESS, L.errno(L.fchmodat(tmp.dir.handle, "s2", 0o777)));
        var d1_buf: [Export.Fh.max_len]u8 = undefined;
        var d2_buf: [Export.Fh.max_len]u8 = undefined;
        var f1_buf: [Export.Fh.max_len]u8 = undefined;
        var f2_buf: [Export.Fh.max_len]u8 = undefined;
        const d1 = try lookupWire(&c, server, &conn, &.{"s1"}, &d1_buf);
        const d2 = try lookupWire(&c, server, &conn, &.{"s2"}, &d2_buf);
        try std.testing.expectEqual(@as(u32, 0), (try openAtFh(&c, server, &conn, d1.fh, "o1", "new1", 2, 0o644, &f1_buf)).status);
        try std.testing.expectEqual(@as(u32, 0), (try openAtFh(&c, server, &conn, d2.fh, "o2", "new2", 2, 0o644, &f2_buf)).status);
        const n1 = try Export.statAt(tmp.dir.handle, "s1/new1");
        const n2 = try Export.statAt(tmp.dir.handle, "s2/new2");
        try std.testing.expectEqual(uid_match, n1.uid);
        try std.testing.expectEqual(gid_match, n1.gid);
        try std.testing.expectEqual(uid_other, n2.uid);
        try std.testing.expectEqual(gid_other, n2.gid);

        try tmp.dir.createDir(io, "exp_b", .default_dir);
        try tmp.dir.createDir(io, "exp_c", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "exp_b/secret", .data = "secret-1002" });
        try std.testing.expectEqual(L.E.SUCCESS, L.errno(L.linkat(tmp.dir.handle, "exp_b/secret", tmp.dir.handle, "exp_c/secret", 0)));
        try std.testing.expectEqual(L.E.SUCCESS, L.errno(L.fchownat(tmp.dir.handle, "exp_b/secret", 1002, 1000, 0)));
        try std.testing.expectEqual(L.E.SUCCESS, L.errno(L.fchmodat(tmp.dir.handle, "exp_b/secret", 0o640)));

        var bc_cfg_buf: [1024]u8 = undefined;
        const bc_cfg = try std.fmt.bufPrint(&bc_cfg_buf,
            \\"{s}/exp_b" *(ro,all_squash,anonuid=1002,anongid=1000)
            \\"{s}/exp_c" *(ro,all_squash,anonuid=501,anongid=2000)
            \\
        , .{ base, base });
        const srv2 = try std.testing.allocator.create(Nfs4.Server);
        defer std.testing.allocator.destroy(srv2);
        srv2.* = .{
            .boot = 8,
            .io = io,
            .state_dir = tmp.dir,
            .exports = try Exports.fromText(io, bc_cfg, base, @splat(0x45), &.{}),
        };
        defer srv2.exports.deinit(io);
        testSession(srv2, @splat(0xac), 16);
        var conn2 = connFrom(srv2, ip4Addr(10, 0, 0, 1));
        var c2: Comp = .{};

        // Readable through exp_b (1002:1000)
        {
            const a = try c2.begin(srv2, 5);
            try lookupPath(a, &.{ "exp_b", "secret" });
            try a.word(@backingInt(Nfs4.Op.read));
            try writeSid(a, .{ .seqid = 0, .other = @splat(0) });
            try a.hyper(0);
            try a.word(64);
            try a.word(@backingInt(Nfs4.Op.getfh)); // disable sendfile trailer so bytes land inline
            var res = try c2.run(srv2, &conn2);
            try std.testing.expectEqual(@as(u32, 0), res.status);
            try expectOp(&res.r, .putrootfh, .ok);
            try expectOp(&res.r, .lookup, .ok);
            try expectOp(&res.r, .lookup, .ok);
            try expectOp(&res.r, .read, .ok);
            _ = try res.r.word(); // eof
            try std.testing.expectEqualStrings("secret-1002", try res.r.bytes());
        }
        // Refused through exp_c (501:2000)
        {
            const a = try c2.begin(srv2, 4);
            try lookupPath(a, &.{ "exp_c", "secret" });
            try a.word(@backingInt(Nfs4.Op.read));
            try writeSid(a, .{ .seqid = 0, .other = @splat(0) });
            try a.hyper(0);
            try a.word(64);
            try std.testing.expectEqual(@backingInt(Nfs4.Status.access), (try c2.run(srv2, &conn2)).status);
        }
    }
}

test "cross-export RENAME/LINK -> XDEV, cross-export COPY & CLONE enforce dual-export permissions (#27)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "a", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/src", .data = "cross-export payload" });
    try tmp.dir.createDir(io, "b", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "b/dst", .data = "" });
    try tmp.dir.createDir(io, "ro", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ro/src", .data = "from-ro-export" });
    try tmp.dir.createDir(io, "priv", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "priv/secret", .data = "top-secret" });
    try tmp.dir.createDir(io, "barge.clients", .default_dir);

    var base_buf: [1024]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    var cfg_buf: [1024]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf,
        \\"{s}/a" *(rw)
        \\"{s}/b" *(rw)
        \\"{s}/ro" *(ro)
        \\"{s}/priv" 10.0.0.10(ro)
        \\
    , .{ base, base, base, base });

    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{
        .boot = 7,
        .io = io,
        .state_dir = tmp.dir,
        .exports = try Exports.fromText(io, cfg, base, @splat(0x55), &.{}),
    };
    defer server.exports.deinit(io);
    testSession(server, @splat(0xab), 16);

    var conn10 = connFrom(server, ip4Addr(10, 0, 0, 10));
    var conn50 = connFrom(server, ip4Addr(10, 0, 0, 50));
    var c: Comp = .{};

    var a_dir_buf: [Export.Fh.max_len]u8 = undefined;
    var b_dir_buf: [Export.Fh.max_len]u8 = undefined;
    var ro_dir_buf: [Export.Fh.max_len]u8 = undefined;
    var priv_file_buf: [Export.Fh.max_len]u8 = undefined;
    var a_file_buf: [Export.Fh.max_len]u8 = undefined;
    var ro_file_buf: [Export.Fh.max_len]u8 = undefined;
    var b_dst_buf: [Export.Fh.max_len]u8 = undefined;
    var ro_src_open_buf: [Export.Fh.max_len]u8 = undefined;

    const a_dir = try lookupWire(&c, server, &conn10, &.{"a"}, &a_dir_buf);
    const b_dir = try lookupWire(&c, server, &conn10, &.{"b"}, &b_dir_buf);
    const ro_dir = try lookupWire(&c, server, &conn10, &.{"ro"}, &ro_dir_buf);
    const a_file = try lookupWire(&c, server, &conn10, &.{ "a", "src" }, &a_file_buf);
    const ro_file = try lookupWire(&c, server, &conn10, &.{ "ro", "src" }, &ro_file_buf);
    const priv_file = try lookupWire(&c, server, &conn10, &.{ "priv", "secret" }, &priv_file_buf);
    const b_dst_open = try openAtFh(&c, server, &conn10, b_dir.fh, "w1", "dst", 2, null, &b_dst_buf);
    try std.testing.expectEqual(@as(u32, 0), b_dst_open.status);
    _ = try openAtFh(&c, server, &conn10, ro_dir.fh, "r1", "src", 1, null, &ro_src_open_buf);

    // Cross-export RENAME (a -> b) returns NFS4ERR_XDEV (18)
    {
        const a = try c.begin(server, 5);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(a_dir.fh);
        try a.word(@backingInt(Nfs4.Op.savefh));
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(b_dir.fh);
        try a.word(@backingInt(Nfs4.Op.rename));
        try a.bytes("src");
        try a.bytes("moved");
        try std.testing.expectEqual(@backingInt(Nfs4.Status.xdev), (try c.run(server, &conn10)).status);
        // Source file stays intact
        _ = try Export.statAt(tmp.dir.handle, "a/src");
    }

    // Cross-export LINK (a/src -> b/hard) returns NFS4ERR_XDEV (18)
    {
        const a = try c.begin(server, 5);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(a_file.fh);
        try a.word(@backingInt(Nfs4.Op.savefh));
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(b_dir.fh);
        try a.word(@backingInt(Nfs4.Op.link));
        try a.bytes("hard");
        try std.testing.expectEqual(@backingInt(Nfs4.Status.xdev), (try c.run(server, &conn10)).status);
    }

    // Cross-export COPY from `ro/src` -> `b/dst` (rw) succeeds
    {
        const a = try beginV42(&c, server, 4);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(ro_file.fh);
        try a.word(@backingInt(Nfs4.Op.savefh));
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(b_dst_open.fh);
        try a.word(@backingInt(Nfs4.Op.copy));
        try writeSid(a, .{ .seqid = 0, .other = @splat(0) }); // anonymous source stateid
        try writeSid(a, b_dst_open.sid);
        for ([_]u64{ 0, 0, 0 }) |v| try a.hyper(v);
        for ([_]u32{ 1, 1, 0 }) |v| try a.word(v);
        var res = try c.run(server, &conn10);
        try std.testing.expectEqual(@as(u32, 0), res.status);
        try expectOp(&res.r, .putfh, .ok);
        try expectOp(&res.r, .savefh, .ok);
        try expectOp(&res.r, .putfh, .ok);
        try expectOp(&res.r, .copy, .ok);
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings("from-ro-export", try tmp.dir.readFile(io, "b/dst", &buf));
    }

    // Cross-export COPY into `ro/src` fails with ROFS
    {
        const a = try beginV42(&c, server, 4);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(a_file.fh);
        try a.word(@backingInt(Nfs4.Op.savefh));
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(ro_file.fh);
        try a.word(@backingInt(Nfs4.Op.copy));
        try writeSid(a, .{ .seqid = 0, .other = @splat(0) });
        try writeSid(a, b_dst_open.sid);
        for ([_]u64{ 0, 0, 0 }) |v| try a.hyper(v);
        for ([_]u32{ 1, 1, 0 }) |v| try a.word(v);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.rofs), (try c.run(server, &conn10)).status);
    }

    // Cross-export COPY with source in denied export (`priv/secret` from 10.0.0.50) -> ACCESS
    {
        const a = try beginV42(&c, server, 4);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(priv_file.fh);
        try a.word(@backingInt(Nfs4.Op.savefh));
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(b_dst_open.fh);
        try a.word(@backingInt(Nfs4.Op.copy));
        try writeSid(a, .{ .seqid = 0, .other = @splat(0) });
        try writeSid(a, b_dst_open.sid);
        for ([_]u64{ 0, 0, 0 }) |v| try a.hyper(v);
        for ([_]u32{ 1, 1, 0 }) |v| try a.word(v);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.access), (try c.run(server, &conn50)).status);
    }

    // Cross-export CLONE into `ro/src` -> ROFS
    {
        const a = try beginV42(&c, server, 4);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(a_file.fh);
        try a.word(@backingInt(Nfs4.Op.savefh));
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(ro_file.fh);
        try a.word(@backingInt(Nfs4.Op.clone));
        try writeSid(a, .{ .seqid = 0, .other = @splat(0) });
        try writeSid(a, b_dst_open.sid);
        for ([_]u64{ 0, 0, 0 }) |v| try a.hyper(v);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.rofs), (try c.run(server, &conn10)).status);
    }
}

test "BARGE_EXPORTS startup resolution: empty matches unset, 0 disables, explicit is strict (#27)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "a", .default_dir);

    var base_buf: [1024]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    var def_buf: [1200]u8 = undefined;
    const def_path = try std.fmt.bufPrint(&def_buf, "{s}/barge.exports", .{base});
    var alt_buf: [1200]u8 = undefined;
    const alt_path = try std.fmt.bufPrint(&alt_buf, "{s}/custom.exports", .{base});
    var miss_buf: [1200]u8 = undefined;
    const miss_path = try std.fmt.bufPrint(&miss_buf, "{s}/missing.exports", .{base});

    // Missing default file falls back to single-dir mode for both null and ""
    try std.testing.expect((try Exports.loadStartup(io, null, def_path, base, @splat(0x11), &.{})) == null);
    try std.testing.expect((try Exports.loadStartup(io, "", def_path, base, @splat(0x11), &.{})) == null);

    var cfg_buf: [1024]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf, "\"{s}/a\" *(ro)\n", .{base});
    try tmp.dir.writeFile(io, .{ .sub_path = "barge.exports", .data = cfg });
    try tmp.dir.writeFile(io, .{ .sub_path = "custom.exports", .data = cfg });

    // Present default file loads for null and ""; "0" disables even when default exists
    for ([_]?[]const u8{ null, "" }) |setting| {
        var loaded = (try Exports.loadStartup(io, setting, def_path, base, @splat(0x11), &.{})).?;
        defer loaded.table.deinit(io);
        try std.testing.expectEqual(@as(u8, 1), loaded.table.count);
        try std.testing.expectEqualStrings(def_path, loaded.file);
    }
    try std.testing.expect((try Exports.loadStartup(io, "0", def_path, base, @splat(0x11), &.{})) == null);

    // Explicit path loads and missing explicit path fails strictly
    var loaded_alt = (try Exports.loadStartup(io, alt_path, def_path, base, @splat(0x11), &.{})).?;
    defer loaded_alt.table.deinit(io);
    try std.testing.expectEqualStrings(alt_path, loaded_alt.file);
    try std.testing.expectError(error.FileNotFound, Exports.loadStartup(io, miss_path, def_path, base, @splat(0x11), &.{}));
}

test "LOCKT enforces per-export host checks and rejects pseudo-root; SECINFO checks nested sub-export access (#27)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "priv", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "priv/f", .data = "secret" });
    try tmp.dir.createDir(io, "Media", .default_dir);
    try tmp.dir.createDir(io, "Media/icloud", .default_dir);

    var base_buf: [1024]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    var cfg_buf: [1024]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf,
        \\"{s}/priv" 10.0.0.10(rw)
        \\"{s}/Media" *(ro)
        \\"{s}/Media/icloud" 10.0.0.10(ro)
        \\
    , .{ base, base, base });

    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{
        .boot = 7,
        .io = io,
        .state_dir = tmp.dir,
        .exports = try Exports.fromText(io, cfg, base, @splat(0x88), &.{}),
    };
    defer server.exports.deinit(io);
    testSession(server, @splat(0xab), 16);

    var conn10 = connFrom(server, ip4Addr(10, 0, 0, 10));
    var conn50 = connFrom(server, ip4Addr(10, 0, 0, 50));
    var c: Comp = .{};

    var priv_fh_buf: [Export.Fh.max_len]u8 = undefined;
    var media_fh_buf: [Export.Fh.max_len]u8 = undefined;
    const priv_file = try lookupWire(&c, server, &conn10, &.{ "priv", "f" }, &priv_fh_buf);
    const media_dir = try lookupWire(&c, server, &conn10, &.{"Media"}, &media_fh_buf);

    // Pseudo-root LOCKT -> ISDIR
    {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.lockt));
        try a.word(1); // READ_LT
        try a.hyper(0);
        try a.hyper(10);
        try a.hyper(1);
        try a.bytes("o");
        try std.testing.expectEqual(@backingInt(Nfs4.Status.isdir), (try c.run(server, &conn10)).status);
    }

    // LOCKT on `priv/f`: allowed for 10.0.0.10, ACCESS for 10.0.0.50
    for ([_]struct { cn: *Connection, expect: Nfs4.Status }{
        .{ .cn = &conn10, .expect = .ok },
        .{ .cn = &conn50, .expect = .access },
    }) |tc| {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(priv_file.fh);
        try a.word(@backingInt(Nfs4.Op.lockt));
        try a.word(1); // READ_LT
        try a.hyper(0);
        try a.hyper(10);
        try a.hyper(1);
        try a.bytes("o");
        try std.testing.expectEqual(@backingInt(tc.expect), (try c.run(server, tc.cn)).status);
    }

    // SECINFO on `Media` for nested sub-export `icloud`: ok for 10.0.0.10, ACCESS for 10.0.0.50
    for ([_]struct { cn: *Connection, expect: Nfs4.Status }{
        .{ .cn = &conn10, .expect = .ok },
        .{ .cn = &conn50, .expect = .access },
    }) |tc| {
        const a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(media_dir.fh);
        try a.word(@backingInt(Nfs4.Op.secinfo));
        try a.bytes("icloud");
        try std.testing.expectEqual(@backingInt(tc.expect), (try c.run(server, tc.cn)).status);
    }
}

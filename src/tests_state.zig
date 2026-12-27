//! The CS, LK and DEL rows of docs/qa/scenarios.md that the wire cannot reach: silences of leases and hours, tables
//! and records set by hand, and a NAS writer inside a client's change.
const std = @import("std");
const Xdr = @import("xdr.zig");
const Nfs4 = @import("nfs/protocol.zig");
const Export = @import("export.zig");
const Exports = @import("exports.zig");
const recovery = @import("nfs/recovery.zig");
const Connection = @import("transport.zig").Connection;
const t = @import("tests.zig");
const linux = std.os.linux;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const lease = 3;

/// A server over a temporary directory holding the files "f" and "g", with client 1 in record 0; on Linux its
/// session has a back channel whose writes fail.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    server: *Nfs4.Server,
    conn: Connection = undefined,
    c: t.Comp = .{},

    fn init(fx: *Fixture) !void {
        fx.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .server = try std.testing.allocator.create(Nfs4.Server) };
        for ([_][]const u8{ "f", "g" }) |name| try fx.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "hello" });
        if (Nfs4.delegations) try t.delegServer(fx.server, fx.tmp.dir, &fx.conn) else {
            fx.server.* = .{ .boot = 7, .io = io, .state_dir = fx.tmp.dir, .exports = Exports.single(try t.testExport(fx.tmp.dir), true) };
            t.testSession(fx.server, @splat(0xab), 16);
            fx.conn = t.testConn(fx.server);
        }
        fx.server.limits.lease = lease;
    }

    fn deinit(fx: *Fixture) void {
        for (0..fx.server.delegs.len) |i| fx.server.freeDeleg(i);
        _ = fx.server.dropOpens(1);
        if (Nfs4.delegations) _ = linux.close(fx.server.notify);
        std.testing.allocator.destroy(fx.server);
        fx.tmp.cleanup();
    }

    fn handle(fx: *Fixture, name: []const u8) !Export.Fh {
        return fx.server.rootExport().child(fx.server.rootExport().root, name);
    }

    /// Client 1's delegation on the file: from an OPEN where barge grants them, else made by hand.
    fn delegate(fx: *Fixture, name: []const u8) !usize {
        const fh = try fx.handle(name);
        if (Nfs4.delegations) {
            fx.callable();
            try expectEqual(1, (try t.openAs(&fx.c, fx.server, &fx.conn, "o", name, 1, null)).deleg);
            return t.heldDeleg(fx.server, fh).?;
        }
        fx.server.delegs[0] = .{ .fh = fh, .gen = 11, .clientid = 1, .file = try fx.tmp.dir.openFile(io, name, .{}) };
        return 0;
    }

    /// The back channel up again, after a recall whose write failed took it down.
    fn callable(fx: *Fixture) void {
        fx.server.clients[0].?.session.?.back = .{ .conn = &fx.conn, .program = 0x40000000, .seq = 0 };
    }

    /// SEQUENCE and one more operation, the reply to be cached; the compound's status.
    fn sequence(fx: *Fixture, slot: u32, seqid: u32, op: Nfs4.Op) !Nfs4.Status {
        const sid: [16]u8 = @splat(0xab);
        var a: Xdr.Writer = .{ .buf = &fx.c.args };
        try a.bytes("");
        for ([_]u32{ 1, 2, @backingInt(Nfs4.Op.sequence) }) |v| try a.word(v);
        try a.fixed(&sid);
        for ([_]u32{ seqid, slot, slot, 1, @backingInt(op) }) |v| try a.word(v);
        var w: Xdr.Writer = .{ .buf = &fx.c.out };
        _ = try fx.server.compound(t.testCall(a.written()), &w, &fx.conn);
        var r: Xdr.Reader = .{ .buf = w.written() };
        return @fromBackingInt(try r.word());
    }
};

test "CS-10: a SEQUENCE that runs or replays renews the lease, one that fails does not" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const client = &fx.server.clients[0].?;
    for ([_]struct { slot: u32 = 0, seqid: u32 = 1, op: Nfs4.Op = .putrootfh, busy: bool = false, status: Nfs4.Status, renews: bool = false }{
        .{ .status = .ok, .renews = true },
        .{ .status = .ok, .renews = true }, // the same again: replayed
        .{ .slot = 64, .status = .badslot },
        .{ .seqid = 5, .status = .seq_misordered },
        .{ .op = .getfh, .status = .seq_false_retry },
        .{ .busy = true, .status = .delay },
    }) |case| {
        if (case.busy) client.session.?.slots[0].state = .busy;
        const before = fx.server.now() - (lease - 1);
        client.renewed = before;
        try expectEqual(case.status, try fx.sequence(case.slot, case.seqid, case.op));
        try expectEqual(case.renews, client.renewed != before);
    }
}

test "CS-11: after an hour of silence one SEQUENCE revives a client's open, its lock and its delegation" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    const opened = try t.openAs(&fx.c, s, &fx.conn, "o", "f", 3, null);
    var locked = try t.lockNew(&fx.c, s, &fx.conn, "f", opened.sid, "l", true, 0, 5);
    try expectEqual(0, locked.status);
    const lock = try Nfs4.Server.readStateid(&locked.r);
    const i = try fx.delegate("g");
    const deleg = t.delegStateid(s, i, s.delegs[i].?.gen);

    s.clients[0].?.renewed -= 3600;
    try expectEqual(0, s.expire());
    s.sweepDelegs();
    try expect(s.clients[0].?.courtesy);
    try expectEqual(0, try t.sequenceFlags(s, &fx.conn));
    try expect(!s.clients[0].?.courtesy);
    try expectEqual(.ok, try t.onPath(&fx.c, s, &fx.conn, &.{"f"}, .read, lock));
    try expectEqual(0, try t.sidOp(&fx.c, s, &fx.conn, "f", .locku, lock));
    try expectEqual(0, try t.sidOp(&fx.c, s, &fx.conn, "g", .delegreturn, deleg));
}

test "CS-12: a silent client goes after ten leases, also with only a revoked delegation; with a live one it stays" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    const week = 7 * 24 * 3600;
    for ([_]struct { idle: i64, holds: enum { nothing, delegation, revoked } = .nothing, goes: bool }{
        .{ .idle = 10 * lease, .goes = false },
        .{ .idle = 10 * lease + 1, .goes = true },
        .{ .idle = week, .holds = .delegation, .goes = false },
        .{ .idle = 10 * lease + 1, .holds = .revoked, .goes = true },
    }) |case| {
        const released = while (true) {
            t.testSession(s, @splat(0xab), 8);
            s.delegs[0] = if (case.holds == .nothing) null else .{ .fh = try fx.handle("f"), .gen = 1, .clientid = 1, .state = if (case.holds == .revoked) .revoked else .held };
            const now = s.now();
            s.clients[0].?.renewed = now - case.idle;
            const n = s.expire();
            if (s.now() == now) break n; // else the clock ticked in between: again
        };
        try expectEqual(@as(u32, @intFromBool(case.goes)), released);
        try expectEqual(if (case.goes) Nfs4.Status.badsession else .ok, try fx.sequence(0, 1, .putrootfh));
        try expect((s.delegs[0] != null) == (case.holds == .delegation));
        s.clients[0] = null;
    }
    t.testSession(s, @splat(0xab), 8);
}

test "CS-14: a full table takes the longest idle client that holds a slot in it, not one idle longer without" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    for ([_]Nfs4.Server.Table{ .opens, .locks, .ranges }) |table| {
        t.testClient(s, 1, 2, 90); // holds slots of the tables before this one only
        t.testClient(s, 2, 3, 5);
        t.testClient(s, 3, 4, 7);
        s.opens = @splat(null);
        s.locks = @splat(null);
        s.ranges = @splat(null);
        const n = @backingInt(table);
        for ([_]u64{ 2, 3, 4 }, 0..) |id, k| {
            if (n > 0 or id != 2) _ = s.allocOpen(.{}, 1, 0, id, "z").?;
            if (n > 1 or (n == 1 and id != 2)) s.locks[k] = .{ .fh = .{}, .gen = 1, .clientid = id, .owner = undefined, .owner_len = 0, .open = 0, .seqid = 1 };
            if (n == 2 and id != 2) s.ranges[k] = .{ .state = @intCast(k), .start = 0, .last = 0, .write = false };
        }
        try expect(s.releaseIdlest(table, 1, "test"));
        try expect(s.clients[3] == null and s.clients[2] != null and s.clients[1] != null);
        try expect(s.releaseIdlest(table, 1, "test"));
        try expect(s.clients[2] == null and s.clients[1] != null);
        try expect(!s.releaseIdlest(table, 1, "test"));
    }
}

test "LK-11: a new LOCK waits until grace is over and the client has sent RECLAIM_COMPLETE, by a new or a known owner" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    const opened = try t.openAs(&fx.c, s, &fx.conn, "o", "f", 3, null);
    var first = try t.lockNew(&fx.c, s, &fx.conn, "f", opened.sid, "known", true, 0, 1);
    var known = try Nfs4.Server.readStateid(&first.r);
    known.seqid = 0; // the current one, whatever came before
    for ([_][2]bool{ .{ true, true }, .{ true, false }, .{ false, false }, .{ false, true } }) |case| {
        s.grace_end = if (case[0]) s.now() + 100 else 0;
        s.clients[0].?.reclaimed = case[1];
        const status: Nfs4.Status = if (!case[0] and case[1]) .ok else .grace;
        try expectEqual(@backingInt(status), (try t.lockNew(&fx.c, s, &fx.conn, "f", opened.sid, "new", true, 10, 1)).status);
        const a = try fx.c.begin(s, 3);
        try t.lookupPath(a, &.{"f"});
        for ([_]u32{ @backingInt(Nfs4.Op.lock), 2, 0 }) |v| try a.word(v);
        try a.hyper(20);
        try a.hyper(1);
        try a.word(0); // a lock owner with a stateid
        try t.writeSid(a, known);
        try a.word(0);
        try expectEqual(@backingInt(status), (try fx.c.run(s, &fx.conn)).status);
    }
}

var broken_fd = std.atomic.Value(i32).init(-1);

fn leaseSignal(_: linux.SIG, info: *const linux.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    broken_fd.store(info.fields.sigpoll.fd, .monotonic);
}

test "DEL-05: a NAS process that opens the file for writing inside the holder's RENAME is held up, and recalls" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    const i = try fx.delegate("f");
    var before: linux.Sigaction = undefined;
    const signal: linux.SIG = @fromBackingInt(Nfs4.lease_signal);
    try expectEqual(.SUCCESS, linux.errno(linux.sigaction(signal, &.{ .handler = .{ .sigaction = leaseSignal }, .mask = linux.sigemptyset(), .flags = linux.SA.SIGINFO }, &before)));
    defer _ = linux.sigaction(signal, &before, null);

    const rename = try s.changeBegin(try fx.handle("f"), 1, .meta);
    const writer = linux.openat(fx.tmp.dir.handle, "f", .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, 0);
    try expectEqual(.AGAIN, linux.errno(writer));
    for (0..1000) |_| {
        if (broken_fd.load(.monotonic) >= 0) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try expectEqual(s.delegs[i].?.file.?.handle, broken_fd.load(.monotonic));
    s.leaseBroken(broken_fd.load(.monotonic));
    try expect(s.delegs[i].?.state != .held);
    s.changeEnd(rename);
}

test "a same-tick NAS move recalls despite an unchanged snapshot" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    const d = &s.delegs[try fx.delegate("f")].?;
    const mine = try s.changeBegin(d.fh, 1, .meta);
    s.fileMoved(d.watch);
    try expectEqual(.held, d.state);
    s.changeEnd(mine);
    s.fileChanged(d.watch, "unchanged");
    try expectEqual(.held, d.state);
    s.fileMoved(d.watch);
    try expect(d.state != .held);
}

test "CLAIM_PREVIOUS reclaims the open but no delegation during a change" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    s.grace_end = s.now() + 60;
    s.clients[0].?.reclaimed = false;
    s.clients[0].?.recorded = true;
    const fh = try fx.handle("f");
    const change = try s.changeBegin(fh, 2, .meta);
    defer s.changeEnd(change);
    var a = try fx.c.begin(s, 2);
    try a.word(@backingInt(Nfs4.Op.putfh));
    try a.bytes(fh.wire());
    try a.word(@backingInt(Nfs4.Op.open));
    try a.word(0);
    try a.word(1);
    try a.word(0);
    try a.hyper(1);
    try a.bytes("reader");
    try a.word(0);
    try a.word(1); // CLAIM_PREVIOUS
    try a.word(1); // read delegation
    try expectEqual(0, (try fx.c.run(s, &fx.conn)).status);
    try expect(s.opens[0] != null);
    try expect(t.heldDeleg(s, fh) == null);
}

test "DEL-09: the sweep recalls when any one recorded field differs, and never inside the holder's change" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    const d = &s.delegs[try fx.delegate("f")].?;
    s.sweepDelegs();
    try expectEqual(.held, d.state);
    const seen = d.seen;
    inline for (@typeInfo(Nfs4.Server.Seen).@"struct".field_names) |name| {
        const field = &@field(d.seen, name);
        const number = if (@typeInfo(@TypeOf(field.*)) == .@"struct") &field.nsec else field;
        d.seen = seen;
        number.* ^= 1;
        const mine = try s.changeBegin(d.fh, 1, .meta);
        s.sweepDelegs();
        s.fileChanged(d.watch, "changed");
        try expectEqual(.held, d.state);
        s.changeEnd(mine); // records the inode as it is
        try expectEqual(seen, d.seen);
        number.* ^= 1;
        s.sweepDelegs();
        try expect(d.state != .held);
        d.state = .held;
        fx.callable();
    }
}

test "DEL-20: BADHANDLE frees at once the delegation of a file with no name left, not one with a name; BAD_STATEID frees neither" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    for ([_]struct { unlinked: bool, status: Nfs4.Status, freed: bool }{
        .{ .unlinked = true, .status = .badhandle, .freed = true },
        .{ .unlinked = false, .status = .badhandle, .freed = false },
        .{ .unlinked = true, .status = .bad_stateid, .freed = false },
    }) |case| {
        var fx: Fixture = undefined;
        try fx.init();
        defer fx.deinit();
        const s = fx.server;
        const i = try fx.delegate("f");
        if (case.unlinked) try fx.tmp.dir.deleteFile(io, "f");
        s.delegs[i].?.state = .recalled;
        s.delegs[i].?.since = s.millis();
        s.clients[0].?.session.?.back = .{ .conn = &fx.conn, .program = 0x40000000, .seq = 1, .busy = true, .xid = 0x62000001, .pending = i, .pending_gen = s.delegs[i].?.gen };
        var buf: [128]u8 = undefined;
        s.callbackReply(&fx.conn, try t.callbackReplyRecord(&buf, case.status, .ok));
        try expectEqual(case.freed, s.delegs[i] == null);
    }
}

test "DEL-43: a callback that never left whole keeps its sequence id for the next, also when its delegation is gone by then, or it was given up, or another waits behind it" {
    for ([_]enum { returned, given_up, overtaken }{ .returned, .given_up, .overtaken }) |how| {
        var fx: Fixture = undefined;
        try fx.init();
        defer fx.deinit();
        const s = fx.server;
        const i = try fx.delegate("f");
        fx.callable();
        s.delegs[i].?.state = .breaking;
        s.delegs[i].?.since = s.millis();
        s.sendRecalls(1);
        const back = &s.clients[0].?.session.?.back;
        try expect(back.busy and back.seq == 1);
        back.call_len = 0; // the connection's thread took it, and waits for the client to read
        back.taken = back.xid;
        const first = back.xid;
        switch (how) {
            .returned => s.freeDeleg(i),
            .given_up => {
                back.sent -= (@as(i64, lease) + 1) * 1000;
                s.sweepDelegs();
                try expect(!back.busy);
            },
            .overtaken => {
                back.sent -= (@as(i64, lease) + 1) * 1000;
                s.sweepDelegs();
                s.delegs[i + 1] = .{ .fh = try fx.handle("g"), .gen = 99, .clientid = 1, .file = try fx.tmp.dir.openFile(io, "g", .{}), .state = .breaking, .since = s.millis() };
                s.sendRecalls(1);
                try expect(back.busy and back.seq == 2);
            },
        }
        s.callFailed(&fx.conn, first, error.WriteFailed);
        try expect(back.conn == null and !back.busy);
        try expectEqual(0, back.seq);
    }
}

test "DEL-04: a recall nobody answers for a lease gives its slot to the next one; its late reply is nobody's" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    s.clients[0].?.session.?.csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan;
    const i = try fx.delegate("f");
    fx.callable();
    s.delegs[i].?.state = .breaking;
    s.delegs[i].?.since = s.millis();
    s.sendRecalls(1);
    const back = &s.clients[0].?.session.?.back;
    try expect(back.busy and back.seq == 1);
    back.call_len = 0; // the connection's thread took it
    const first = back.xid;
    s.sweepDelegs();
    try expect(back.busy); // the client has a lease to answer
    back.sent -= (@as(i64, lease) + 1) * 1000;
    s.sweepDelegs();
    try expect(!back.busy);

    const g = try fx.handle("g");
    const j = i + 1;
    s.delegs[j] = .{ .fh = g, .gen = 99, .clientid = 1, .file = try fx.tmp.dir.openFile(io, "g", .{}), .state = .breaking, .since = s.millis() };
    s.sendRecalls(1);
    try expect(back.busy and back.seq == 2);
    var buf: [128]u8 = undefined;
    const late = try t.callbackReplyRecord(&buf, .badhandle, .ok);
    std.mem.writeInt(u32, buf[0..4], first, .big);
    s.callbackReply(&fx.conn, late);
    try expect(back.busy and back.pending == j);
}

test "RR-12: the boot number is the clock's seconds, or one more than the last where the clock is not past it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2]u32{ .{ 100, 100 }, .{ 100, 101 }, .{ 101, 102 }, .{ 40, 103 }, .{ 104, 104 }, .{ 2_000_000_000, 2_000_000_000 }, .{ 5, 2_000_000_001 } }) |case|
        try expectEqual(case[1], try recovery.nextBoot(io, tmp.dir, case[0]));
    try tmp.dir.writeFile(io, .{ .sub_path = "barge.boot", .data = "0000000200\ntrailing garbage" });
    try expectEqual(201, try recovery.nextBoot(io, tmp.dir, 42));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0000000201\n", try tmp.dir.readFile(io, "barge.boot", &buf));
    try expectEqual(202, try recovery.nextBoot(io, tmp.dir, 42));
    try expectEqual(std.math.maxInt(u32), try recovery.nextBoot(io, tmp.dir, std.math.maxInt(u32)));
    try std.testing.expectError(error.BootNumberExhausted, recovery.nextBoot(io, tmp.dir, 1));
    try std.testing.expectEqualStrings("4294967295\n", try tmp.dir.readFile(io, "barge.boot", &buf));
    // a power cut left it empty, or half written: as if there were none
    for ([_][]const u8{ "", "garbage", "99999999999\n" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "barge.boot", .data = text });
        try expectEqual(77, try recovery.nextBoot(io, tmp.dir, 77));
        try expectEqual(78, try recovery.nextBoot(io, tmp.dir, 77));
    }
}

test "DEL-27: DELAY after DELAY waits 100 ms to 2 s; only a CB_SEQUENCE that did not move the slot has its id reused" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    s.clients[0].?.session.?.csr_flags = Nfs4.nfs4.create_session4_flag_conn_back_chan;
    const i = try fx.delegate("f");
    const back = &s.clients[0].?.session.?.back;
    var buf: [128]u8 = undefined;
    const Out = struct {
        /// The recall out with sequence id 9, then answered: whether the id is used again.
        fn answered(b: *Nfs4.Server.Backchannel, f: *Fixture, k: usize, record: []const u8) bool {
            f.server.delegs[k].?.state = .recalled;
            b.conn = &f.conn;
            b.program = 0x40000000;
            b.busy = true;
            b.xid = 0x62000001;
            b.seq = 9;
            b.pending = k;
            b.pending_gen = f.server.delegs[k].?.gen;
            f.server.callbackReply(&f.conn, record);
            return b.seq == 8;
        }
    };
    for ([_]u32{ 100, 200, 400, 800, 1600, 2000, 2000 }) |wait| {
        const now = s.millis();
        try expect(Out.answered(back, &fx, i, try t.callbackReplyRecord(&buf, .delay, .delay)));
        try expectEqual(wait, back.backoff);
        try expect(back.not_before >= now + wait and back.not_before <= s.millis() + wait);
        try expectEqual(.breaking, s.delegs[i].?.state);
    }
    try expect(!Out.answered(back, &fx, i, try t.callbackReplyRecord(&buf, .ok, .ok)));
    try expectEqual(0, back.backoff);
    for ([_]Nfs4.Status{ .retry_uncached_rep, .seq_false_retry }) |status|
        try expect(!Out.answered(back, &fx, i, try t.callbackReplyRecord(&buf, status, status)));
    for ([_]Nfs4.Status{ .seq_misordered, .badsession }) |status|
        try expect(Out.answered(back, &fx, i, try t.callbackReplyRecord(&buf, status, status)));
    // refused before its CB_SEQUENCE: the array of results is empty
    const whole = try t.callbackReplyRecord(&buf, .minor_vers_mismatch, .ok);
    std.mem.writeInt(u32, buf[whole.len - 12 ..][0..4], 0, .big);
    try expect(Out.answered(back, &fx, i, whole[0 .. whole.len - 8]));
}

test "DEL-28: FREE_STATEID ends a Mac's revoked delegation, which ten leases do not" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    s.clients[0].?.seq_flags = false;
    s.delegs[0] = .{ .fh = try fx.handle("f"), .gen = 11, .clientid = 1, .state = .revoked, .revoked_at = s.millis() - 12 * lease * 1000 };
    s.sweepDelegs();
    try expect(s.delegs[0] != null);
    const a = try fx.c.begin(s, 1);
    try a.word(@backingInt(Nfs4.Op.free_stateid));
    try t.writeSid(a, t.delegStateid(s, 0, 11));
    try expectEqual(0, (try fx.c.run(s, &fx.conn)).status);
    try expect(s.delegs[0] == null);
}

test "DEL-38: a recall for another client's change holds off new delegations for 60 s" {
    if (!Nfs4.delegations) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const s = fx.server;
    const i = try fx.delegate("f");
    try std.testing.expectError(error.WouldBlock, s.changeBegin(try fx.handle("f"), 2, .meta));
    s.freeDeleg(i);
    // as if 55 s, then 60 s had passed
    for ([_]struct { i64, u32 }{ .{ 55_000, 0 }, .{ 5_000, 1 } }) |case| {
        s.recalled_files[0].?.until -= case[0];
        fx.callable();
        try expectEqual(case[1], (try t.openAs(&fx.c, s, &fx.conn, "o", "f", 1, null)).deleg);
    }
}

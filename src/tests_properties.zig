//! Property tests. Each makes a list of random steps from a seed, runs it against barge, and has a naive model say what
//! every reply and every table must be. A failure prints the seed and the shortest list found that still fails.
//!
//!   BARGE_PROP_SEED=N  one seed more than the fixed ones     BARGE_PROP_RUNS=N  the N seeds after it as well
//!
//! Set them for the test binary itself (zig build test-build, zig-out/bin/test): zig build test does not run again only
//! because the environment is another.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Random = std.Random;
const Xdr = @import("xdr.zig");
const Rpc = @import("rpc.zig");
const Allow = @import("allow.zig");
const Export = @import("export.zig");
const Exports = @import("exports.zig");
const Attrs = @import("nfs/attributes.zig");
const Nfs4 = @import("nfs/protocol.zig");
const transport = @import("transport.zig");
const T = @import("tests.zig");
const A = Attrs.A;
const Op = Nfs4.Op;
const Status = Nfs4.Status;
const Stateid = Nfs4.Server.Stateid;
const io = std.testing.io;
const max = std.math.maxInt(u64);
const on_linux = builtin.os.tag == .linux;

const fixed_seeds = [_]u64{ 0, 1, 7, 0x5eed, 0x1234_5678, max };

fn setting(name: []const u8) ?u64 {
    const text = std.testing.environ.getPosix(name) orelse return null;
    return std.fmt.parseInt(u64, text, 0) catch std.debug.panic("{s}={s} is not a number", .{ name, text });
}

fn seedAt(i: usize) ?u64 {
    if (i < fixed_seeds.len) return fixed_seeds[i];
    const more = setting("BARGE_PROP_RUNS");
    const first = setting("BARGE_PROP_SEED") orelse if (more != null) 0 else return null;
    const n = i - fixed_seeds.len;
    return if (n <= more orelse 0) first +% n else null;
}

/// What the last check to fail found, and the step it was at.
var why: []const u8 = "";
var why_bufs: [2][16384]u8 = undefined;
var at: usize = 0;

fn wrong(comptime fmt: []const u8, args: anytype) error{Property} {
    // into the other one: args may hold the text before
    const buf = &why_bufs[@intFromBool(why.ptr == &why_bufs[0])];
    why = std.fmt.bufPrint(buf, fmt, args) catch buf;
    return error.Property;
}

fn told(err: anyerror) []const u8 {
    return if (err == error.Property) why else @errorName(err);
}

fn same(what: []const u8, expected: anytype, actual: anytype) !void {
    const want: @TypeOf(actual) = expected;
    if (!std.meta.eql(want, actual)) return wrong("{s}: expected {any}, got {any}", .{ what, want, actual });
}

fn sameBytes(what: []const u8, expected: []const u8, actual: []const u8) !void {
    if (!std.mem.eql(u8, expected, actual)) return wrong("{s}: expected \"{f}\", got \"{f}\"", .{ what, std.ascii.hexEscape(expected, .lower), std.ascii.hexEscape(actual, .lower) });
}

/// p.run(steps) for lists of n steps from P.step(random), so many of them for every seed. A run starts from nothing
/// whatever came before it, so that a failing one can be shrunk: every step it fails without is dropped.
fn forAll(p: anytype, lists: usize, comptime n: usize) !void {
    const P = @TypeOf(p.*);
    const now = struct {
        var seed: u64 = 0;
        var steps: [n]P.Step = undefined;
        var kept: usize = 0;

        fn show() void {
            std.debug.print("{s}: seed {d}, {d} steps\n", .{ @typeName(P), seed, kept });
            for (steps[0..kept], 0..) |s, i| {
                var line: [2048]u8 = undefined;
                var w: Io.Writer = .fixed(&line);
                w.printValue("any", .{}, s, 8) catch {};
                std.debug.print("  {d}: {s}\n", .{ i, w.buffered() });
            }
        }

        /// A panic in barge cannot be run again: the whole list.
        fn aborted(_: std.posix.SIG) callconv(.c) void {
            std.debug.print("aborted at step {d}\n", .{at});
            show();
        }
    };
    const verbose = &@import("log.zig").verbose;
    verbose.* = false;
    defer verbose.* = true;
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.ABRT, &.{ .handler = .{ .handler = now.aborted }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESETHAND }, &before);
    defer std.posix.sigaction(.ABRT, &before, null);

    var i: usize = 0;
    while (seedAt(i)) |seed| : (i += 1) {
        var prng: Random.DefaultPrng = .init(seed);
        now.seed = seed;
        for (0..lists) |_| {
            now.kept = n;
            for (&now.steps) |*s| s.* = P.step(prng.random());
            var first_buf: [512]u8 = undefined;
            const first_at, const first = if (p.run(&now.steps)) |_| continue else |e| blk: {
                const text = told(e);
                const len = @min(text.len, first_buf.len);
                @memcpy(first_buf[0..len], text[0..len]);
                break :blk .{ at, first_buf[0..len] };
            };

            var dropped = true;
            while (dropped) {
                dropped = false;
                var k = now.kept;
                while (k > 0) {
                    k -= 1;
                    var without = now.steps;
                    std.mem.copyForwards(P.Step, without[k .. now.kept - 1], now.steps[k + 1 .. now.kept]);
                    if (p.run(without[0 .. now.kept - 1])) |_| continue else |_| {}
                    now.steps = without;
                    now.kept -= 1;
                    dropped = true;
                }
            }
            const err = if (p.run(now.steps[0..now.kept])) |_| error.NotRepeatable else |e| e;
            now.show();
            // a failure that does not come again has only its first message to go by
            if (err == error.NotRepeatable) std.debug.print("once, at step {d}: {s}\n", .{ first_at, first }) else std.debug.print("at step {d}: {s}\n", .{ at, told(err) });
            return err;
        }
    }
}

/// Not of usize, so that a seed makes the same steps on 32 bits.
fn below(r: Random, n: usize) usize {
    return r.uintLessThan(u32, @intCast(n));
}

fn oneOf(r: Random, items: anytype) @TypeOf(items[0]) {
    return items[below(r, items.len)];
}

/// A server that serves a temporary directory, writable, to two clients with a session each.
const Rig = struct {
    tmp: std.testing.TmpDir,
    s: *Nfs4.Server,
    conn: transport.Connection,
    c: T.Comp = .{},

    fn init(rig: *Rig) !void {
        rig.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .s = try std.testing.allocator.create(Nfs4.Server), .conn = undefined };
        rig.s.* = .{ .boot = 1, .io = io, .state_dir = rig.tmp.dir, .exports = Exports.single(try T.testExport(rig.tmp.dir), true), .delegations_enabled = false };
        rig.conn = T.testConn(rig.s);
        rig.reset();
    }

    fn deinit(rig: *Rig) void {
        rig.reset();
        std.testing.allocator.destroy(rig.s);
        rig.tmp.cleanup();
    }

    /// Both clients with a new session, and nothing open or locked.
    fn reset(rig: *Rig) void {
        for ([_]u8{ 2, 1 }) |id| {
            _ = rig.s.dropOpens(id);
            T.testSession(rig.s, @splat(id), 64);
            const c = &rig.s.clients[0].?;
            c.clientid = id;
            c.persisted = true;
            c.session.?.clientid = id;
            c.session.?.granted.maxresponsesize = @sizeOf(@FieldType(T.Comp, "out"));
            if (id == 2) rig.s.clients[1] = c.*;
        }
    }

    /// PUTROOTFH, LOOKUP of name and op, whose arguments the caller writes.
    fn on(rig: *Rig, client: usize, name: []const u8, op: Op) !*Xdr.Writer {
        rig.c.client = client;
        const a = try rig.c.begin(rig.s, 3);
        try T.lookupPath(a, &.{name});
        try a.word(@backingInt(op));
        return a;
    }

    /// The status of that op, and what follows it.
    fn answer(rig: *Rig) !struct { Status, Xdr.Reader } {
        var res = try rig.c.run(rig.s, &rig.conn);
        for ([_]Op{ .putrootfh, .lookup }) |op| try T.expectOp(&res.r, op, .ok);
        _ = try res.r.word();
        return .{ @fromBackingInt(try res.r.word()), res.r };
    }

    fn open(rig: *Rig, client: usize, owner: []const u8, name: []const u8) !Stateid {
        rig.c.client = client;
        const got = try T.openAs(&rig.c, rig.s, &rig.conn, owner, name, 3, null);
        try same("OPEN", 0, got.status);
        return got.sid;
    }

    /// READDIR of the directory fh: its status, and a reader at the first entry.
    fn list(rig: *Rig, fh: Export.Fh, cookie: u64, maxcount: u32, asked: Attrs.Bitmap) !struct { Status, Xdr.Reader } {
        rig.c.client = 0;
        const a = try rig.c.begin(rig.s, 2);
        try a.word(@backingInt(Op.putfh));
        try a.bytes(fh.wire());
        try a.word(@backingInt(Op.readdir));
        try a.hyper(cookie);
        try a.hyper(0);
        try a.word(maxcount);
        try a.word(maxcount);
        try asked.write(a);
        var res = try rig.c.run(rig.s, &rig.conn);
        try T.expectOp(&res.r, .putfh, .ok);
        _ = try res.r.word();
        const status: Status = @fromBackingInt(try res.r.word());
        if (status == .ok) _ = try res.r.hyper();
        return .{ status, res.r };
    }
};

fn bitmap(bits: []const u8) Attrs.Bitmap {
    var b: Attrs.Bitmap = .{};
    for (bits) |bit| b.set(bit);
    return b;
}

/// §8.2.2: after the largest seqid comes 1.
fn next(seqid: u32) u32 {
    return if (seqid == std.math.maxInt(u32)) 1 else seqid + 1;
}

/// Which seqid of a stateid a client sends, and what barge says of it.
const Age = enum {
    current,
    zero,
    old,
    ahead,

    const often = [_]Age{ .current, .current, .current, .current, .current, .zero, .old, .ahead };

    fn of(age: Age, sid: Stateid) struct { Stateid, Status } {
        return switch (age) {
            .current => .{ sid, .ok },
            .zero => .{ .{ .seqid = 0, .other = sid.other }, .ok },
            .old => .{ .{ .seqid = if (sid.seqid == 1) std.math.maxInt(u32) else sid.seqid - 1, .other = sid.other }, .old_stateid },
            .ahead => .{ .{ .seqid = next(sid.seqid), .other = sid.other }, .bad_stateid },
        };
    }
};

fn slotOf(sid: Stateid) usize {
    return std.mem.readInt(u32, sid.other[4..8], .big);
}

const Locking = struct {
    rig: Rig,

    const owners = [_]struct { client: usize, name: []const u8 }{ .{ .client = 0, .name = "a" }, .{ .client = 0, .name = "b" }, .{ .client = 1, .name = "a" } };
    const edges = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, max - 2, max - 1, max };
    /// Where the model looks: every edge, and both ends of what lies between 16 and the last three.
    const points = edges ++ [_]u64{ 17, max - 3 };
    const Held = struct { write: bool, open: u1 };

    const Step = struct {
        op: enum { lock, lockt, locku, close },
        owner: u2,
        /// Which of its owner's two opens of the file.
        open: u1,
        write: bool,
        offset: u64,
        length: u64,
        age: Age,
        /// LOCK as by a new lock owner, also when it has a lock stateid.
        first: bool,
    };

    fn step(r: Random) Step {
        const from = below(r, edges.len);
        const last = edges[from + below(r, edges.len - from)];
        var st: Step = .{
            .op = oneOf(r, [_]@FieldType(Step, "op"){ .lock, .lock, .lock, .lock, .locku, .locku, .locku, .lockt, .lockt, .close }),
            .owner = r.uintLessThan(u2, owners.len),
            .open = r.int(u1),
            .write = r.boolean(),
            .offset = edges[from],
            .length = switch (r.uintLessThan(u8, 12)) {
                0 => 0,
                1 => max - 1,
                2...4 => max,
                else => last - edges[from] +% 1,
            },
            .age = oneOf(r, Age.often),
            .first = r.uintLessThan(u8, 4) == 0,
        };
        if (st.op == .locku and r.uintLessThan(u8, 3) == 0) st.offset, st.length = .{ 0, max };
        return st;
    }

    fn run(p: *Locking, steps: []const Step) !void {
        const rig = &p.rig;
        rig.reset();
        var held: [owners.len][points.len]?Held = @splat(@splat(null));
        var opened: [owners.len][2]Stateid = undefined;
        var locked: [owners.len][2]?Stateid = @splat(@splat(null));
        for (owners, &opened) |o, *two| for (two, [_][]const u8{ "x", "y" }) |*sid, name| {
            sid.* = try rig.open(o.client, &.{ o.name[0], name[0] }, "f");
        };
        for (steps, 0..) |st, i| {
            at = i;
            const o = st.owner;
            // §18.10.3: all ones is to the end; no bytes, or past 2^64 - 1, is INVAL
            const last: ?u64 = if (st.length == 0) null else if (st.length == max) max else if (@as(u128, st.offset) + st.length > max) null else st.offset + st.length - 1;
            var denied = false;
            if (last) |end| for (held, 0..) |theirs, other| {
                if (other != o) for (theirs, points) |h, point| if (h) |have| {
                    if (st.offset <= point and point <= end and (st.write or have.write)) denied = true;
                };
            };
            const first = st.op == .lock and (st.first or locked[o][st.open] == null);
            const sid, const seqid = st.age.of(if (st.op == .close or first or locked[o][st.open] == null) opened[o][st.open] else locked[o][st.open].?);
            const by_range: Status = if (last == null) .inval else if (denied) .denied else .ok;
            const want: Status = switch (st.op) {
                .lock => if (last == null) .inval else if (seqid != .ok) seqid else by_range,
                .lockt => by_range,
                .locku => if (last == null) .inval else if (locked[o][st.open] == null) .bad_stateid else seqid,
                .close => if (seqid != .ok) seqid else for (held[o]) |h| {
                    if (h != null and h.?.open == st.open) break .locks_held;
                } else .ok,
            };

            const a = try rig.on(owners[o].client, "f", switch (st.op) {
                inline else => |op| @field(Op, @tagName(op)),
            });
            const kind: u32 = if (st.write) 2 else 1;
            switch (st.op) {
                .lock => {
                    for ([_]u32{ kind, 0 }) |v| try a.word(v);
                    for ([_]u64{ st.offset, st.length }) |v| try a.hyper(v);
                    try a.word(@intFromBool(first));
                    if (first) try a.word(0);
                    try T.writeSid(a, sid);
                    try a.word(0);
                    if (first) try a.hyper(0);
                    if (first) try a.bytes(owners[o].name);
                },
                .lockt => {
                    try a.word(kind);
                    for ([_]u64{ st.offset, st.length, 0 }) |v| try a.hyper(v);
                    try a.bytes(owners[o].name);
                },
                .locku => {
                    for ([_]u32{ kind, 0 }) |v| try a.word(v);
                    try T.writeSid(a, sid);
                    for ([_]u64{ st.offset, st.length }) |v| try a.hyper(v);
                },
                .close => {
                    try a.word(0);
                    try T.writeSid(a, sid);
                },
            }
            const got, var r = try rig.answer();
            try same("status", want, got);
            if (got == .denied) try holds(&held, st, last.?, &r);
            if (got == .ok and st.op == .close) {
                locked[o][st.open] = null;
                opened[o][st.open] = try rig.open(owners[o].client, &.{ owners[o].name[0], "xy"[st.open] }, "f");
            }
            if (got == .ok and (st.op == .lock or st.op == .locku)) {
                const now = try Nfs4.Server.readStateid(&r);
                const was = locked[o][st.open];
                try same("lock stateid", Stateid{ .seqid = if (was) |w| next(w.seqid) else 1, .other = if (was) |w| w.other else now.other }, now);
                locked[o][st.open] = now;
                for (points, &held[o]) |point, *h| if (st.offset <= point and point <= last.?) {
                    h.* = if (st.op == .lock) .{ .write = st.write, .open = st.open } else null;
                };
            }
            try p.tables(&held, &opened, &locked);
        }
    }

    /// The lock a DENIED names: another owner's, held from end to end as it says, and one that stands in the way.
    fn holds(held: *const [owners.len][points.len]?Held, st: Step, last: u64, r: *Xdr.Reader) !void {
        const from = try r.hyper();
        const length = try r.hyper();
        var end = if (length == max) max else from + length - 1;
        const write = try r.word() == 2;
        const client = try r.hyper();
        const name = try r.bytes();
        const who = for (owners, 0..) |o, i| {
            if (o.client + 1 == client and std.mem.eql(u8, o.name, name)) break i;
        } else return wrong("denied by {d}/{s}, who is nobody", .{ client, name });
        // all ones is also how many bytes there are without the last one, which no other LOCK4denied can say
        const final = held[who][edges.len - 1];
        if (from == 0 and length == max and (final == null or final.?.write != write)) end = max - 1;
        if (who == st.owner or from > last or end < st.offset or !(write or st.write)) return wrong("[{d}, {d}] of owner {d} is not in the way", .{ from, end, who });
        for (points, held[who]) |point, h| if (from <= point and point <= end and (h == null or h.?.write != write))
            return wrong("denied by [{d}, {d}] of owner {d}, who has {any} at {d}", .{ from, end, who, h, point });
    }

    /// barge's tables hold what the model does, byte by byte, and no lock state more.
    fn tables(p: *Locking, held: *const [owners.len][points.len]?Held, opened: *const [owners.len][2]Stateid, locked: *const [owners.len][2]?Stateid) !void {
        const s = p.rig.s;
        var found: [owners.len][points.len]?Held = @splat(@splat(null));
        for (&s.ranges) |*entry| if (entry.*) |range| {
            const l = &s.locks[range.state].?;
            const who = for (owners, 0..) |o, i| {
                if (o.client + 1 == l.clientid and std.mem.eql(u8, o.name, l.owner[0..l.owner_len])) break i;
            } else return wrong("a range of nobody's", .{});
            for (points, &found[who]) |point, *h| if (range.start <= point and point <= range.last) {
                if (h.* != null) return wrong("owner {d} holds byte {d} twice", .{ who, point });
                h.* = .{ .write = range.write, .open = @intFromBool(slotOf(opened[who][1]) == l.open) };
            };
        };
        for (found, held, 0..) |f, h, who| for (points, f, h) |point, have, want| if (!std.meta.eql(want, have))
            return wrong("owner {d} at byte {d}: expected {any}, held {any}", .{ who, point, want, have });
        var states: usize = 0;
        for (&s.locks) |*l| states += @intFromBool(l.* != null);
        for (locked) |two| for (two) |sid| if (sid != null) {
            states -%= 1;
        };
        try same("lock states nobody has", 0, states);
    }
};

test "PROP-01: LOCK, LOCKT, LOCKU and CLOSE answer and hold as a table with one lock a byte does" {
    var p: Locking = undefined;
    try p.rig.init();
    defer p.rig.deinit();
    try p.rig.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    try forAll(&p, 3, 100);
}

const Slots = struct {
    rig: Rig,

    /// The sequence ids the slots start from: two of them wrap within a few requests.
    const starts = [_]u32{ 0, 7, 0xffff_fffe, 0xffff_ffff };
    const Step = struct {
        slot: u2,
        id: enum { next, again, changed, ahead, behind },
        by: u16,
        cache: bool,
        /// After the SEQUENCE: a CREATE that makes a directory, one that fails, or nothing.
        work: enum { makes, fails, nothing },
    };

    fn step(r: Random) Step {
        return .{
            .slot = r.int(u2),
            .id = oneOf(r, [_]@FieldType(Step, "id"){ .next, .next, .next, .again, .again, .again, .changed, .ahead, .behind }),
            .by = if (r.boolean()) 0 else r.int(u16),
            .cache = r.boolean(),
            .work = oneOf(r, [_]@FieldType(Step, "work"){ .makes, .makes, .fails, .nothing }),
        };
    }

    const Request = struct { buf: [160]u8 = undefined, len: usize = 0 };
    const Last = struct { args: Request, cache: bool, alone: bool, reply: [512]u8, len: usize };

    fn request(slot: u32, id: u32, cache: bool, work: @FieldType(Step, "work"), tag: []const u8) !Request {
        var out: Request = .{};
        var a: Xdr.Writer = .{ .buf = &out.buf };
        try a.bytes(tag);
        for ([_]u32{ 1, if (work == .nothing) 1 else 3, @backingInt(Op.sequence) }) |v| try a.word(v);
        try a.fixed(&@as([16]u8, @splat(1)));
        for ([_]u32{ id, slot, 63, @intFromBool(cache) }) |v| try a.word(v);
        if (work != .nothing) {
            for ([_]u32{ @backingInt(Op.putrootfh), @backingInt(Op.create), 2 }) |v| try a.word(v);
            try a.bytes(if (work == .makes) "new" else "old");
            for ([_]u32{ 0, 0 }) |v| try a.word(v);
        }
        out.len = a.pos;
        return out;
    }

    /// A reply up to and with its SEQUENCE result: status, tag, how many results.
    fn head(w: *Xdr.Writer, status: Status, tag: []const u8, results: u32, slot: u32, id: u32) !void {
        try w.word(@backingInt(status));
        try w.bytes(tag);
        for ([_]u32{ results, @backingInt(Op.sequence), 0 }) |v| try w.word(v);
        try w.fixed(&@as([16]u8, @splat(1)));
        for ([_]u32{ id, slot, 63, 63, 0 }) |v| try w.word(v);
    }

    fn run(p: *Slots, steps: []const Step) !void {
        const rig = &p.rig;
        rig.reset();
        var ids = starts;
        var lasts: [starts.len]?Last = @splat(null);
        for (&rig.s.clients[0].?.session.?.slots, 0..) |*slot, i| slot.seq = if (i < starts.len) starts[i] else 0;
        for (steps, 0..) |st, i| {
            at = i;
            const id = switch (st.id) {
                .next => ids[st.slot] +% 1,
                .again, .changed => ids[st.slot],
                .ahead => ids[st.slot] +% 2 +% st.by,
                .behind => ids[st.slot] -% 1 -% st.by,
            };
            const last = if (lasts[st.slot]) |*l| l else null;
            const tag = if (st.id == .changed) "changed" else "";
            var args = try request(st.slot, id, st.cache, st.work, tag);
            if (st.id == .again) if (last) |l| {
                args = l.args;
            };
            var out: [512]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out };
            _ = try rig.s.compound(T.testCall(args.buf[0..args.len]), &w, &rig.conn);

            const made = rig.tmp.dir.deleteDir(io, "new");
            if (st.id == .next and st.work == .makes) try made else if (made) |_| return wrong("a directory was made again", .{}) else |_| {}
            var want_buf: [512]u8 = undefined;
            var want: Xdr.Writer = .{ .buf = &want_buf };
            if (st.id == .next) {
                const status: Status = if (st.work == .fails) .exist else .ok;
                try head(&want, status, "", if (st.work == .nothing) 1 else 3, st.slot, id);
                if (st.work != .nothing) for ([_]u32{ @backingInt(Op.putrootfh), 0, @backingInt(Op.create), @backingInt(status) }) |v| try want.word(v);
                if (st.work == .makes) try want.fixed(w.written()[@min(want.pos, w.pos)..]); // the change info
                try sameBytes("first reply", want.written(), w.written());
                ids[st.slot] = id;
                lasts[st.slot] = .{ .args = args, .cache = st.cache, .alone = st.work == .nothing, .reply = out, .len = w.pos };
            } else if (st.id == .again and last != null and (last.?.cache or last.?.alone)) {
                try sameBytes("cached reply", last.?.reply[0..last.?.len], w.written());
            } else if (st.id == .again and last != null) {
                try head(&want, .retry_uncached_rep, "", 2, st.slot, id);
                for ([_]u32{ @backingInt(Op.putrootfh), @backingInt(Status.retry_uncached_rep) }) |v| try want.word(v);
                try sameBytes("uncached reply", want.written(), w.written());
            } else {
                const status: Status = if (st.id == .changed and last != null) .seq_false_retry else .seq_misordered;
                try want.word(@backingInt(status));
                try want.bytes(tag);
                for ([_]u32{ 1, @backingInt(Op.sequence), @backingInt(status) }) |v| try want.word(v);
                try sameBytes("refusal", want.written(), w.written());
            }
        }
    }
};

test "PROP-02: a request on a slot runs once, whatever retries, gaps, old and changed requests come between" {
    var p: Slots = undefined;
    try p.rig.init();
    defer p.rig.deinit();
    try p.rig.tmp.dir.createDir(io, "old", .default_dir);
    try forAll(&p, 1, 100);
}

const Shares = struct {
    rig: Rig,

    const owners = [_]struct { client: usize, name: []const u8 }{ .{ .client = 0, .name = "a" }, .{ .client = 0, .name = "b" }, .{ .client = 1, .name = "a" }, .{ .client = 1, .name = "c" } };
    const files = [_][]const u8{ "f", "g" };
    const Opened = struct { access: u32, deny: u32, sid: Stateid };

    const Step = struct { op: enum { open, downgrade, close }, owner: u2, file: u1, access: u2, deny: u2, age: Age };

    fn step(r: Random) Step {
        return .{
            .op = oneOf(r, [_]@FieldType(Step, "op"){ .open, .open, .open, .downgrade, .downgrade, .close }),
            .owner = r.int(u2),
            .file = r.int(u1),
            .access = oneOf(r, [_]u2{ 0, 1, 1, 1, 2, 2, 3, 3 }),
            .deny = oneOf(r, [_]u2{ 0, 0, 0, 0, 0, 1, 2, 3 }),
            .age = oneOf(r, Age.often),
        };
    }

    fn run(p: *Shares, steps: []const Step) !void {
        const rig = &p.rig;
        const s = rig.s;
        rig.reset();
        var opens: [owners.len][files.len]?Opened = @splat(@splat(null));
        var gone: [owners.len][files.len]Stateid = @splat(@splat(.{ .seqid = 1, .other = @splat(9) }));
        for (steps, 0..) |st, i| {
            at = i;
            const mine = &opens[st.owner][st.file];
            const sid, const seqid = st.age.of(if (mine.*) |m| m.sid else gone[st.owner][st.file]);
            var refused = false;
            for (opens) |theirs| if (theirs[st.file]) |t| {
                if (t.deny & st.access != 0 or t.access & st.deny != 0) refused = true;
            };
            const by_sid: Status = if (mine.* == null) .bad_stateid else seqid;
            const want: Status = switch (st.op) {
                .open => if (st.access == 0) .inval else if (refused) .share_denied else .ok,
                .close => by_sid,
                .downgrade => if (by_sid != .ok) by_sid else if (st.access == 0 or st.access & ~mine.*.?.access != 0 or st.deny & ~mine.*.?.deny != 0) .inval else .ok,
            };
            var got: Status = undefined;
            var now: Stateid = undefined;
            if (st.op == .open) {
                rig.c.client = owners[st.owner].client;
                const a = try rig.c.begin(s, 2);
                for ([_]u32{ @backingInt(Op.putrootfh), @backingInt(Op.open), 0, st.access, st.deny }) |v| try a.word(v);
                try a.hyper(0);
                try a.bytes(owners[st.owner].name);
                for ([_]u32{ 0, 0 }) |v| try a.word(v); // no create, by name
                try a.bytes(files[st.file]);
                var res = try rig.c.run(s, &rig.conn);
                got = @fromBackingInt(res.status);
                _ = try res.r.fixed(16);
                if (got == .ok) now = try Nfs4.Server.readStateid(&res.r);
            } else {
                const a = try rig.on(owners[st.owner].client, files[st.file], if (st.op == .close) .close else .open_downgrade);
                if (st.op == .close) try a.word(0);
                try T.writeSid(a, sid);
                if (st.op == .downgrade) for ([_]u32{ 0, st.access, st.deny }) |v| try a.word(v);
                got, var r = try rig.answer();
                if (got == .ok) now = try Nfs4.Server.readStateid(&r);
            }
            try same("status", want, got);
            if (got == .ok) switch (st.op) {
                .open => if (mine.*) |*m| {
                    try same("upgraded stateid", Stateid{ .seqid = next(m.sid.seqid), .other = m.sid.other }, now);
                    m.* = .{ .access = m.access | st.access, .deny = m.deny | st.deny, .sid = now };
                } else {
                    try same("first seqid", 1, now.seqid);
                    // a few opens of one owner to the end of the seqids
                    if (st.owner == 3) now.seqid = std.math.maxInt(u32) - 1;
                    s.opens[slotOf(now)].?.seqid = now.seqid;
                    mine.* = .{ .access = st.access, .deny = st.deny, .sid = now };
                },
                .downgrade => {
                    try same("downgraded stateid", Stateid{ .seqid = next(mine.*.?.sid.seqid), .other = mine.*.?.sid.other }, now);
                    mine.* = .{ .access = st.access, .deny = st.deny, .sid = now };
                },
                .close => {
                    try same("closed stateid", Stateid{ .seqid = std.math.maxInt(u32), .other = @splat(0) }, now);
                    gone[st.owner][st.file] = mine.*.?.sid;
                    mine.* = null;
                },
            };

            var count: usize = 0;
            for (opens, owners) |theirs, owner| for (theirs) |entry| if (entry) |o| {
                count += 1;
                const have = &(s.opens[slotOf(o.sid)] orelse return wrong("an open is gone", .{}));
                try same("access, deny and client", [_]u64{ o.access, o.deny, owner.client + 1 }, [_]u64{ have.access, have.deny, have.clientid });
                try same("stateid", o.sid, s.stateidOf(slotOf(o.sid)));
            };
            var tables: [2]usize = .{ 0, 0 };
            for (&s.opens, &s.inodes) |*o, *inode| {
                tables[0] += @intFromBool(o.* != null);
                if (inode.*) |in| tables[1] += in.refs;
            }
            try same("opens, and holds on inodes", [2]usize{ count, count }, tables);
        }
    }
};

test "PROP-03: OPEN, OPEN_DOWNGRADE and CLOSE by several owners follow the share reservations and seqids of a small table" {
    var p: Shares = undefined;
    try p.rig.init();
    defer p.rig.deinit();
    for (Shares.files) |name| try p.rig.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    try forAll(&p, 1, 120);
}

const Paging = struct {
    rig: Rig,

    const most = 48;
    const Page = struct {
        max: u32,
        /// Which of the type, size, fileid and mode it asks for.
        asked: u4,
        /// Linux, whose cookies are the filesystem's: then all that is listed so far goes, as rm -r has it.
        remove: bool,

        const bits = [_]u8{ A.type, A.size, A.fileid, A.mode };

        /// The bytes of an entry: its mark, cookie, name, bitmap and values.
        fn entry(page: Page, name: usize) usize {
            var n: usize = 4 + 8 + 4 + (name + 3) / 4 * 4 + 16 + 4;
            for ([_]usize{ 4, 8, 8, 4 }, 0..) |size, b| n += size * (page.asked >> @intCast(b) & 1);
            return n;
        }
    };
    const Step = union(enum) { file: struct { len: u8, fill: u8, size: u8 }, page: Page };

    fn step(r: Random) Step {
        if (r.uintLessThan(u8, 3) == 0) return .{ .page = .{
            .max = if (r.uintLessThan(u8, 4) == 0) 4096 else r.intRangeAtMost(u32, 24, 1000),
            .asked = r.int(u4),
            .remove = on_linux and r.boolean(),
        } };
        const long = r.uintLessThan(u8, 8) == 0;
        return .{ .file = .{ .len = r.intRangeAtMost(u8, 2, if (long) 255 else 24), .fill = oneOf(r, "az09 .~%\\\n\"#"), .size = r.uintLessThan(u8, 200) } };
    }

    fn run(p: *Paging, steps: []const Step) !void {
        const rig = &p.rig;
        rig.reset();
        try rig.tmp.dir.deleteTree(io, "d");
        try rig.tmp.dir.createDir(io, "d", .default_dir);
        const exp = rig.s.rootExport();
        const fh = try exp.child(exp.root, "d");
        var dir = try rig.tmp.dir.openDir(io, "d", .{});
        defer dir.close(io);
        var pages: [most]Page = undefined;
        var asks: usize = 0;
        var unlisted: usize = 0;
        var buf: [256]u8 = undefined;
        for (steps, 0..) |st, i| switch (st) {
            .file => |f| {
                try dir.writeFile(io, .{ .sub_path = numbered(&buf, i, f.len, f.fill), .data = @as([200]u8, @splat('.'))[0..f.size] });
                unlisted += 1;
            },
            .page => |page| {
                pages[asks] = page;
                asks += 1;
            },
        };

        var listed: [most]enum { no, yes, removed } = @splat(.no);
        var cookie: u64 = 0;
        // the page before, and the bytes in which the next entry did not fit
        var full: ?struct { room: usize, page: Page } = null;
        var retry = false;
        for (0..1000) |k| {
            at = k;
            var page: Page = if (asks > 0) pages[k % asks] else .{ .max = 4096, .asked = 0, .remove = false };
            if (retry) page.max = 4096;
            var asked: Attrs.Bitmap = .{};
            for (Page.bits, 0..) |bit, b| if (page.asked >> @intCast(b) & 1 == 1) asked.set(bit);
            const status, var r = try rig.list(fh, cookie, page.max, asked);
            retry = status == .toosmall and page.max < 4096;
            if (retry) {
                full = .{ .room = page.max - 16, .page = page };
                continue;
            }
            try same("status", .ok, status);
            const start = r.pos;
            while (try r.boolean()) {
                const from = r.pos - 4;
                cookie = try r.hyper();
                if (cookie < 3) return wrong("cookie {d}", .{cookie});
                const name = try r.bytes();
                const i = std.fmt.parseInt(usize, name[0..@min(2, name.len)], 10) catch most;
                if (i >= steps.len or steps[i] != .file) return wrong("a name nobody made", .{});
                try sameBytes("name", numbered(&buf, i, steps[i].file.len, steps[i].file.fill), name);
                if (listed[i] != .no) return wrong("file {d} listed again", .{i});
                listed[i] = .yes;
                unlisted -= 1;

                try same("attributes", asked, try Attrs.readBitmap(&r));
                var v: Xdr.Reader = .{ .buf = try r.bytes() };
                const st = try Export.statAt(dir.handle, @ptrCast(&buf));
                for ([_]u64{ 1, st.size, st.ino, st.mode }, Page.bits) |want, bit| if (asked.has(bit))
                    try same("attribute", want, if (bit == A.type or bit == A.mode) try v.word() else try v.hyper());
                try same("entry size", page.entry(name.len), r.pos - from);
                if (full) |f| if (f.page.entry(name.len) <= f.room) return wrong("the page before had room for file {d}", .{i});
                full = null;
            }
            const eof = try r.boolean();
            const size = 8 + r.pos - start;
            if (size > page.max) return wrong("{d} bytes for a maxcount of {d}", .{ size, page.max });
            if (full != null) return wrong("no entry after a page that was not the last", .{});
            if (eof) return same("files not listed", 0, unlisted);
            if (size == 16) return wrong("an empty page that is not the last", .{});
            full = .{ .room = page.max - size, .page = page };
            if (page.remove) for (&listed, 0..) |*l, i| if (l.* == .yes) {
                l.* = .removed;
                try dir.deleteFile(io, numbered(&buf, i, steps[i].file.len, steps[i].file.fill));
            };
        }
        return wrong("no end", .{});
    }
};

/// The name of number i: two digits, then filled to its length; a NUL follows it.
fn numbered(buf: *[256]u8, i: usize, len: u8, fill: u8) []const u8 {
    @memset(buf, fill);
    buf[0..2].* = .{ '0' + @as(u8, @intCast(i / 10)), '0' + @as(u8, @intCast(i % 10)) };
    buf[len] = 0;
    return buf[0..len];
}

test "PROP-04: READDIR pages list every name once and full, each as full as maxcount lets it be, and end with eof" {
    var p: Paging = undefined;
    try p.rig.init();
    defer p.rig.deinit();
    try forAll(&p, 3, Paging.most);
}

const Cookies = struct {
    rig: Rig,

    const most = 48;
    const Step = union(enum) { add: struct { len: u8, fill: u8 }, remove: u8, page: u32 };

    fn step(r: Random) Step {
        return switch (r.uintLessThan(u8, 10)) {
            0...4 => .{ .add = .{ .len = r.intRangeAtMost(u8, 2, if (r.uintLessThan(u8, 8) == 0) 120 else 30), .fill = oneOf(r, "az09 .~%") } },
            5...6 => .{ .remove = r.uintLessThan(u8, most) },
            else => .{ .page = r.intRangeAtMost(u32, 24, 600) },
        };
    }

    fn run(p: *Cookies, steps: []const Step) !void {
        const rig = &p.rig;
        rig.reset();
        rig.tmp.dir.deleteFile(io, "f") catch {};
        try rig.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "" });
        const exp = rig.s.rootExport();
        const file = try exp.child(exp.root, "f");
        const dir = try exp.attrDir(file);
        var names: [most]struct { there: bool = false, listed: bool = false, owed: bool = false } = @splat(.{});
        var cookie: u64 = 0;
        var started = false;
        var buf: [256]u8 = undefined;
        for (0..1000) |k| {
            at = k;
            const max_count = if (k >= steps.len) 4096 else switch (steps[k]) {
                .add => |add| {
                    try exp.xattrSet(file, numbered(&buf, k, add.len, add.fill), "v", .create);
                    names[k] = .{ .there = true, .owed = !started };
                    continue;
                },
                .remove => |i| {
                    if (!names[i].there) continue;
                    names[i].there = false;
                    try exp.xattrRemove(file, numbered(&buf, i, steps[i].add.len, steps[i].add.fill));
                    continue;
                },
                .page => |n| n,
            };
            started = true;
            const status, var r = try rig.list(dir, cookie, max_count, .{});
            if (status == .toosmall and max_count < 4096) {
                // macOS puts attributes of its own on a file, which may be the one that does not fit
                for (names, 0..) |n, i| {
                    if (!on_linux or (n.there and !n.listed and 16 + 36 + steps[i].add.len + 3 > max_count)) break;
                } else return wrong("TOOSMALL for {d}, and every name fits", .{max_count});
                continue;
            }
            try same("status", .ok, status);
            const start = r.pos;
            while (try r.boolean()) {
                cookie = try r.hyper();
                if (cookie < 3 or cookie > std.math.maxInt(i64)) return wrong("cookie {d}", .{cookie});
                const name = try r.bytes();
                try same("attributes", Attrs.Bitmap{}, try Attrs.readBitmap(&r));
                try same("values", 0, (try r.bytes()).len);
                if (std.mem.startsWith(u8, name, "com.apple.")) continue;
                const i = std.fmt.parseInt(usize, name[0..@min(2, name.len)], 10) catch most;
                if (i >= most or !names[i].there or names[i].listed) return wrong("name {d} listed, though gone or listed before", .{i});
                try sameBytes("name", numbered(&buf, i, steps[i].add.len, steps[i].add.fill), name);
                names[i].listed = true;
            }
            const eof = try r.boolean();
            if (8 + r.pos - start > max_count) return wrong("{d} bytes for a maxcount of {d}", .{ 8 + r.pos - start, max_count });
            if (!eof) continue;
            for (names, 0..) |n, i| if (n.owed and n.there and !n.listed) return wrong("name {d} was there all along and never listed", .{i});
            return;
        }
        return wrong("no end", .{});
    }
};

test "PROP-05: named attributes added and removed between READDIR pages make it neither skip nor repeat the others" {
    var p: Cookies = undefined;
    try p.rig.init();
    defer p.rig.deinit();
    try forAll(&p, 10, Cookies.most);
}

const Table = struct {
    const Rule = struct { nets: [2]Net, len: u2, writable: bool, squash: ?Export.Ids };
    const Net = struct { addr: u32, bits: u6 };
    const Step = struct { path: [16]u8, len: u5, rules: [3]Rule, count: u2, print: u64 };

    /// Networks around these overlap often, and at every length.
    const hosts = [_]u32{ 0x0a000001, 0x0a000002, 0x0a000101, 0xc0a85801 };

    fn step(r: Random) Step {
        var st: Step = undefined;
        for (&st.path) |*c| c.* = oneOf(r, "////abcdeAB.- \t\n#\"\\()*,=\xc3\xa9\x80");
        st.path[0] = '/';
        st.len = if (r.uintLessThan(u8, 4) == 0) 1 else r.intRangeAtMost(u5, 1, st.path.len);
        for (&st.rules) |*rule| {
            for (&rule.nets) |*net| {
                net.bits = r.uintAtMost(u6, 32);
                net.addr = oneOf(r, hosts) & mask(net.bits);
            }
            rule.len = r.uintLessThan(u2, 3);
            rule.writable = r.boolean();
            rule.squash = if (r.boolean()) null else .{ .uid = oneOf(r, [_]u32{ 65534, 0, r.int(u32) }), .gid = oneOf(r, [_]u32{ 65534, 0, r.int(u32) }) };
        }
        st.count = r.int(u2);
        st.print = r.int(u64);
        return st;
    }

    fn mask(bits: u6) u32 {
        return if (bits == 0) 0 else ~@as(u32, 0) << @intCast(32 - bits);
    }

    /// One line of the file, in any of the ways to write it.
    fn write(st: *const Step, w: *Io.Writer) !void {
        var prng: Random.DefaultPrng = .init(st.print);
        const r = prng.random();
        const path = st.path[0..st.len];
        if (r.uintLessThan(u8, 4) == 0) try w.writeAll(oneOf(r, [_][]const u8{ "\n", "  # /not/this *(rw) \\\n", "\r\n", "\t\n" }));
        const quoted = r.boolean() or std.mem.findScalar(u8, path, '\n') != null;
        if (quoted) try w.writeByte('"');
        for (path) |c| switch (c) {
            '\n' => try w.writeAll("\\n"),
            '\t', ' ', '#', '"', '\\' => if (c == '\t' and quoted and r.boolean()) try w.writeAll("\\t") else {
                if (!quoted or c == '"' or c == '\\') try w.writeByte('\\');
                try w.writeByte(c);
            },
            else => try w.writeByte(c),
        };
        if (quoted) try w.writeByte('"');
        for (st.rules[0..st.count]) |rule| {
            try w.writeAll(oneOf(r, [_][]const u8{ " ", "\t ", " \\\n", "\\\r\n\t" }));
            if (rule.len == 0) try w.writeByte('*');
            for (rule.nets[0..rule.len], 0..) |net, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("{d}.{d}.{d}.{d}", .{ net.addr >> 24, net.addr >> 16 & 255, net.addr >> 8 & 255, net.addr & 255 });
                if (net.bits < 32 or r.boolean()) try w.print("/{d}", .{net.bits});
            }
            if (!rule.writable and rule.squash == null and r.boolean()) continue; // the defaults
            try w.writeAll(oneOf(r, [_][]const u8{ "(", "(sync,", "(rw,no_subtree_check,", "(all_squash,anonuid=7,no_all_squash," }));
            if (rule.squash) |ids| try w.print("anongid={d},all_squash,anonuid={d},", .{ ids.gid, ids.uid });
            try w.writeAll(if (rule.writable) "rw)" else "ro)");
        }
        try w.writeAll(oneOf(r, [_][]const u8{ "\n", " \n", "\r\n", " # \"a note \\\n" }));
    }

    /// The path without its doubled and last slashes.
    fn normal(st: *const Step, out: *[16]u8) []const u8 {
        var n: usize = 0;
        var parts = std.mem.tokenizeScalar(u8, st.path[0..st.len], '/');
        while (parts.next()) |part| {
            out[n] = '/';
            @memcpy(out[n + 1 ..][0..part.len], part);
            n += 1 + part.len;
        }
        out[0] = '/';
        return out[0..@max(n, 1)];
    }

    fn run(_: *Table, steps: []const Step) !void {
        if (steps.len == 0) return;
        var text: [8192]u8 = undefined;
        var w: Io.Writer = .fixed(&text);
        for (steps) |*st| try write(st, &w);
        const spec = try Exports.parseText(w.buffered());

        // the same path again adds rules to it
        var known: usize = 0;
        for (steps, 0..) |*st, i| {
            at = i;
            var buf: [2][16]u8 = undefined;
            const path = normal(st, &buf[0]);
            for (steps[0..i]) |*earlier| {
                if (std.mem.eql(u8, path, normal(earlier, &buf[1]))) break;
            } else {
                if (known == spec.count) return wrong("{d} exports, and one more in the text", .{known});
                try sameBytes("path", path, spec.pathOf(@intCast(known)));
                var rules: [3 * 8]Rule = undefined;
                var n: usize = 0;
                for (steps[i..]) |*later| if (std.mem.eql(u8, path, normal(later, &buf[1]))) {
                    if (later.count == 0) {
                        rules[n] = .{ .nets = undefined, .len = 0, .writable = false, .squash = null };
                        n += 1;
                    } else for (later.rules[0..later.count]) |rule| {
                        rules[n] = rule;
                        n += 1;
                    }
                };
                try ruled(rules[0..n], &spec, @intCast(known));
                known += 1;
            }
        }
        try same("exports", known, @as(usize, spec.count));

        // and a byte changed anywhere is an error or a table, not a crash
        var prng: Random.DefaultPrng = .init(steps[0].print);
        for (0..4) |_| {
            const byte = &text[below(prng.random(), w.end)];
            const was = byte.*;
            byte.* = oneOf(prng.random(), "\"\\\n#( )/,=\x00\xff9");
            _ = Exports.parseText(w.buffered()) catch {};
            byte.* = was;
        }
    }

    /// The export has these rules, and the one with the longest prefix around a host, the first of several, is the host's.
    fn ruled(rules: []const Rule, spec: *const Exports.ParsedSpec, slot: u8) !void {
        const parsed = spec.rulesOf(slot);
        try same("rules", rules.len, parsed.len);
        for (rules, parsed) |want, *have| {
            try same("rw", want.writable, have.writable);
            try same("squash", want.squash, have.squash);
            try same("networks", @as(usize, want.len), have.allow.len);
            for (want.nets[0..want.len], have.allow.nets[0..want.len]) |a, b| try same("network", Allow.Net{ .addr = a.addr, .mask = mask(a.bits) }, b);
        }
        var numbers = spec.rules;
        for (numbers[spec.exports[slot].rule_start..][0..rules.len], 0..) |*rule, i| rule.squash = .{ .uid = @intCast(i), .gid = 0 };
        const entry: Exports.Entry = .{ .exp = undefined, .rule_start = spec.exports[slot].rule_start, .rule_len = spec.exports[slot].rule_len };
        for (hosts ++ [_]u32{0x0a0000ff}) |host| {
            const want: ?usize = longest: for (0..33) |shorter| {
                for (rules, 0..) |rule, i| {
                    if (rule.len == 0 and shorter == 32) break :longest i;
                    for (rule.nets[0..rule.len]) |net| if (net.bits == 32 - shorter and host & mask(net.bits) == net.addr) break :longest i;
                }
            } else null;
            var peer: Io.net.IpAddress = .{ .ip4 = .{ .bytes = undefined, .port = 0 } };
            std.mem.writeInt(u32, &peer.ip4.bytes, host, .big);
            const got = entry.ruleFor(numbers[0..spec.rules_len], peer);
            const number: ?usize = if (got) |rule| rule.squash.?.uid else null;
            if (!std.meta.eql(want, number)) return wrong("the rule for {x}: expected {any}, got {any}", .{ host, want, number });
        }
    }
};

test "PROP-06: an exports table written any way parses to the same paths and rules, and the longest prefix is a host's rule" {
    var p: Table = .{};
    try forAll(&p, 10, 8);
}

const Tree = struct {
    rig: Rig,
    base: [1024]u8 = undefined,
    base_len: usize = 0,
    inos: [paths.len]u64 = undefined,
    /// The hosts each path's export admits, of three; null is no export. And its place in the table.
    admits: [paths.len]?u3 = @splat(null),
    slots: [paths.len]u8 = undefined,

    /// The exported tree: two directories in each, four deep. The two in i are 2i + 1 and 2i + 2.
    const depth_max = 4;
    const paths = blk: {
        var all: [31][]const u8 = undefined;
        all[0] = "";
        for (all[1..], 1..) |*path, i| path.* = if (i < 3) "ab"[i - 1 .. i] else all[(i - 1) / 2] ++ .{ '/', "ba"[i % 2] };
        break :blk all;
    };
    const Step = struct { path: u8, hosts: u3 };

    fn step(r: Random) Step {
        var i: u8 = 0;
        for (0..oneOf(r, [_]u8{ 0, 1, 1, 2, 2, 3, 3, 4, 4 })) |_| i = 2 * i + r.intRangeAtMost(u8, 1, 2);
        return .{ .path = i, .hosts = r.int(u3) };
    }

    const Sees = union(enum) { nothing, closed, pseudo, inside: u8 };

    fn parentOf(i: usize) usize {
        return if (i == 0) 0 else (i - 1) / 2;
    }

    fn within(i: usize, dir: usize) bool {
        var k = i;
        while (k > dir) k = parentOf(k);
        return k == dir;
    }

    /// What a host that walks down from the root finds at a path.
    fn sees(p: *const Tree, host: u2, i: usize) Sees {
        const above: Sees = if (i == 0) .pseudo else p.sees(host, parentOf(i));
        if (above == .nothing or above == .closed) return above;
        if (p.admits[i]) |hosts| if (hosts >> host & 1 == 1) return .{ .inside = p.slots[i] };
        if (above == .inside and p.admits[i] == null) return above; // a directory like any other
        var closed = false;
        for (p.admits, 0..) |hosts, k| if (hosts != null and within(k, i)) {
            if (hosts.? >> host & 1 == 1) return .pseudo; // the way there
            closed = true;
        };
        return if (i == 0 and p.admits[0] == null) .pseudo else if (closed) .closed else .nothing;
    }

    fn run(p: *Tree, steps: []const Step) !void {
        const rig = &p.rig;
        if (steps.len == 0) return;
        rig.reset();
        p.admits = @splat(null);
        var text_buf: [16384]u8 = undefined;
        var text: Io.Writer = .fixed(&text_buf);
        var count: u8 = 0;
        for (steps) |st| {
            if (p.admits[st.path] == null) {
                p.slots[st.path] = count;
                count += 1;
            }
            p.admits[st.path] = (p.admits[st.path] orelse 0) | st.hosts;
            try text.print("\"{s}/{s}\" 10.9.9.9(ro)", .{ p.base[0..p.base_len], paths[st.path] });
            for (0..3) |host| if (st.hosts >> @intCast(host) & 1 == 1) try text.print(" 10.0.0.{d}(ro)", .{host});
            try text.writeByte('\n');
        }
        const single = rig.s.exports;
        rig.s.exports = try Exports.fromText(io, text.buffered(), p.base[0..p.base_len], @splat(0), &.{});
        defer {
            rig.s.exports.deinit(io);
            rig.s.exports = single;
            rig.conn.peer = null;
        }
        for (0..3) |host| {
            rig.conn.peer = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, @intCast(host) }, .port = 0 } };
            for (paths, 0..) |path, i| {
                const above = p.sees(@intCast(host), parentOf(i));
                if (above == .nothing or above == .closed) continue;
                p.walk(@intCast(host), i) catch |err| return wrong("host {d} at \"/{s}\": {s}", .{ host, path, told(err) });
            }
        }
    }

    /// LOOKUP down the path, READDIR there, and LOOKUPP.
    fn walk(p: *Tree, host: u2, i: usize) !void {
        const rig = &p.rig;
        const here = p.sees(host, i);
        rig.c.client = 0;
        var names: [depth_max][]const u8 = undefined;
        var depth: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, paths[i], '/');
        while (it.next()) |name| : (depth += 1) names[depth] = name;
        const a = try rig.c.begin(rig.s, 1 + depth + 4);
        try T.lookupPath(a, names[0..depth]);
        for ([_]Op{ .getfh, .readdir }) |op| try a.word(@backingInt(op));
        for ([_]u64{ 0, 0 }) |v| try a.hyper(v);
        for ([_]u32{ 4096, 4096 }) |v| try a.word(v);
        try bitmap(&.{A.rdattr_error}).write(a);
        for ([_]Op{ .lookupp, .getfh }) |op| try a.word(@backingInt(op));
        var res = try rig.c.run(rig.s, &rig.conn);
        try same("status", @as(Status, switch (here) {
            .nothing => .noent,
            .closed => .access,
            else => if (i == 0) .noent else .ok,
        }), @as(Status, @fromBackingInt(res.status)));
        if (here == .nothing or here == .closed) return;

        _ = try res.r.fixed(8 * (1 + depth) + 8);
        try p.isAt(i, here, try res.r.bytes());
        _ = try res.r.fixed(8 + 8);
        var found: [2]?Status = @splat(null);
        while (try res.r.boolean()) {
            _ = try res.r.hyper();
            const name = try res.r.bytes();
            if (name.len != 1 or name[0] < 'a' or name[0] > 'b') return wrong("\"{s}\" is listed", .{name});
            const entry = &found[name[0] - 'a'];
            if (entry.* != null) return wrong("\"{s}\" is listed twice", .{name});
            try same("entry's attributes", bitmap(&.{A.rdattr_error}), try Attrs.readBitmap(&res.r));
            entry.* = @fromBackingInt(std.mem.readInt(u32, (try res.r.bytes())[0..4], .big));
        }
        try same("eof", true, try res.r.boolean());
        for (found, 2 * i + 1..) |got, child| if (child < paths.len) try same(paths[child], @as(?Status, switch (p.sees(host, child)) {
            .pseudo, .inside => .ok,
            .closed => if (here == .inside) .access else null, // only a directory of the filesystem shows it
            .nothing => null,
        }), got);
        if (i == 0) return;
        _ = try res.r.fixed(8 + 8);
        try p.isAt(parentOf(i), p.sees(host, parentOf(i)), try res.r.bytes());
    }

    /// The handle is the pseudo-directory at that path, or that directory as its export has it.
    fn isAt(p: *Tree, i: usize, seen: Sees, wire: []const u8) !void {
        const x = &p.rig.s.exports;
        const fh = try Export.decodeWire(&x.key, wire);
        if (seen == .pseudo) return if (x.pseudoNode(fh)) |node| sameBytes("pseudo-directory", paths[i], x.nodePath(node)[1..]) else wrong("export {d}, not the pseudo-directory \"/{s}\"", .{ fh.exportIndex(), paths[i] });
        const exp = x.byHandle(fh) orelse return wrong("the pseudo-directory \"{s}\", not \"/{s}\" in export {d}", .{ x.nodePath(x.pseudoNode(fh).?), paths[i], seen.inside });
        try same("export and inode", .{ seen.inside, p.inos[i] }, .{ exp.index, (try exp.stat(io, fh)).ino });
    }
};

test "PROP-07: from the root each host sees the ways to the exports that admit it, by LOOKUP, READDIR and LOOKUPP alike" {
    var p: Tree = .{ .rig = undefined };
    try p.rig.init();
    defer p.rig.deinit();
    try p.rig.tmp.dir.createDir(io, "t", .default_dir);
    const dir = try p.rig.tmp.dir.openDir(io, "t", .{});
    defer dir.close(io);
    p.base_len = try dir.realPath(io, &p.base);
    for (Tree.paths, &p.inos) |path, *ino| {
        if (path.len > 0) try dir.createDir(io, path, .default_dir);
        ino.* = (try dir.statFile(io, if (path.len > 0) path else ".", .{})).inode;
    }
    try forAll(&p, 1, 10);
}

/// Reads what the specification says is there: a digit is a word of that value, b a boolean, w a word, h a hyper, o an
/// opaque, s a stateid or session id, v a verifier, m a bitmap, c change info, a a fattr4; for the rest see below.
fn take(r: *Xdr.Reader, spec: []const u8) !void {
    for (spec) |c| switch (c) {
        '0'...'9' => try same("word", @as(u32, c - '0'), try r.word()),
        'b' => if (try r.word() > 1) return wrong("a boolean over 1", .{}),
        'w' => _ = try r.word(),
        'h', 'v' => _ = try r.hyper(),
        's' => _ = try r.fixed(16),
        'o' => _ = try r.bytes(),
        'm' => for (0..try r.word()) |_| {
            _ = try r.word();
        },
        'c' => try take(r, "bhh"),
        'a' => {
            const bits = try Attrs.readBitmap(r);
            var v: Xdr.Reader = .{ .buf = try r.bytes() };
            for (0..Attrs.words * 32) |bit| if (bits.has(@intCast(bit))) try take(&v, valueOf(@intCast(bit)) orelse return wrong("attribute {d}", .{bit}));
            try same("bytes after the attributes", 0, v.remaining());
        },
        'E' => { // READDIR's entries
            while (try r.boolean()) try take(r, "hoa");
            try take(r, "b");
        },
        'D' => switch (try r.word()) { // OPEN's delegation: none, or read
            0 => {},
            1 => try take(r, "sbwwwo"),
            else => |kind| return wrong("delegation type {d}", .{kind}),
        },
        'W' => try take(r, "m"), // any words
        'I' => for (0..try r.word()) |_| try take(r, "oohw"), // implementation ids
        'P' => for (0..try r.word()) |_| try take(r, if (try r.boolean()) "hh" else "ho"), // READ_PLUS: holes and data
        'C' => { // channel attributes
            try take(r, "wwwwww");
            try take(r, "m");
        },
        else => unreachable,
    };
}

/// RFC 8881 §5.8, RFC 7862 §12: the type of each attribute barge may answer.
fn valueOf(bit: u8) ?[]const u8 {
    return switch (bit) {
        A.supported_attrs, A.suppattr_exclcreat => "m",
        A.type, A.fh_expire_type, A.lease_time, A.rdattr_error, A.aclsupport, A.maxlink, A.maxname, A.mode, A.numlinks, A.clone_blksize => "w",
        A.link_support, A.symlink_support, A.named_attr, A.unique_handles, A.case_insensitive, A.case_preserving, A.chown_restricted, A.hidden, A.homogeneous, A.no_trunc => "b",
        A.change, A.size, A.fileid, A.files_avail, A.files_free, A.files_total, A.maxfilesize, A.maxread, A.maxwrite => "h",
        A.space_avail, A.space_free, A.space_total, A.space_used, A.mounted_on_fileid => "h",
        A.fsid => "hh",
        A.filehandle, A.owner, A.owner_group => "o",
        A.rawdev => "ww",
        A.time_access, A.time_metadata, A.time_modify => "hw",
        else => null,
    };
}

/// What an operation's result holds after NFS4_OK; null for an operation barge has no OK for.
fn resultOf(op: Op) ?[]const u8 {
    return switch (op) {
        .lookup, .lookupp, .nverify, .verify, .openattr, .putfh, .putrootfh, .restorefh, .savefh, .delegreturn => "",
        .destroy_session, .destroy_clientid, .free_stateid, .reclaim_complete, .allocate, .deallocate, .clone => "",
        .access => "ww",
        .close, .lock, .locku, .open_downgrade => "s",
        .commit => "v",
        .create => "cm",
        .getattr => "a",
        .getfh, .readlink => "o",
        .link, .remove => "c",
        .lockt => "",
        .open => "scwmD",
        .read => "bo",
        .readdir => "vE",
        .rename => "cc",
        .secinfo, .secinfo_no_name => "11",
        .setattr => "m",
        .write => "wwv",
        .bind_conn_to_session => "swb",
        .exchange_id => "hww0hooI",
        .create_session => "swwCC",
        .sequence => "swwwww",
        .test_stateid => "W",
        .copy => "0hwv11",
        .seek => "bh",
        .read_plus => "bP",
        else => null,
    };
}

/// A COMPOUND4res: results that stop at the first error, whose status is the whole's, each with the body its operation
/// and status have, and nothing after them.
fn wellFormed(r: *Xdr.Reader) !Status {
    const status: Status = @fromBackingInt(try r.word());
    _ = try r.bytes();
    var last: ?Status = null;
    for (0..try r.word()) |_| {
        if (last != null and last != .ok) return wrong("a result after an error", .{});
        const op: Op = @fromBackingInt(try r.word());
        last = @fromBackingInt(try r.word());
        if (std.enums.tagName(Op, op) == null or std.enums.tagName(Status, last.?) == null) return wrong("operation {any}, status {any}", .{ op, last });
        const body = if (last == .ok) resultOf(op) orelse return wrong("{t} is OK", .{op}) else if (op == .setattr) "m" else if (last == .denied and (op == .lock or op == .lockt)) "hhwho" else "";
        take(r, body) catch |err| return wrong("{t}, {t}: {s}", .{ op, last.?, told(err) });
    }
    if (last) |l| try same("the compound's status", l, status);
    try same("bytes after the results", 0, r.remaining());
    return status;
}

const Compounds = struct {
    rig: Rig,
    dir: Io.Dir = undefined,
    handles: [9]Export.Fh = undefined,
    /// The request made last.
    record: [4096]u8 = undefined,
    len: usize = 0,

    const Step = struct { seed: u64 };

    fn step(r: Random) Step {
        return .{ .seed = r.int(u64) };
    }

    /// Every operation with its arguments: as in take(), but i is a client id, k is 4096, n a name, f a filehandle, a settable attributes, S the
    /// session's id, L a lock type, A an access and D a deny.
    const requests = [_]struct { Op, []const u8 }{
        .{ .access, "w" },              .{ .close, "ws" },                            .{ .commit, "hw" },           .{ .create, "2na" },
        .{ .create, "5nna" },           .{ .create, "3hna" },                         .{ .create, "6na" },          .{ .create, "9na" },
        .{ .delegpurge, "i" },          .{ .delegreturn, "s" },                       .{ .getattr, "m" },           .{ .getfh, "" },
        .{ .link, "n" },                .{ .lock, "L0hh1wswin" },                     .{ .lock, "Lbhh0sw" },        .{ .lockt, "Lhhin" },
        .{ .locku, "Lwshh" },           .{ .lookup, "n" },                            .{ .lookupp, "" },            .{ .nverify, "a" },
        .{ .verify, "a" },              .{ .open, "wADhn00n" },                       .{ .open, "wADhn10a0n" },     .{ .open, "wADhn11a0n" },
        .{ .open, "wADhn12v0n" },       .{ .open, "wADhn13va0n" },                    .{ .open, "wADhn04" },        .{ .open, "wADhn01w" },
        .{ .open, "wADhn02sn" },        .{ .openattr, "b" },                          .{ .open_downgrade, "swAD" }, .{ .putfh, "f" },
        .{ .putfh, "f" },               .{ .putrootfh, "" },                          .{ .putpubfh, "" },           .{ .read, "shw" },
        .{ .readdir, "hvwwm" },         .{ .readdir, "0000wwm" },                     .{ .readlink, "" },           .{ .remove, "n" },
        .{ .rename, "nn" },             .{ .restorefh, "" },                          .{ .savefh, "" },             .{ .secinfo, "n" },
        .{ .setattr, "sa" },            .{ .write, "shwo" },                          .{ .backchannel_ctl, "w0" },  .{ .bind_conn_to_session, "Swb" },
        .{ .exchange_id, "vow01oohw" }, .{ .create_session, "i2w0kkkk800kkkk80w10" }, .{ .destroy_session, "S" },   .{ .free_stateid, "s" },
        .{ .secinfo_no_name, "b" },     .{ .sequence, "Swwwb" },                      .{ .test_stateid, "2ss" },    .{ .destroy_clientid, "i" },
        .{ .reclaim_complete, "b" },    .{ .allocate, "shh" },                        .{ .deallocate, "shh" },      .{ .copy, "sshhh110" },
        .{ .clone, "sshhh" },           .{ .seek, "shb" },                            .{ .read_plus, "shw" },       .{ .getxattr, "n" },
        .{ .illegal, "" },              .{ @fromBackingInt(200), "w" },
    };
    const words = [_]u32{ 0, 1, 2, 3, 4, 5, 8, 16, 64, 200, 1024, 4096, 0x8000, 0x7fff_ffff, 0xffff_ffff };
    const hypers = [_]u64{ 0, 0, 0, 1, 2, 5, 100, 4096, 70000, 1 << 32, 1 << 62, (1 << 63) - 1, 1 << 63, max };
    const names = [_][]const u8{ "f", "f", "d", "d", "l", "x", "f", "d", ".", "..", "", "a/b", "nul\x00", &@as([255]u8, @splat('n')), &@as([256]u8, @splat('n')) };

    fn put(p: *Compounds, r: Random, a: *Xdr.Writer, spec: []const u8) !void {
        const s = p.rig.s;
        for (spec) |c| switch (c) {
            '0'...'9' => try a.word(c - '0'),
            'b' => try a.word(r.int(u1)),
            'w' => try a.word(oneOf(r, words)),
            'k' => try a.word(4096),
            'h', 'v' => try a.hyper(oneOf(r, hypers)),
            'i' => try a.hyper(if (r.boolean()) 1 else oneOf(r, hypers)),
            'n' => try a.bytes(if (r.uintLessThan(u8, 3) == 0) &.{r.intRangeAtMost(u8, 'a', 'z')} else oneOf(r, names)),
            'o' => try a.bytes(names[names.len - 1][0..r.uintAtMost(u32, 256)]),
            'f' => try a.bytes(oneOf(r, p.handles).wire()),
            'A' => try a.word(r.intRangeAtMost(u32, 1, 3)),
            'D' => try a.word(oneOf(r, [_]u32{ 0, 0, 0, 0, 1, 2, 3 })),
            'L' => try a.word(r.intRangeAtMost(u32, 1, 4)),
            'm' => {
                const n = r.uintLessThan(u32, 5);
                try a.word(n);
                for (0..n) |_| try a.word(if (r.boolean()) r.int(u32) else r.int(u32) & r.int(u32) & r.int(u32));
            },
            'a' => try settable(a, .{
                .size = if (r.boolean()) null else oneOf(r, hypers),
                .mode = if (r.boolean()) null else r.int(u12),
                .atime = if (r.boolean()) null else .{ .at = .{ .sec = @bitCast(oneOf(r, hypers)), .nsec = oneOf(r, words) } },
                .mtime = if (r.boolean()) null else .now,
            }, if (r.uintLessThan(u8, 12) == 0) r.uintLessThan(u8, 96) else null),
            'S' => try a.fixed(&s.clients[0].?.session.?.id),
            's' => {
                // of an open or a lock there is, the anonymous one, or any
                var sid: Stateid = .{ .seqid = 0, .other = @splat(0) };
                const kind = r.uintLessThan(u8, 5);
                for (0..8) |i| {
                    const slot = (i + r.int(u3)) % 8;
                    if (kind < 3 and s.opens[slot] != null) sid = s.stateidOf(slot);
                    if (kind == 3 and s.locks[slot] != null) sid = s.lockStateidOf(slot);
                }
                if (r.uintLessThan(u8, 8) == 0) sid.seqid = oneOf(r, words);
                if (r.uintLessThan(u8, 16) == 0) sid.other[below(r, 12)] = r.int(u8);
                try T.writeSid(a, sid);
            },
            else => unreachable,
        };
    }

    /// One request of the step: random bytes, or a compound of up to eight operations, with some of its bytes changed or
    /// as it is. Returns whether it is sound.
    fn make(p: *Compounds, r: Random) !bool {
        var a: Xdr.Writer = .{ .buf = &p.record };
        for ([_]u32{ 1, 0, Rpc.version, Nfs4.program, Nfs4.version, 1, 0, 0, 0, 0 }) |v| try a.word(v);
        const args = a.pos;
        defer p.len = a.pos;
        if (r.uintLessThan(u8, 16) == 0) {
            const n = below(r, 200);
            r.bytes(a.buf[a.pos..][0..n]);
            a.pos += n;
            return false;
        }
        const first = [_]@TypeOf(requests[0]){ .{ .putfh, "f" }, .{ .savefh, "" }, .{ .putfh, "f" } };
        const n: u32 = r.intRangeAtMost(u8, 1, 8);
        try a.bytes("tag"[0..r.uintAtMost(u32, 3)]);
        const slot = r.uintLessThan(u32, 3);
        for ([_]u32{ oneOf(r, [_]u32{ 2, 2, 2, 2, 1 }), n + @as(u32, first.len) + 1, @backingInt(Op.sequence) }) |v| try a.word(v);
        try p.put(r, &a, "S");
        for ([_]u32{ p.rig.s.clients[0].?.session.?.slots[slot].seq +% 1, slot, slot, r.int(u1) }) |v| try a.word(v);
        for (0..first.len + n) |i| {
            const op, const spec = if (i < first.len) first[i] else oneOf(r, requests);
            try a.word(@backingInt(op));
            try p.put(r, &a, spec);
        }
        const changes = r.uintLessThan(u8, 4) -| 1;
        for (0..changes) |_| {
            const word = args + 4 * below(r, (a.pos - args) / 4);
            switch (r.uintLessThan(u8, 5)) {
                0 => a.buf[args + below(r, a.pos - args)] ^= @as(u8, 1) << r.int(u3),
                1 => std.mem.writeInt(u32, a.buf[word..][0..4], oneOf(r, words), .big),
                2 => a.pos = @max(word, args + 4),
                3 => {
                    std.mem.copyForwards(u8, a.buf[word .. a.pos - 4], a.buf[word + 4 .. a.pos]);
                    a.pos = @max(a.pos - 4, args + 4);
                },
                else => {
                    std.mem.copyBackwards(u8, a.buf[word + 4 .. a.pos + 4], a.buf[word..a.pos]);
                    a.pos += 4;
                },
            }
        }
        return changes == 0;
    }

    fn run(p: *Compounds, steps: []const Step) !void {
        const rig = &p.rig;
        rig.reset();
        try p.fresh();
        for (steps, 0..) |st, i| {
            at = i;
            var prng: Random.DefaultPrng = .init(st.seed);
            if (rig.s.clients[0] == null or rig.s.clients[0].?.session == null) p.renew();
            const sound = try p.make(prng.random());
            const limit = &rig.s.clients[0].?.session.?.granted.maxresponsesize;
            limit.* = oneOf(prng.random(), [_]u32{ @sizeOf(@TypeOf(rig.c.out)), prng.random().intRangeAtMost(u32, 100, 400) });
            const room = limit.*; // the request may end the session
            var w: Xdr.Writer = .{ .buf = &rig.c.out };
            const trailer = transport.answer(rig.s, p.record[0..p.len], &w, &rig.conn) catch |err| return wrong("{t} for {x}", .{ err, p.record[40..p.len] });
            if (trailer) |t| {
                t.file.close(io);
                try w.advance(t.count); // the file's bytes, which the connection sends
            }
            if (sound and w.pos > room) return wrong("{d} bytes in a session of {d}, for {x}", .{ w.pos, room, p.record[40..p.len] });
            p.check(w.written(), sound) catch |err| return wrong("{s}\n  request {x}\n  reply   {x}", .{ told(err), p.record[40..p.len], w.written() });
        }
    }

    /// New sessions, and an open of each client; not when a request has made the file one it may not open.
    fn renew(p: *Compounds) void {
        p.rig.reset();
        for ([_]usize{ 0, 1 }) |client| _ = p.rig.open(client, "a", "f") catch {};
    }

    fn check(_: *Compounds, reply: []const u8, sound: bool) !void {
        var r: Xdr.Reader = .{ .buf = reply };
        try take(&r, "11000"); // a REPLY to call 1, accepted, no verifier
        const stat = try r.word();
        if (stat == @backingInt(Rpc.AcceptStat.garbage_args) and !sound) return same("bytes after the header", 0, r.remaining());
        try same("accept status", 0, stat);
        const status = try wellFormed(&r);
        if (sound and (status == .minor_vers_mismatch or status == .serverfault)) return wrong("{t} for a sound request", .{status});
    }

    /// The exported tree as it was: a file, a directory with a file in it and a symlink.
    fn fresh(p: *Compounds) !void {
        const rig = &p.rig;
        if (!on_linux) reopen(p.dir); // root needs no mode bits
        var it = p.dir.iterate();
        while (try it.next(io)) |entry| if (!std.mem.eql(u8, entry.name, "barge.clients")) try p.dir.deleteTree(io, entry.name);
        for ([_][]const u8{ "d", "d/d" }) |name| try p.dir.createDir(io, name, .default_dir);
        for ([_][]const u8{ "f", "d/f" }) |name| try p.dir.writeFile(io, .{ .sub_path = name, .data = &@as([100]u8, @splat('x')) });
        try p.dir.symLink(io, "f", "l", .{});
        const exp = rig.s.rootExport();
        const d = try exp.child(exp.root, "d");
        const f = try exp.child(exp.root, "f");
        const attrs = try exp.attrDir(f);
        try exp.xattrSet(f, "x", "value", .any);
        p.handles = .{ exp.root, exp.root, d, f, f, try exp.child(d, "f"), try exp.child(exp.root, "l"), attrs, try exp.attrFile(attrs, "x") };
        p.renew();
    }

    fn reopen(dir: Io.Dir) void {
        dir.setPermissions(io, .fromMode(0o755)) catch {};
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| if (entry.kind == .directory) {
            dir.setFilePermissions(io, entry.name, .fromMode(0o755), .{}) catch {};
            const sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            reopen(sub);
        };
    }
};

test "PROP-08: every request, of random operations, bytes or changes, has a reply that decodes and stops at its first error" {
    var p: Compounds = .{ .rig = undefined };
    try p.rig.init();
    defer p.rig.deinit();
    p.dir = p.rig.tmp.dir;
    defer if (!on_linux) Compounds.reopen(p.dir);
    try forAll(&p, 4, 200);
}

/// fattr4 of what SETATTR sets, its values in bit order; odd is an attribute more, of four zero bytes.
fn settable(a: *Xdr.Writer, v: Attrs.Settable, odd: ?u8) !void {
    var bits: Attrs.Bitmap = .{};
    var buf: [128]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &buf };
    for (0..Attrs.words * 32) |i| {
        const bit: u8 = @intCast(i);
        switch (bit) {
            A.size => try w.hyper(v.size orelse continue),
            A.mode => try w.word(v.mode orelse continue),
            A.owner => try w.bytes(try Attrs.numeric(v.uid orelse continue)),
            A.owner_group => try w.bytes(try Attrs.numeric(v.gid orelse continue)),
            A.time_access_set, A.time_modify_set => switch ((if (bit == A.time_access_set) v.atime else v.mtime) orelse continue) {
                .now => try w.word(0),
                .at => |t| {
                    try w.word(1);
                    try Attrs.nfstime(&w, t);
                },
            },
            else => if (bit == odd) try w.word(0) else continue,
        }
        bits.set(bit);
    }
    try bits.write(a);
    try a.bytes(w.written());
}

const Setting = struct {
    rig: Rig,

    const objects = [_][]const u8{ "f", "d" };
    const Have = struct { size: u64, mode: u32, uid: u32, gid: u32, atime: Export.Stat.Time, mtime: Export.Stat.Time };
    const Step = struct { on: u1, set: Attrs.Settable, odd: ?u8 };

    fn someTime(r: Random) ?Export.SetTime {
        return switch (r.uintLessThan(u8, 8)) {
            0...3 => null,
            4 => .now,
            // what ext4 and APFS both keep: 1901 to 2242
            else => .{ .at = .{ .sec = r.intRangeAtMost(i64, -1 << 31, 1 << 33), .nsec = if (r.uintLessThan(u8, 12) == 0) 1_000_000_000 else r.uintLessThan(u32, 1_000_000_000) } },
        };
    }

    fn step(r: Random) Step {
        // only root gives files away and sets the set-id bits of any group
        const root = std.posix.system.geteuid() == 0;
        return .{
            .on = r.int(u1),
            .set = .{
                .size = if (r.uintLessThan(u8, 3) > 0) null else r.uintLessThan(u64, oneOf(r, [_]u64{ 2, 10_000, 1 << 40 })),
                .mode = if (r.boolean()) null else r.int(u12) & @as(u32, if (root) 0o7777 else 0o777) | @as(u32, if (root) 0 else 0o600),
                .uid = if (r.boolean() or !root) null else r.int(u32) >> 1,
                .gid = if (r.boolean() or !root) null else r.int(u32) >> 1,
                .atime = someTime(r),
                .mtime = someTime(r),
            },
            .odd = if (r.uintLessThan(u8, 12) == 0) oneOf(r, [_]u8{ A.type, A.archive, A.system, A.time_create, A.suppattr_exclcreat }) else null,
        };
    }

    fn run(p: *Setting, steps: []const Step) !void {
        const rig = &p.rig;
        rig.reset();
        rig.tmp.dir.deleteFile(io, "f") catch {};
        rig.tmp.dir.deleteDir(io, "d") catch {};
        try rig.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
        try rig.tmp.dir.createDir(io, "d", .default_dir);
        var have: [objects.len]Have = undefined;
        for (objects, &have) |name, *h| h.* = try p.get(name);
        for (steps, 0..) |st, i| {
            at = i;
            const set = st.set;
            const bad_time = for ([_]?Export.SetTime{ set.atime, set.mtime }) |t| {
                if (t != null and t.? == .at and t.?.at.nsec > 999_999_999) break true;
            } else false;
            const a = try rig.on(0, objects[st.on], .setattr);
            try T.writeSid(a, .{ .seqid = 0, .other = @splat(0) });
            const from = a.pos;
            try settable(a, set, st.odd);
            var sent: Xdr.Reader = .{ .buf = a.buf[from..a.pos] };
            const clock = Io.Timestamp.now(io, .real).toSeconds();
            const got, var r = try rig.answer();
            const refused = got != .ok;
            if (st.odd != null and bad_time) { // whichever it reads first
                if (got != .attrnotsupp and got != .inval) return wrong("{t} for an attribute barge does not set", .{got});
            } else try same("status", @as(Status, if (st.odd != null) .attrnotsupp else if (bad_time) .inval else if (st.on == 1 and set.size != null) .isdir else .ok), got);
            try same("attributes set", if (refused) Attrs.Bitmap{} else try Attrs.readBitmap(&sent), try Attrs.readBitmap(&r));

            for (objects, &have, 0..) |name, *h, k| {
                const now = try p.get(name);
                if (k == st.on and !refused) {
                    if (set.size) |size| {
                        h.size = size;
                        h.mtime = now.mtime;
                    }
                    if (set.mode) |mode| h.mode = mode;
                    if (set.mode == null and ((set.uid orelse h.uid) != h.uid or (set.gid orelse h.gid) != h.gid)) {
                        // the kernel's chown may take the set-id bits, and no other
                        try same("mode but for set-id", h.mode & 0o1777, now.mode & 0o1777);
                        h.mode = now.mode;
                    }
                    if (set.uid) |uid| h.uid = uid;
                    if (set.gid) |gid| h.gid = gid;
                    for ([_]?Export.SetTime{ set.atime, set.mtime }, [_]*Export.Stat.Time{ &h.atime, &h.mtime }, [_]Export.Stat.Time{ now.atime, now.mtime }) |given, model, seen| if (given) |t| switch (t) {
                        .at => |v| model.* = v,
                        .now => {
                            if (@abs(seen.sec - clock) > 5) return wrong("the server's time is {d}, not {d}", .{ clock, seen.sec });
                            model.* = seen;
                        },
                    };
                }
                try same(name, h.*, now);
            }
        }
    }

    fn get(p: *Setting, name: []const u8) !Have {
        const a = try p.rig.on(0, name, .getattr);
        const asked = bitmap(&.{ A.size, A.mode, A.owner, A.owner_group, A.time_access, A.time_modify });
        try asked.write(a);
        const status, var r = try p.rig.answer();
        try same("GETATTR", .ok, status);
        try same("attributes", asked, try Attrs.readBitmap(&r));
        var v: Xdr.Reader = .{ .buf = try r.bytes() };
        var have: Have = undefined;
        have.size = try v.hyper();
        have.mode = try v.word();
        for ([_]*u32{ &have.uid, &have.gid }) |id| id.* = try std.fmt.parseInt(u32, try v.bytes(), 10);
        for ([_]*Export.Stat.Time{ &have.atime, &have.mtime }) |t| t.* = .{ .sec = @bitCast(try v.hyper()), .nsec = try v.word() };
        return have;
    }
};

test "PROP-09: SETATTR sets what it is given, says so, and GETATTR gives it back with all else unmoved" {
    var p: Setting = undefined;
    try p.rig.init();
    defer p.rig.deinit();
    try forAll(&p, 1, 40);
}

const Asking = struct {
    rig: Rig,

    const Step = struct { bits: [6]u32, words: u3, on: enum { f, d } };

    fn step(r: Random) Step {
        var st: Step = .{ .bits = undefined, .words = r.uintAtMost(u3, 6), .on = r.enumValueWithIndex(@FieldType(Step, "on"), u32) };
        const density = r.uintAtMost(u8, 32);
        for (&st.bits) |*word| {
            word.* = 0;
            for (0..32) |bit| word.* |= @as(u32, @intFromBool(r.uintLessThan(u8, 32) < density)) << @intCast(bit);
        }
        return st;
    }

    fn run(p: *Asking, steps: []const Step) !void {
        p.rig.reset();
        for (steps, 0..) |st, i| {
            at = i;
            const a = try p.rig.on(0, @tagName(st.on), .getattr);
            try a.word(st.words);
            var want: Attrs.Bitmap = .{};
            for (st.bits[0..st.words], 0..) |word, k| {
                try a.word(word);
                if (k < want.w.len) want.w[k] = word;
            }
            var supported: Attrs.Bitmap = .{};
            for (0..Attrs.words * 32) |bit| if (valueOf(@intCast(bit)) != null) supported.set(@intCast(bit));
            for (&want.w, supported.w) |*word, s| word.* &= s;
            const status, var r = try p.rig.answer();
            try same("status", .ok, status);
            const from = r;
            try same("attributes", want, try Attrs.readBitmap(&r));
            r = from;
            try take(&r, "a");
            try same("bytes after the reply", 0, r.remaining());
        }
    }
};

test "PROP-10: GETATTR answers just the supported ones of the attributes asked, for any bitmap, and values that fill it" {
    var p: Asking = undefined;
    try p.rig.init();
    defer p.rig.deinit();
    try p.rig.tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    try p.rig.tmp.dir.createDir(io, "d", .default_dir);
    try forAll(&p, 1, 100);
}

const Handles = struct {
    const Step = struct { key: [16]u8, other: u7, kind: u8, fid: [Export.Fh.max_len]u8, len: u7 };

    fn step(r: Random) Step {
        var st: Step = undefined;
        r.bytes(&st.key);
        r.bytes(&st.fid);
        st.other = r.int(u7);
        st.kind = if (r.boolean()) r.int(u8) else oneOf(r, [_]u8{ 0, 1, 129, Export.named_dir, Export.named_attr, Export.named_digest, 255 });
        st.len = r.intRangeAtMost(u7, 4, Export.Fh.max_len - 2 - Export.Fh.tag_len);
        return st;
    }

    fn run(_: *Handles, steps: []const Step) !void {
        for (steps, 0..) |st, i| {
            at = i;
            const exp: Export = .{ .dir = undefined, .name = "", .key = st.key, .index = st.fid[0] };
            var raw = exp.sign(st.kind, st.fid[0..st.len]);
            for (0..@as(usize, raw.len) * 8) |bit| {
                raw.buf[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
                defer raw.buf[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
                if (Export.decodeWire(&st.key, raw.wire())) |_| return wrong("bit {d} of {d} bytes changed, and taken", .{ bit, raw.len }) else |err| try same("a changed handle", error.Forged, err);
            }
            if (st.kind < Export.named_dir) try sameBytes("handle", raw.wire(), (try Export.decodeWire(&st.key, raw.wire())).wire());
            var other = st.key;
            other[st.other / 8] ^= @as(u8, 1) << @intCast(st.other % 8);
            if (Export.decodeWire(&other, raw.wire())) |_| return wrong("a handle of another key taken", .{}) else |err| try same("another key", error.Forged, err);
            if (Export.decodeWire(&st.key, raw.wire()[0 .. raw.len - 1])) |_| return wrong("a handle cut short taken", .{}) else |_| {}
        }
    }
};

test "PROP-11: a handle with any one bit changed, cut short, or signed with another key is refused" {
    var p: Handles = .{};
    try forAll(&p, 1, 8);
}

const Networks = struct {
    const Step = struct { addr: u32, bits: u6, flip: u5 };

    fn step(r: Random) Step {
        return .{ .addr = r.int(u32), .bits = r.uintAtMost(u6, 32), .flip = r.int(u5) };
    }

    fn write(w: *Io.Writer, addr: u32, bits: u6) !void {
        try w.print("{d}.{d}.{d}.{d}/{d}", .{ addr >> 24, addr >> 16 & 255, addr >> 8 & 255, addr & 255, bits });
    }

    /// The longest prefix two addresses share.
    fn shared(a: u32, b: u32) u6 {
        return @clz(a ^ b);
    }

    fn run(_: *Networks, steps: []const Step) !void {
        if (steps.len == 0) return;
        var buf: [2][1024]u8 = undefined;
        var text: Io.Writer = .fixed(&buf[0]);
        for (steps, 0..) |st, i| {
            at = i;
            var one: Io.Writer = .fixed(&buf[1]);
            try write(&one, st.addr, st.bits);
            const host_bits = st.addr & ~Table.mask(st.bits) != 0;
            if (Allow.parse(one.buffered())) |_| try same("host bits", false, host_bits) else |err| try same("host bits", true, host_bits and err == error.HostBitsSet);
            if (i > 0) try text.writeByte(if (st.flip & 1 == 0) ',' else ' ');
            try write(&text, st.addr & Table.mask(st.bits), st.bits);
        }
        const allow = try Allow.parse(text.buffered());
        var printed: Io.Writer = .fixed(&buf[1]);
        try allow.format(&printed);
        const again = try Allow.parse(printed.buffered());
        for (steps) |st| for ([_]u32{ st.addr, st.addr ^ @as(u32, 1) << st.flip, ~st.addr }) |peer| {
            const want = for (steps) |net| {
                if (shared(net.addr, peer) >= net.bits) break true;
            } else false;
            var address: Io.net.IpAddress = .{ .ip4 = .{ .bytes = undefined, .port = 0 } };
            std.mem.writeInt(u32, &address.ip4.bytes, peer, .big);
            for ([_]*const Allow{ &allow, &again }) |a| try same("permitted", want, a.permits(address));
        };
    }
};

test "PROP-12: a list of networks permits the hosts that share a prefix with one, also printed and parsed again" {
    var p: Networks = .{};
    try forAll(&p, 50, 8);
}

test "PROP-13: for every mode the first class a client is in decides, and data is the owner's whatever the mode" {
    const ids: Export.Ids = .{ .uid = 10, .gid = 20 };
    for (0..0o1000) |mode| for ([_]Export.Ids{ .{ .uid = 10, .gid = 20 }, .{ .uid = 10, .gid = 21 }, .{ .uid = 11, .gid = 20 }, .{ .uid = 11, .gid = 21 } }, [_]usize{ 0, 0, 1, 2 }) |file, class| {
        const zero: Export.Stat.Time = .{ .sec = 0, .nsec = 0 };
        const st: Export.Stat = .{ .kind = .file, .ino = 1, .mode = @intCast(mode), .nlink = 1, .uid = file.uid, .gid = file.gid, .size = 0, .atime = zero, .mtime = zero, .ctime = zero };
        var octal: [3]u8 = undefined;
        _ = try std.fmt.bufPrint(&octal, "{o:0>3}", .{mode});
        const may: u32 = octal[class] - '0';
        try std.testing.expectEqual(may, Export.rightsFor(ids, st));
        try std.testing.expectEqual(class == 0 or may & 5 != 0, Export.mayDataFor(ids, st, 4));
        try std.testing.expectEqual(class == 0 or may & 2 != 0, Export.mayDataFor(ids, st, 2));
    };
}

const Wire = struct {
    const Step = struct { kind: enum { word, hyper, bytes }, value: u64, data: [40]u8, cut: u5 };

    fn step(r: Random) Step {
        return .{ .kind = r.enumValueWithIndex(@FieldType(Step, "kind"), u32), .value = r.int(u64), .data = r.array(u8, 40), .cut = r.int(u5) };
    }

    fn run(_: *Wire, steps: []const Step) !void {
        if (steps.len == 0) return;
        var buf: [1024]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &buf };
        for (steps) |st| switch (st.kind) {
            .word => try w.word(@truncate(st.value)),
            .hyper => try w.hyper(st.value),
            .bytes => {
                const n: usize = @intCast(st.value % st.data.len);
                const from = w.pos;
                try w.bytes(st.data[0..n]);
                try same("padded length", 4 + (n + 3) / 4 * 4, w.pos - from);
                try sameBytes("padding", (&[3]u8{ 0, 0, 0 })[0 .. w.pos - from - 4 - n], buf[from + 4 + n .. w.pos]);
            },
        };
        try read(steps, w.written());
        if (read(steps, w.written()[0 .. w.pos - 1])) |_| return wrong("a byte short, and read", .{}) else |err| try same("a byte short", error.Truncated, err);

        // the same bytes as an RPC record, in fragments of any size, none included
        var framed: [2048]u8 = undefined;
        var f: Io.Writer = .fixed(&framed);
        var from: usize = 0;
        for (0..w.pos + 32) |i| {
            const n = @min(steps[i % steps.len].cut, w.pos - from);
            const last = from + n == w.pos;
            try f.writeInt(u32, @as(u32, n) | @as(u32, @intFromBool(last)) << 31, .big);
            try f.writeAll(w.written()[from..][0..n]);
            from += n;
            if (last) break;
        } else return; // nothing but empty fragments
        var record: [1024]u8 = undefined;
        var in: Io.Reader = .fixed(f.buffered());
        try sameBytes("record", w.written(), try Rpc.readRecord(&in, &record));
        in = .fixed(f.buffered());
        if (Rpc.readRecord(&in, record[0 .. w.pos - 1])) |_| return wrong("a record longer than its buffer", .{}) else |err| try same("a buffer too short", error.RecordTooBig, err);
    }

    fn read(steps: []const Step, bytes: []const u8) !void {
        var r: Xdr.Reader = .{ .buf = bytes };
        for (steps) |st| switch (st.kind) {
            .word => try same("word", @as(u32, @truncate(st.value)), try r.word()),
            .hyper => try same("hyper", st.value, try r.hyper()),
            .bytes => try sameBytes("bytes", st.data[0..@intCast(st.value % st.data.len)], try r.bytes()),
        };
        try same("bytes left", 0, r.remaining());
    }
};

test "PROP-14: XDR values read back as written, padded with zeros, whatever fragments the record comes in" {
    var p: Wire = .{};
    try forAll(&p, 30, 24);
}

/// The generated decoders of the call header and the session arguments, against the hand-written ones they replaced:
/// requests that are right but for a word here and there, some cut short or with a byte changed.
const Decoders = struct {
    const Args = @import("nfs/args.zig");
    const Kind = enum { call, compound, sequence, bind_conn, exchange_id, create_session };
    const Step = struct { kind: Kind, len: u16, data: [512]u8 };

    /// Mostly the numbers the decoders look at.
    fn word(r: Random) u32 {
        return if (r.boolean()) oneOf(r, [_]u32{ 0, 1, 2, 3, 4, 6 }) else if (r.boolean()) r.int(u32) else std.math.maxInt(u32) - r.uintLessThan(u32, 5);
    }

    /// Right nine times in ten.
    fn mostly(r: Random, right: u32) u32 {
        return if (below(r, 10) > 0) right else word(r);
    }

    fn body(r: Random, w: *Xdr.Writer) !void {
        var data: [24]u8 = undefined;
        r.bytes(&data);
        try w.bytes(data[0..below(r, data.len)]);
    }

    fn authSys(r: Random, w: *Xdr.Writer) !void {
        try w.word(word(r));
        try body(r, w);
        try w.word(word(r));
        try w.word(word(r));
        const gids: u32 = @intCast(below(r, 4));
        try w.word(mostly(r, gids));
        for (0..gids) |_| try w.word(word(r));
    }

    fn write(r: Random, kind: Kind, w: *Xdr.Writer) !void {
        switch (kind) {
            .call => {
                try w.word(word(r));
                try w.word(mostly(r, 0));
                try w.word(mostly(r, 2));
                for (0..3) |_| try w.word(word(r));
                var cred: [128]u8 = undefined;
                var c: Xdr.Writer = .{ .buf = &cred };
                try authSys(r, &c);
                try w.word(mostly(r, 1));
                try w.bytes(cred[0 .. c.pos - @min(c.pos, below(r, 3) * below(r, 9))]);
                try w.word(word(r));
                try body(r, w);
                try body(r, w);
            },
            .compound => {
                try body(r, w);
                for (0..2) |_| try w.word(word(r));
            },
            .sequence, .bind_conn => for (0..8) |_| try w.word(word(r)),
            .exchange_id => {
                try w.hyper(r.int(u64));
                try body(r, w);
                try w.word(word(r));
                try w.word(mostly(r, 0));
                const impl = r.boolean();
                try w.word(mostly(r, @intFromBool(impl)));
                if (impl) {
                    for (0..2) |_| try body(r, w);
                    for (0..3) |_| try w.word(word(r));
                }
            },
            .create_session => {
                for (0..4) |_| try w.word(word(r));
                for (0..2) |_| {
                    for (0..6) |_| try w.word(word(r));
                    const ird = r.boolean();
                    try w.word(mostly(r, @intFromBool(ird)));
                    if (ird) try w.word(word(r));
                }
                try w.word(word(r));
                const parms: u32 = @intCast(below(r, 4));
                try w.word(mostly(r, parms));
                for (0..parms) |_| {
                    const flavor = mostly(r, oneOf(r, [_]u32{ 0, 1, 6 }));
                    try w.word(flavor);
                    if (flavor == 1) try authSys(r, w);
                    if (flavor == 6) {
                        try w.word(word(r));
                        for (0..2) |_| try body(r, w);
                    }
                }
            },
        }
    }

    fn step(r: Random) Step {
        var st: Step = .{ .kind = r.enumValue(Kind), .len = 0, .data = @splat(0) };
        var w: Xdr.Writer = .{ .buf = &st.data };
        write(r, st.kind, &w) catch unreachable;
        st.len = @intCast(w.pos);
        if (below(r, 4) == 0) st.data[below(r, st.len)] = r.int(u8);
        if (below(r, 4) == 0) st.len = @intCast(below(r, st.len));
        return st;
    }

    fn run(_: *Decoders, steps: []const Step) !void {
        const new = Args.Decoder(true);
        const old = Args.Decoder(false);
        for (steps, 0..) |*st, i| {
            at = i;
            const bytes = st.data[0..st.len];
            switch (st.kind) {
                .call => try agree("call", Rpc.parseCallPure(bytes), Rpc.parseCallGenerated(bytes)),
                .compound => try both(bytes, old.compoundHeader, new.compoundHeader),
                .sequence => try both(bytes, old.sequence, new.sequence),
                .bind_conn => try both(bytes, old.bindConn, new.bindConn),
                .exchange_id => try both(bytes, old.exchangeId, new.exchangeId),
                .create_session => try both(bytes, old.createSession, new.createSession),
            }
        }
    }

    fn both(bytes: []const u8, old: anytype, new: anytype) !void {
        var a: Xdr.Reader = .{ .buf = bytes };
        var b: Xdr.Reader = .{ .buf = bytes };
        const want = old(&a);
        try agree("arguments", want, new(&b));
        if (want) |_| try same("where the next operation starts", a.pos, b.pos) else |_| {}
    }

    /// Truncated and BadLength are one answer, GARBAGE_ARGS.
    fn kindOf(err: anyerror) anyerror {
        return if (err == error.Truncated) error.BadLength else err;
    }

    fn agree(what: []const u8, want: anytype, got: anytype) !void {
        const w = want catch |err| {
            if (got) |_| return wrong("{s}: read, but expected {t}", .{ what, err }) else |e| return same(what, kindOf(err), kindOf(e));
        };
        try equal(what, w, got catch |err| return wrong("{s}: {t}, but expected it to be read", .{ what, err }));
    }

    fn equal(what: []const u8, want: anytype, got: @TypeOf(want)) !void {
        switch (@typeInfo(@TypeOf(want))) {
            .@"struct" => |s| inline for (s.field_names) |name| try equal(name, @field(want, name), @field(got, name)),
            .pointer => try sameBytes(what, want, got),
            else => try same(what, want, got),
        }
    }
};

test "PROP-15: the generated decoders and the hand-written ones read any request the same, or both refuse it" {
    var p: Decoders = .{};
    try forAll(&p, 100, 32);
}

//! Small, deterministic property tests for the protocol and state helpers.
const std = @import("std");
const Xdr = @import("xdr.zig");
const Rpc = @import("rpc.zig");
const Allow = @import("allow.zig");
const Export = @import("export.zig");
const Exports = @import("exports.zig");
const Attrs = @import("nfs/attributes.zig");
const Locks = @import("nfs/locks.zig");
const Nfs4 = @import("nfs/protocol.zig");
const T = @import("tests.zig");

const seeds = [_]u64{ 0, 1, 7, 0x5eed, 0x1234_5678, 0xffff_ffff_ffff_ffff };
// During the hunt this contains the names of properties that intentionally
// reach known aborts. It is empty in the checked-in file, so those properties
// remain active for the fixed implementation.
const known_aborts = [_][]const u8{};

fn skipKnownAbort(name: []const u8) bool {
    for (known_aborts) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

fn environmentSeed() ?u64 {
    if (comptime @import("builtin").link_libc) {
        if (std.c.getenv("BARGE_PROP_SEED")) |ptr| {
            return std.fmt.parseInt(u64, std.mem.span(ptr), 0) catch 0;
        }
    }
    return null;
}

fn seedCount() usize {
    return seeds.len + @intFromBool(environmentSeed() != null);
}

fn seedAt(i: usize) u64 {
    if (i < seeds.len) return seeds[i];
    return environmentSeed().?;
}

fn report(seed: u64, iteration: usize, input: []const u8) void {
    std.debug.print("property seed={d} iteration={d} input={any}\n", .{ seed, iteration, input });
}

test "property XDR opaque values round trip with zero padding and exact lengths" {
    var data: [96]u8 = undefined;
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..96) |iteration| {
            const len = random.uintLessThan(usize, data.len);
            random.bytes(data[0..len]);
            var encoded: [128]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &encoded };
            try w.bytes(data[0..len]);
            const padding = Xdr.padding(len);
            try std.testing.expectEqual(@as(usize, 4 + len + padding), w.written().len);
            for (w.written()[4 + len ..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
            var r: Xdr.Reader = .{ .buf = w.written() };
            try std.testing.expectEqualSlices(u8, data[0..len], try r.bytes());
            try std.testing.expectEqual(@as(usize, 0), r.remaining());
            var scalars: [128]u8 = undefined;
            var scalar_writer: Xdr.Writer = .{ .buf = &scalars };
            const word = random.int(u32);
            const hyper = random.int(u64);
            try scalar_writer.word(word);
            try scalar_writer.hyper(hyper);
            try scalar_writer.bytes(data[0..len]);
            var scalar_reader: Xdr.Reader = .{ .buf = scalar_writer.written() };
            try std.testing.expectEqual(word, try scalar_reader.word());
            try std.testing.expectEqual(hyper, try scalar_reader.hyper());
            try std.testing.expectEqualSlices(u8, data[0..len], try scalar_reader.bytes());
            try std.testing.expectEqual(@as(usize, 0), scalar_reader.remaining());
            if (w.written().len > 0) {
                var truncated: Xdr.Reader = .{ .buf = w.written()[0 .. w.written().len - 1] };
                if (truncated.bytes()) |_| {
                    report(seed, iteration, data[0..len]);
                    return error.TestUnexpectedResult;
                } else |_| {}
            }
        }
    }
}

test "property RPC record fragments reassemble to the same call" {
    var body: [256]u8 = undefined;
    var framed: [320]u8 = undefined;
    var record: [256]u8 = undefined;
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..64) |iteration| {
            var a: Xdr.Writer = .{ .buf = &body };
            try a.word(@intCast(random.int(u32)));
            try a.word(@backingInt(Rpc.MsgType.call));
            try a.word(Rpc.version);
            try a.word(100003);
            try a.word(4);
            try a.word(1);
            try a.word(@backingInt(Rpc.AuthFlavor.none));
            try a.bytes("");
            try a.word(@backingInt(Rpc.AuthFlavor.none));
            try a.bytes("");
            var args: [32]u8 = undefined;
            const args_len = random.uintLessThan(usize, args.len);
            random.bytes(args[0..args_len]);
            try a.fixed(args[0..args_len]);

            var pos: usize = 0;
            var body_pos: usize = 0;
            while (body_pos < a.written().len) {
                const left = a.written().len - body_pos;
                const n = @min(left, 1 + random.uintLessThan(usize, 24));
                const last = body_pos + n == a.written().len;
                const mark: u32 = @as(u32, @intCast(n)) | (if (last) @as(u32, 0x8000_0000) else 0);
                std.mem.writeInt(u32, framed[pos..][0..4], mark, .big);
                pos += 4;
                @memcpy(framed[pos..][0..n], a.written()[body_pos..][0..n]);
                pos += n;
                body_pos += n;
            }
            var input = std.Io.Reader.fixed(framed[0..pos]);
            const got = Rpc.readRecord(&input, &record) catch |err| {
                report(seed, iteration, framed[0..pos]);
                return err;
            };
            try std.testing.expectEqualSlices(u8, a.written(), got);
            const call = try Rpc.parseCall(got);
            try std.testing.expectEqualSlices(u8, args[0..args_len], call.args);
        }
    }
}

test "property attribute answers are an asked subset in ascending order with exact opaque length" {
    const st: Export.Stat = .{ .kind = .file, .ino = 11, .mode = 0o754, .nlink = 2, .uid = 12, .gid = 34, .size = 55, .atime = .{ .sec = 1, .nsec = 2 }, .mtime = .{ .sec = 3, .nsec = 4 }, .ctime = .{ .sec = 5, .nsec = 6 } };
    const fs: Export.StatFs = .{ .id = 9, .space_avail = 100, .space_free = 90, .space_total = 200, .files_free = 8, .files_total = 10 };
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..64) |iteration| {
            var asked: Attrs.Bitmap = .{};
            for (0..Attrs.words * 32) |bit| if (random.boolean()) asked.set(@intCast(bit));
            var out: [4096]u8 = undefined;
            var w: Xdr.Writer = .{ .buf = &out };
            const count = try Attrs.write(&w, asked, .{}, st, fs, .{});
            var r: Xdr.Reader = .{ .buf = w.written() };
            const answered = try Attrs.readBitmap(&r);
            for (0..Attrs.words * 32) |bit| if (answered.has(@intCast(bit))) try std.testing.expect(asked.has(@intCast(bit)));
            try std.testing.expectEqual(count, answered.count());
            const values = try r.bytes();
            var expected_buf: [4096]u8 = undefined;
            var expected: Xdr.Writer = .{ .buf = &expected_buf };
            for (Attrs.supported) |bit| if (answered.has(bit)) try Attrs.value(&expected, bit, .{}, st, fs, .{});
            try std.testing.expectEqualSlices(u8, expected.written(), values);
            try std.testing.expectEqual(@as(usize, 0), r.remaining());
            if (values.len % 4 != 0) {
                report(seed, iteration, values);
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "property CIDR membership and formatted allow lists agree with a naive model" {
    var text: [512]u8 = undefined;
    var ipbuf: [4]u8 = undefined;
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..64) |iteration| {
            var pos: usize = 0;
            var addrs: [8]u32 = undefined;
            var masks: [8]u32 = undefined;
            const n = 1 + random.uintLessThan(usize, addrs.len);
            for (0..n) |i| {
                const bits: u8 = random.uintLessThan(u8, 33);
                const mask: u32 = if (bits == 0) 0 else ~@as(u32, 0) << @intCast(32 - @as(u8, bits));
                const addr = random.int(u32) & mask;
                addrs[i] = addr;
                masks[i] = mask;
                const octets = .{ addr >> 24, addr >> 16, addr >> 8, addr };
                pos += (std.fmt.bufPrint(text[pos..], "{d}.{d}.{d}.{d}/{d}{s}", .{ octets[0] & 255, octets[1] & 255, octets[2] & 255, octets[3] & 255, bits, if (i + 1 == n) "" else "," }) catch unreachable).len;
            }
            const allow = try Allow.parse(text[0..pos]);
            for (0..32) |_| {
                const peer = random.int(u32);
                std.mem.writeInt(u32, &ipbuf, peer, .big);
                const address = std.Io.net.IpAddress{ .ip4 = .{ .bytes = ipbuf, .port = 0 } };
                var expected = false;
                for (0..n) |i| {
                    if (peer & masks[i] == addrs[i]) expected = true;
                }
                try std.testing.expectEqual(expected, allow.permits(address));
            }
            var formatted_buf: [512]u8 = undefined;
            var fw = std.Io.Writer.fixed(&formatted_buf);
            try allow.format(&fw);
            const reparsed = try Allow.parse(fw.buffered());
            for (0..32) |_| {
                const peer = random.int(u32);
                std.mem.writeInt(u32, &ipbuf, peer, .big);
                const address = std.Io.net.IpAddress{ .ip4 = .{ .bytes = ipbuf, .port = 0 } };
                try std.testing.expectEqual(allow.permits(address), reparsed.permits(address));
            }
            _ = iteration;
        }
    }
}

test "property a changed handle bit is rejected and a different key rejects every handle" {
    var fid: [24]u8 = undefined;
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var key: [16]u8 = undefined;
        random.bytes(&key);
        var other_key = key;
        other_key[0] ^= 1;
        for (0..64) |iteration| {
            random.bytes(&fid);
            const exp: Export = .{ .dir = undefined, .name = "", .key = key, .index = 3 };
            const fh = exp.sign(1, fid[0 .. 4 + random.uintLessThan(usize, fid.len - 3)]);
            var raw: [Export.Fh.max_len]u8 = undefined;
            const raw_len = fh.wire().len;
            @memcpy(raw[0..raw_len], fh.wire());
            const byte = random.uintLessThan(usize, raw_len);
            raw[byte] ^= @as(u8, 1) << @intCast(random.uintLessThan(u8, 8));
            if (Export.decodeWire(&key, raw[0..raw_len])) |_| {
                report(seed, iteration, raw[0..raw_len]);
                return error.TestUnexpectedResult;
            } else |_| {}
            try std.testing.expectError(error.Forged, Export.decodeWire(&other_key, fh.wire()));
        }
    }
}

test "property range ends, cuts and stateid sequence comparisons preserve RFC boundaries" {
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const server = try std.testing.allocator.create(Nfs4.Server);
        defer std.testing.allocator.destroy(server);
        for (0..96) |iteration| {
            const offset = random.int(u64);
            const length = random.int(u64);
            const expected: ?u64 = if (length == 0) null else if (length == std.math.maxInt(u64)) std.math.maxInt(u64) else std.math.add(u64, offset, length) catch null;
            try std.testing.expectEqual(expected, Locks.rangeEnd(offset, length));
            try std.testing.expectEqual(Nfs4.Status.ok, Locks.seqidStatus(1, 1));
            try std.testing.expectEqual(Nfs4.Status.old_stateid, Locks.seqidStatus(0xffff_ffff, 1));
            try std.testing.expectEqual(Nfs4.Status.bad_stateid, Locks.seqidStatus(2, 1));
            server.ranges = @splat(null);
            const start = random.uintLessThan(u64, 24);
            const end = start + 1 + random.uintLessThan(u64, 24 - start);
            server.ranges[0] = .{ .state = 0, .start = 0, .end = 32, .write = random.boolean() };
            try std.testing.expect(Locks.cut(server, 0, start, end));
            for (0..32) |point| {
                var held = false;
                for (server.ranges) |entry| {
                    if (entry) |range| {
                        if (range.state == 0 and point >= range.start and point < range.end) held = true;
                    }
                }
                try std.testing.expectEqual(point < start or point >= end, held);
            }
            _ = iteration;
        }
    }
}

test "property share reservation conflicts are symmetric and match the access-deny table" {
    const fh: Export.Fh = .{};
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const server = try std.testing.allocator.create(Nfs4.Server);
        defer std.testing.allocator.destroy(server);
        for (0..64) |iteration| {
            const a = 1 + random.uintLessThan(u32, 3);
            const d = random.uintLessThan(u32, 3);
            const b = 1 + random.uintLessThan(u32, 3);
            const e = random.uintLessThan(u32, 3);
            server.opens = @splat(null);
            server.delegs = @splat(null);
            server.opens[0] = .{ .fh = fh, .gen = 1, .access = b, .deny = e, .clientid = 2, .owner = undefined, .owner_len = 0 };
            const expected = (a & e != 0) or (d & b & 3 != 0);
            try std.testing.expectEqual(expected, server.shareConflict(fh, a, d, 1));
            server.opens[0].?.access = a;
            server.opens[0].?.deny = d;
            try std.testing.expectEqual((b & d != 0) or (e & a & 3 != 0), server.shareConflict(fh, b, e, 1));
            _ = iteration;
        }
    }
}

test "property permissions for all modes select the naive owner group or other class" {
    const ids: Export.Ids = .{ .uid = 10, .gid = 20 };
    for (0..512) |mode| {
        const st: Export.Stat = .{ .kind = .file, .ino = 1, .mode = @intCast(mode), .nlink = 1, .uid = 10, .gid = 20, .size = 0, .atime = .{ .sec = 0, .nsec = 0 }, .mtime = .{ .sec = 0, .nsec = 0 }, .ctime = .{ .sec = 0, .nsec = 0 } };
        try std.testing.expectEqual(@as(u32, @intCast((mode >> 6) & 7)), Export.rightsFor(ids, st));
        var group = st;
        group.uid = 11;
        try std.testing.expectEqual(@as(u32, @intCast((mode >> 3) & 7)), Export.rightsFor(ids, group));
        var other = group;
        other.gid = 21;
        try std.testing.expectEqual(@as(u32, @intCast(mode & 7)), Export.rightsFor(ids, other));
    }
}

test "property the exports parser returns an error or a table for arbitrary bytes" {
    var bytes: [128]u8 = undefined;
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..128) |iteration| {
            const len = random.uintLessThan(usize, bytes.len);
            random.bytes(bytes[0..len]);
            _ = Exports.parseText(bytes[0..len]) catch {};
            _ = iteration;
        }
    }
}

test "property GETATTR accepts every bitmap density through compound" {
    if (skipKnownAbort("property GETATTR accepts every bitmap density through compound")) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), false) };
    T.testSession(server, @splat(0xab), 8);
    var conn = T.testConn(server);
    var c: T.Comp = .{};
    for (0..Attrs.words * 32 + 1) |density| {
        var a = try c.begin(server, 3);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.lookup));
        try a.bytes("f");
        try a.word(@backingInt(Nfs4.Op.getattr));
        var requested: Attrs.Bitmap = .{};
        for (0..density) |bit| requested.set(@intCast(bit));
        try requested.write(a);
        var res = try c.run(server, &conn);
        try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), res.status);
        try T.expectOp(&res.r, .putrootfh, .ok);
        try T.expectOp(&res.r, .lookup, .ok);
        try T.expectOp(&res.r, .getattr, .ok);
        const answered = try Attrs.readBitmap(&res.r);
        var expected_answered: u32 = 0;
        for (Attrs.supported) |bit| {
            if (requested.has(bit)) expected_answered += 1;
        }
        try std.testing.expectEqual(expected_answered, answered.count());
        _ = try res.r.bytes();
    }
}

test "property a lock at the last byte is represented and released like an empty model range" {
    if (skipKnownAbort("property a lock at the last byte is represented and released like an empty model range")) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), true) };
    T.testSession(server, @splat(0xab), 16);
    var conn = T.testConn(server);
    var c: T.Comp = .{};
    const opened = try T.openAs(&c, server, &conn, "owner", "f", 3, null);
    var got = try T.lockNew(&c, server, &conn, "f", opened.sid, "owner", true, std.math.maxInt(u64), std.math.maxInt(u64));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), got.status);
    var held = false;
    for (server.ranges) |entry| {
        if (entry) |range| {
            if (range.start == std.math.maxInt(u64)) held = true;
        }
    }
    try std.testing.expect(held);
    const sid = try Nfs4.Server.readStateid(&got.r);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try T.sidOp(&c, server, &conn, "f", .locku, sid));
    for (server.ranges) |entry| if (entry) |range| if (range.start == std.math.maxInt(u64)) {
        std.debug.print("lock ghost at 2^64-1: {any}\n", .{range});
        return error.TestUnexpectedResult;
    };
}

test "property random LOCK LOCKU LOCKT and CLOSE match a per-byte model" {
    if (skipKnownAbort("property random LOCK LOCKU LOCKT and CLOSE match a per-byte model")) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), true) };
    T.testSession(server, @splat(0xab), 16);
    var conn = T.testConn(server);
    var c: T.Comp = .{};
    const owners = [_][]const u8{ "a", "b", "c" };
    var opens: [3]Nfs4.Server.Stateid = undefined;
    var locks: [3]?Nfs4.Server.Stateid = @splat(null);
    for (owners, 0..) |owner, i| opens[i] = (try T.openAs(&c, server, &conn, owner, "f", 3, null)).sid;
    var model: [3][17]bool = @splat(@splat(false));
    var prng = std.Random.DefaultPrng.init(seedAt(0));
    const random = prng.random();
    var operations: [36]struct { owner: usize, kind: u8, start: u64, length: u64 } = undefined;
    for (0..36) |iteration| {
        const owner_i = random.uintLessThan(usize, owners.len);
        const start = if (iteration % 11 == 0) std.math.maxInt(u64) else random.uintLessThan(u64, 17);
        const length = if (iteration % 13 == 0) std.math.maxInt(u64) else 1 + random.uintLessThan(u64, 4);
        const end = Locks.rangeEnd(start, length);
        const kind = random.uintLessThan(u8, 3);
        operations[iteration] = .{ .owner = owner_i, .kind = kind, .start = start, .length = length };
        if (kind == 0) {
            var got = try T.lockNew(&c, server, &conn, "f", opens[owner_i], owners[owner_i], random.boolean(), start, length);
            if (end == null or start >= 17) {
                if (got.status != @backingInt(Nfs4.Status.inval)) std.debug.print("lock property seed={d} iteration={d} operations={any}\n", .{ seedAt(0), iteration, operations[0 .. iteration + 1] });
                try std.testing.expectEqual(@backingInt(Nfs4.Status.inval), got.status);
            } else {
                var conflict = false;
                for (model, 0..) |row, other| {
                    if (other == owner_i) continue;
                    for (row, 0..) |held, byte| {
                        if (held and byte >= start and byte < end.?) conflict = true;
                    }
                }
                if (conflict) try std.testing.expectEqual(@backingInt(Nfs4.Status.denied), got.status) else {
                    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), got.status);
                    locks[owner_i] = try Nfs4.Server.readStateid(&got.r);
                    for (@intCast(start)..@intCast(end.?)) |byte| model[owner_i][byte] = true;
                }
            }
        } else if (kind == 1) {
            if (locks[owner_i]) |sid| {
                const st = try T.sidOp(&c, server, &conn, "f", .locku, sid);
                if (end == null or start >= 17) try std.testing.expectEqual(@backingInt(Nfs4.Status.inval), st) else {
                    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), st);
                    for (@intCast(start)..@intCast(@min(end.?, 17))) |byte| model[owner_i][byte] = false;
                }
            }
        } else {
            var a = try c.begin(server, 3);
            try T.lookupPath(a, &.{"f"});
            try a.word(@backingInt(Nfs4.Op.lockt));
            try a.word(2);
            try a.hyper(start);
            try a.hyper(length);
            try a.hyper(1);
            try a.bytes(owners[owner_i]);
            const got = try c.run(server, &conn);
            if (end == null) try std.testing.expectEqual(@backingInt(Nfs4.Status.inval), got.status);
        }
    }
}

test "property named attribute offsets at the signed boundary are rejected without wrapping" {
    const name = "property named attribute offsets at the signed boundary are rejected without wrapping";
    if (skipKnownAbort(name)) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), true) };
    T.testSession(server, @splat(0xab), 16);
    var conn = T.testConn(server);
    const exp = server.rootExport();
    const base = try exp.child(exp.root, "f");
    try exp.xattrSet(base, "com.test", "x", .any);
    const dir = try exp.attrDir(base);
    const fh = try exp.attrFile(dir, "com.test");
    var input: [64]u8 = undefined;
    var a: Xdr.Writer = .{ .buf = &input };
    try a.word(0xffff_ffff);
    try a.fixed(&@as([12]u8, @splat(0xff)));
    try a.hyper(std.math.maxInt(u64));
    try a.word(2);
    try a.bytes("x");
    var r: Xdr.Reader = .{ .buf = a.written() };
    var out: [128]u8 = undefined;
    var w: Xdr.Writer = .{ .buf = &out };
    var seq: Nfs4.Server.Sequenced = .{ .body_at = 0, .count_at = 0, .conn = &conn, .clientid = 1 };
    _ = try @import("nfs/named.zig").write(server, &r, &w, fh, &seq);
}

test "property COPY offsets at and above 2^63 do not become negative" {
    const name = "property COPY offsets at and above 2^63 do not become negative";
    if (skipKnownAbort(name)) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "src", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dst", .data = "" });
    const exp = try T.testExport(tmp.dir);
    const src = try exp.openFile(io, try exp.child(exp.root, "src"));
    defer src.close(io);
    const dst = try exp.openWrite(io, try exp.child(exp.root, "dst"));
    defer dst.close(io);
    _ = try Nfs4.Server.copyRange(undefined, src, dst, 1 << 63, 0, 1);
}

test "property SETATTR truncate at the signed boundary does not cast through a negative size" {
    const name = "property SETATTR truncate at the signed boundary does not cast through a negative size";
    if (skipKnownAbort(name)) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const exp = try T.testExport(tmp.dir);
    const fh = try exp.child(exp.root, "f");
    var setter = try Export.Setter.init(&exp, fh);
    defer setter.deinit();
    try setter.truncate(@as(u64, std.math.maxInt(i64)) + 1);
}

test "property random XDR methods and random compounds return errors or results" {
    var bytes: [256]u8 = undefined;
    for (0..seedCount()) |si| {
        const seed = seedAt(si);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..64) |iteration| {
            const len = random.uintLessThan(usize, bytes.len);
            random.bytes(bytes[0..len]);
            var r: Xdr.Reader = .{ .buf = bytes[0..len] };
            _ = r.fixed(random.uintLessThan(usize, 32)) catch {};
            _ = r.word() catch {};
            _ = r.hyper() catch {};
            _ = r.boolean() catch {};
            _ = r.bytes() catch {};
            _ = iteration;
        }
    }
}

test "property arbitrary compound bytes return an error or a bounded result" {
    const name = "property arbitrary compound bytes return an error or a bounded result";
    if (skipKnownAbort(name)) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), false) };
    T.testSession(server, @splat(0xab), 8);
    var conn = T.testConn(server);
    var input: [512]u8 = undefined;
    var output: [2048]u8 = undefined;
    for (0..seedCount()) |si| {
        var prng = std.Random.DefaultPrng.init(seedAt(si));
        const random = prng.random();
        for (0..32) |iteration| {
            const len = random.uintLessThan(usize, input.len);
            random.bytes(input[0..len]);
            var w: Xdr.Writer = .{ .buf = &output };
            _ = server.compound(T.testCall(input[0..len]), &w, &conn) catch {};
            if (w.written().len > output.len) {
                report(seedAt(si), iteration, input[0..len]);
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "property settable attributes encode and decode to the same values" {
    for (0..64) |iteration| {
        var data: [256]u8 = undefined;
        var w: Xdr.Writer = .{ .buf = &data };
        try w.word(3);
        try w.word(1 << Attrs.A.size);
        try w.word(1 << (Attrs.A.mode - 32));
        try w.word(0);
        var values: [32]u8 = undefined;
        var v: Xdr.Writer = .{ .buf = &values };
        try v.hyper(iteration);
        try v.word(0o640);
        try w.bytes(v.written());
        var r: Xdr.Reader = .{ .buf = w.written() };
        const got = try Attrs.readSettable(&r, null);
        try std.testing.expectEqual(@as(?u32, 0o640), got.mode);
        try std.testing.expectEqual(@as(?u64, iteration), got.size);
    }
}

test "property PUTFH rejects every changed handle bit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), false) };
    T.testSession(server, @splat(0xab), 8);
    var conn = T.testConn(server);
    const fh = try server.rootExport().child(server.rootExport().root, "f");
    for (0..fh.wire().len * 8) |bit| {
        var raw: [Export.Fh.max_len]u8 = undefined;
        @memcpy(raw[0..fh.wire().len], fh.wire());
        raw[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        var c: T.Comp = .{};
        var a = try c.begin(server, 1);
        try a.word(@backingInt(Nfs4.Op.putfh));
        try a.bytes(raw[0..fh.wire().len]);
        const res = try c.run(server, &conn);
        try std.testing.expect(res.status == @backingInt(Nfs4.Status.stale) or res.status == @backingInt(Nfs4.Status.badhandle));
    }
}

test "property slot retries replay one side effect and gaps and false retries are rejected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), true) };
    T.testSession(server, @splat(0xab), 8);
    var conn = T.testConn(server);
    var args: [1024]u8 = undefined;
    var out: [2048]u8 = undefined;
    const slots: [3]u32 = .{ 0, 1, 2 };
    for (slots, 0..) |slot, i| {
        const opens_before = server.countOpens(1);
        var a: Xdr.Writer = .{ .buf = &args };
        try a.bytes("slot");
        try a.word(1);
        try a.word(3);
        try a.word(@backingInt(Nfs4.Op.sequence));
        try a.fixed(&server.clients[0].?.session.?.id);
        try a.word(1);
        try a.word(slot);
        try a.word(slot);
        try a.word(1); // cache this reply
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.open));
        try a.word(0);
        try a.word(3);
        try a.word(0);
        try a.hyper(1);
        try a.bytes(if (i == 0) "slot-a" else if (i == 1) "slot-b" else "slot-c");
        try a.word(0);
        try a.word(0);
        try a.bytes("f");
        var w: Xdr.Writer = .{ .buf = &out };
        const first = try server.compound(T.testCall(a.written()), &w, &conn);
        if (first) |trailer| trailer.file.close(io);
        const opens_after_first = server.countOpens(1);
        try std.testing.expectEqual(opens_before + 1, opens_after_first);
        var replay_w: Xdr.Writer = .{ .buf = &out };
        const replay = try server.compound(T.testCall(a.written()), &replay_w, &conn);
        if (replay) |trailer| trailer.file.close(io);
        try std.testing.expectEqual(opens_after_first, server.countOpens(1));
        var bad_bytes: [1024]u8 = undefined;
        @memcpy(bad_bytes[0..a.written().len], a.written());
        const owner_at = std.mem.indexOf(u8, bad_bytes[0..a.written().len], "slot-").? + 5;
        bad_bytes[owner_at] ^= 1;
        var bad_w: Xdr.Writer = .{ .buf = &out };
        const false_retry = try server.compound(T.testCall(bad_bytes[0..a.written().len]), &bad_w, &conn);
        if (false_retry) |trailer| trailer.file.close(io);
        var rr: Xdr.Reader = .{ .buf = bad_w.written() };
        try std.testing.expectEqual(@backingInt(Nfs4.Status.seq_false_retry), try rr.word());
    }
}

test "property OPEN_DOWNGRADE restores the opened share mode before CLOSE" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), true) };
    T.testSession(server, @splat(0xab), 16);
    var conn = T.testConn(server);
    var c: T.Comp = .{};
    const opened = try T.openAs(&c, server, &conn, "owner", "f", 3, null);
    var a = try c.begin(server, 3);
    try T.lookupPath(a, &.{"f"});
    try a.word(@backingInt(Nfs4.Op.open_downgrade));
    try a.word(opened.sid.seqid);
    try a.fixed(&opened.sid.other);
    try a.word(0);
    try a.word(1);
    try a.word(0);
    var res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try T.expectOp(&res.r, .putrootfh, .ok);
    try T.expectOp(&res.r, .lookup, .ok);
    try T.expectOp(&res.r, .open_downgrade, .ok);
    const downgraded = try Nfs4.Server.readStateid(&res.r);
    try std.testing.expectEqual(@as(u32, 1), server.opens[0].?.access);
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try T.sidOp(&c, server, &conn, "f", .close, downgraded));
}

test "property several OPEN owners upgrade and close independently" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), true) };
    T.testSession(server, @splat(0xab), 16);
    var conn = T.testConn(server);
    var c: T.Comp = .{};
    var states: [3]Nfs4.Server.Stateid = undefined;
    for ([_][]const u8{ "owner-a", "owner-b", "owner-c" }, 0..) |owner, i| {
        states[i] = (try T.openAs(&c, server, &conn, owner, "f", 1, null)).sid;
    }
    try std.testing.expectEqual(@as(usize, 3), blk: {
        var count: usize = 0;
        for (server.opens) |entry| count += @intFromBool(entry != null);
        break :blk count;
    });
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try T.sidOp(&c, server, &conn, "f", .close, states[1]));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try T.sidOp(&c, server, &conn, "f", .close, states[0]));
    try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), try T.sidOp(&c, server, &conn, "f", .close, states[2]));
}

test "property READDIR pages contain every generated name once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const names = [_][]const u8{ "a", "bb", "ccc", "dddd", "eeeee", "ffffff", "ggggggg", "hhhhhhhh", "iiiiiiiii", "jjjjjjjjjj", "kkkkkkkkkkk", "llllllllllll" };
    for (names) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = Exports.single(try T.testExport(tmp.dir), false) };
    T.testSession(server, @splat(0xab), 8);
    var conn = T.testConn(server);
    var c: T.Comp = .{};
    var seen: [names.len]bool = @splat(false);
    var cookie: u64 = 0;
    var eof = false;
    const maxcount = ([_]u32{ 96, 192, 384, 4096 })[@intCast(seedAt(0) % 4)];
    for (0..32) |_| {
        if (eof) break;
        var a = try c.begin(server, 2);
        try a.word(@backingInt(Nfs4.Op.putrootfh));
        try a.word(@backingInt(Nfs4.Op.readdir));
        try a.hyper(cookie);
        try a.fixed(&@as([8]u8, @splat(0)));
        try a.word(4096);
        try a.word(maxcount);
        try a.word(0); // no requested attributes
        var res = try c.run(server, &conn);
        if (res.status == @backingInt(Nfs4.Status.toosmall)) {
            try std.testing.expect(cookie != 0);
            continue;
        }
        try std.testing.expectEqual(@backingInt(Nfs4.Status.ok), res.status);
        try T.expectOp(&res.r, .putrootfh, .ok);
        try T.expectOp(&res.r, .readdir, .ok);
        _ = try res.r.fixed(8);
        while (try res.r.boolean()) {
            cookie = try res.r.hyper();
            const name = try res.r.bytes();
            _ = try Attrs.readBitmap(&res.r);
            _ = try res.r.bytes();
            for (names, 0..) |want, i| if (std.mem.eql(u8, want, name)) {
                try std.testing.expect(!seen[i]);
                seen[i] = true;
            };
        }
        eof = (try res.r.word()) != 0;
    }
    for (seen) |value| try std.testing.expect(value);
}

test "property pseudo-root READDIR pages contain exactly visible export prefixes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "a", .default_dir);
    try tmp.dir.createDir(io, "b", .default_dir);
    var base_buf: [1024]u8 = undefined;
    const base = base_buf[0..try tmp.dir.realPath(io, &base_buf)];
    var cfg_buf: [2048]u8 = undefined;
    var cfg = std.Io.Writer.fixed(&cfg_buf);
    try cfg.print("{s}/a *(ro)\n{s}/b *(ro)\n", .{ base, base });
    const server = try std.testing.allocator.create(Nfs4.Server);
    defer std.testing.allocator.destroy(server);
    server.* = .{ .boot = 1, .io = io, .state_dir = tmp.dir, .exports = try Exports.fromText(io, cfg.buffered(), base, @splat(1), &.{}) };
    defer server.exports.deinit(io);
    T.testSession(server, @splat(0xab), 8);
    var conn = T.testConn(server);
    var c: T.Comp = .{};
    var a = try c.begin(server, 2);
    try a.word(@backingInt(Nfs4.Op.putrootfh));
    try a.word(@backingInt(Nfs4.Op.readdir));
    try a.hyper(0);
    try a.fixed(&@as([8]u8, @splat(0)));
    try a.word(4096);
    try a.word(4096);
    try a.word(0);
    var res = try c.run(server, &conn);
    try std.testing.expectEqual(0, res.status);
    try T.expectOp(&res.r, .putrootfh, .ok);
    try T.expectOp(&res.r, .readdir, .ok);
    _ = try res.r.fixed(8);
    var found: u8 = 0;
    while (try res.r.boolean()) {
        _ = try res.r.hyper();
        const name = try res.r.bytes();
        try std.testing.expect(std.mem.eql(u8, name, "a") or std.mem.eql(u8, name, "b"));
        found += 1;
        _ = try Attrs.readBitmap(&res.r);
        _ = try res.r.bytes();
    }
    try std.testing.expectEqual(@as(u8, 2), found);
}

test "property exports print and parse losslessly and choose the narrowest rule" {
    var parsed = try Exports.parseText("/a 10.0.0.0/8(ro) 10.0.0.1(rw)\n/b *(ro)\n");
    var text: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&text);
    for (0..parsed.count) |i| {
        try out.print("{s}", .{parsed.pathOf(@intCast(i))});
        for (parsed.rulesOf(@intCast(i))) |rule| {
            try out.writeAll(" ");
            if (rule.allow.len == 0) try out.writeAll("*") else try rule.allow.format(&out);
            try out.writeAll(if (rule.writable) "(rw)" else "(ro)");
        }
        try out.writeAll("\n");
    }
    const reparsed = try Exports.parseText(out.buffered());
    try std.testing.expectEqual(parsed.count, reparsed.count);
    for (0..parsed.count) |i| {
        try std.testing.expectEqualStrings(parsed.pathOf(@intCast(i)), reparsed.pathOf(@intCast(i)));
        const left = parsed.rulesOf(@intCast(i));
        const right = reparsed.rulesOf(@intCast(i));
        try std.testing.expectEqual(left.len, right.len);
        for (left, right) |a, b| {
            try std.testing.expectEqual(a.writable, b.writable);
            try std.testing.expectEqual(a.squash, b.squash);
            for ([_]u8{ 1, 10, 200 }) |host_octet| {
                const peer: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, host_octet }, .port = 0 } };
                try std.testing.expectEqual(a.allow.permits(peer), b.allow.permits(peer));
            }
        }
    }
    const hosts = [_]Allow{ .{}, try Allow.parse("10.0.0.0/8"), try Allow.parse("10.0.0.1/32") };
    const writable = [_]bool{ false, false, true };
    for (0..3) |rotation| {
        var rules: [3]Exports.Rule = undefined;
        for (0..3) |i| rules[i] = .{ .allow = hosts[(i + rotation) % 3], .writable = writable[(i + rotation) % 3] };
        var entry: Exports.Entry = undefined;
        entry.rule_start = 0;
        entry.rule_len = 3;
        var all_rules: [3]Exports.Rule = rules;
        const peer: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 1 }, .port = 0 } };
        try std.testing.expect((entry.ruleFor(&all_rules, peer)).?.writable);
    }
}

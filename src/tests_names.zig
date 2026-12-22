//! The MNT and ACC rows of docs/qa/scenarios.md that the wire cannot reach: how the exports table maps paths and hosts.
const std = @import("std");
const Io = std.Io;
const Export = @import("export.zig");
const Exports = @import("exports.zig");

fn host(d: u8) Io.net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ 192, 168, 88, d }, .port = 700 } };
}

test "MNT-10: exports all below BARGE_DIR are seen relative to it; with one outside, every one at its full path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "T", "T/a", "T/b", "T/b/c", "T-x" }) |d| try tmp.dir.createDir(io, d, .default_dir);
    var base_buf: [1024]u8 = undefined;
    const base = base_buf[0..try tmp.dir.realPath(io, &base_buf)];

    for ([_]struct { tree: []const u8, exports: []const []const u8, relative: bool }{
        .{ .tree = "T", .exports = &.{ "T/a", "T/b/c" }, .relative = true },
        .{ .tree = "T/", .exports = &.{ "T/a", "T/b/c" }, .relative = true },
        .{ .tree = "T", .exports = &.{ "T/a", "T/b/c", "T-x" }, .relative = false }, // T-x only shares T's first letters
        .{ .tree = "T/b", .exports = &.{ "T/a", "T/b/c" }, .relative = false },
    }) |case| {
        var tree_buf: [1100]u8 = undefined;
        const tree = try std.fmt.bufPrint(&tree_buf, "{s}/{s}", .{ base, case.tree });
        var text_buf: [4096]u8 = undefined;
        var text: Io.Writer = .fixed(&text_buf);
        for (case.exports) |e| try text.print("\"{s}/{s}\" *(ro)\n", .{ base, e });
        var table = try Exports.fromText(io, text.buffered(), tree, @splat(1), &.{});
        defer table.deinit(io);
        for (case.exports, 0..) |e, i| {
            var want_buf: [1100]u8 = undefined;
            const want = if (case.relative) e["T/".len..] else try std.fmt.bufPrint(&want_buf, "{s}/{s}", .{ base[1..], e });
            try std.testing.expectEqualStrings(want, table.nfsPath(@intCast(i)));
        }
    }
}

test "ACC-10: the narrowest rule that matches a host decides rw and ids, wherever it stands; no rule is ACCESS on LOOKUP and PUTFH" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "x", .default_dir);
    var base_buf: [1024]u8 = undefined;
    const base = base_buf[0..try tmp.dir.realPath(io, &base_buf)];
    const one = "192.168.88.10(rw,all_squash,anonuid=1,anongid=1)";
    const net = "192.168.88.0/24(ro,all_squash,anonuid=2,anongid=2)";
    const all = "*(rw,all_squash,anonuid=3,anongid=3)";

    const Want = struct { host: u8, rw: bool, uid: ?u32 };
    for ([_]struct { rules: []const []const u8, want: []const Want }{
        .{ .rules = &.{ one, net, all }, .want = &.{ .{ .host = 10, .rw = true, .uid = 1 }, .{ .host = 11, .rw = false, .uid = 2 } } },
        .{ .rules = &.{ all, net, one }, .want = &.{ .{ .host = 10, .rw = true, .uid = 1 }, .{ .host = 11, .rw = false, .uid = 2 } } },
        .{ .rules = &.{ net, all, one }, .want = &.{ .{ .host = 10, .rw = true, .uid = 1 }, .{ .host = 11, .rw = false, .uid = 2 } } },
        .{ .rules = &.{ net, one }, .want = &.{ .{ .host = 10, .rw = true, .uid = 1 }, .{ .host = 11, .rw = false, .uid = 2 } } },
        .{ .rules = &.{ all, one }, .want = &.{ .{ .host = 10, .rw = true, .uid = 1 }, .{ .host = 11, .rw = true, .uid = 3 } } },
        .{ .rules = &.{one}, .want = &.{ .{ .host = 10, .rw = true, .uid = 1 }, .{ .host = 11, .rw = false, .uid = null } } },
    }) |case| {
        var text_buf: [2048]u8 = undefined;
        var text: Io.Writer = .fixed(&text_buf);
        try text.print("\"{s}/x\"", .{base});
        for (case.rules) |r| try text.print(" {s}", .{r});
        var table = try Exports.fromText(io, text.buffered(), base, @splat(1), &.{});
        defer table.deinit(io);
        const root = table.entries[0].exp.root;
        for (case.want) |want| {
            const uid = want.uid orelse {
                try std.testing.expectError(error.Access, table.viewFor(root, host(want.host))); // PUTFH
                try std.testing.expect(table.pseudoLookup(0, "x", host(want.host)) == .access); // LOOKUP
                continue;
            };
            const view = try table.viewFor(root, host(want.host));
            try std.testing.expectEqual(want.rw, view.writable);
            try std.testing.expectEqual(Export.Ids{ .uid = uid, .gid = uid }, view.squash.?);
            try std.testing.expect(table.pseudoLookup(0, "x", host(want.host)) == .fh);
        }
    }
}

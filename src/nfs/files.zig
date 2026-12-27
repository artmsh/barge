//! Metadata, directory listings, READ, WRITE, COMMIT and COPY.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const Xdr = @import("../xdr.zig");
const Export = @import("../export.zig");
const Exports = @import("../exports.zig");
const Attrs = @import("attributes.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const Status = protocol.Status;
const Sequenced = Server.Sequenced;
const result = @import("compound.zig").result;
const fsStatus = @import("compound.zig").fsStatus;
const named = @import("named.zig");
const resolve = @import("opens.zig").resolve;
const readStateid = @import("opens.zig").readStateid;
const extended = @import("extended.zig");

/// A concurrent replacement can unlink a file after PUTFH validated it.
/// Only a descriptor held by our own state keeps that handle live.
fn metadata(s: *Server, fh: Export.Fh, peer: ?Io.net.IpAddress) !Export.Stat {
    const st = try named.statFh(s, fh, peer);
    if (st.nlink == 0 and !fh.isPseudo()) {
        s.hold();
        defer s.release();
        if (!s.holdsHandle(fh)) return error.Stale;
    }
    return st;
}

pub fn getattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, peer: ?Io.net.IpAddress) !Status {
    const requested = try Attrs.readBitmap(r);
    const fh = current orelse return result(w, .getattr, .nofilehandle);
    const view = s.exports.viewFor(fh, peer) catch |err| return result(w, .getattr, fsStatus(err));
    var st = metadata(s, fh, peer) catch |err| {
        log("  GETATTR \"{s}\" -> {t}", .{ fh.label(), err });
        return result(w, .getattr, if (err == error.Access) .access else if (err == error.Stale) .stale else .noent);
    };
    const fs = fsFor(view, requested);
    if (requested.has(Attrs.A.named_attr)) st.has_named = named.hasNamed(s, fh);
    _ = try result(w, .getattr, .ok);
    const written = try Attrs.write(w, requested, fh, st, fs, s.limits);
    log("  GETATTR \"{s}\": {d} of {d} requested attributes", .{ fh.label(), written, requested.count() });
    return .ok;
}

/// VERIFY and NVERIFY (RFC 8881 §18.31, §18.15): the given fattr4
/// against the one GETATTR would answer for the same bitmap, byte for
/// byte. The macOS client puts an NVERIFY of the named attribute's
/// change in every xattr read, and gives up on the whole compound when
/// it is NOTSUPP.
pub fn verify(s: *Server, op: protocol.Op, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, peer: ?Io.net.IpAddress) !Status {
    const requested = try Attrs.readBitmap(r);
    const given = try r.bytes();
    const fh = current orelse return result(w, op, .nofilehandle);
    for (0..Attrs.words * 32) |i| {
        const bit: u8 = @intCast(i);
        if (!requested.has(bit)) continue;
        // rdattr_error and the write-only ones cannot be compared (§18.31.3)
        if (bit == 11 or std.mem.indexOfScalar(u8, &Attrs.write_only, bit) != null) return result(w, op, .inval);
        if (std.mem.indexOfScalar(u8, &Attrs.supported, bit) == null) return result(w, op, .attrnotsupp);
    }
    const view = s.exports.viewFor(fh, peer) catch |err| return result(w, op, fsStatus(err));
    var st = metadata(s, fh, peer) catch |err| {
        log("  {t} \"{s}\" -> {t}", .{ op, fh.label(), err });
        return result(w, op, if (err == error.Access) .access else if (err == error.Stale) .stale else .noent);
    };
    if (requested.has(Attrs.A.named_attr)) st.has_named = named.hasNamed(s, fh);
    const fs = fsFor(view, requested);
    var scratch: [1024]u8 = undefined;
    var v: Xdr.Writer = .{ .buf = &scratch };
    for (Attrs.supported) |bit| {
        if (requested.has(bit)) try Attrs.value(&v, bit, fh, st, fs, s.limits);
    }
    const same = std.mem.eql(u8, v.written(), given);
    const status: Status = switch (op) {
        .verify => if (same) .ok else .not_same,
        else => if (same) .same else .ok,
    };
    log("  {t} \"{s}\": {d} attributes {s} -> {t}", .{ op, fh.label(), requested.count(), if (same) "match" else "differ", status });
    return result(w, op, status);
}

/// The filesystem's numbers, when the bitmap asks for one of them (fsid always carries the export index).
fn fsForExp(exp: *const Export, requested: Attrs.Bitmap) Export.StatFs {
    const id = @as(u64, exp.index) + 1;
    if (!Attrs.wantsFs(requested)) return .{ .id = id };
    var fs = exp.statfs() catch |err| {
        log("  statfs -> {t}", .{err});
        return .{ .id = id };
    };
    fs.id = id;
    return fs;
}

fn fsFor(view: Exports.View, requested: Attrs.Bitmap) Export.StatFs {
    const exp = view.exp orelse return .{ .id = 0 };
    return fsForExp(exp, requested);
}

pub fn accessOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, peer: ?Io.net.IpAddress) !Status {
    const asked = try r.word();
    const fh = current orelse return result(w, .access, .nofilehandle);
    const view = s.exports.viewFor(fh, peer) catch |err| return result(w, .access, fsStatus(err));
    const st = metadata(s, fh, peer) catch |err| return result(w, .access, if (err == error.Access) .access else if (err == error.Stale) .stale else .noent);
    // The squashed client's class of the mode decides (barge's own ids
    // with no squash); the write rights only on a writable export.
    const may = view.rights(st);
    var rights: u32 = 0;
    if (may & 4 != 0) rights |= Attrs.access_read;
    if (may & 1 != 0) rights |= if (st.kind == .directory or st.kind == .attrdir) Attrs.access_lookup else Attrs.access_execute;
    if (view.writable and may & 2 != 0) rights |= Attrs.access_modify | Attrs.access_extend | Attrs.access_delete;
    const granted = asked & rights;
    log("  ACCESS \"{s}\" asked 0x{x:0>2} -> 0x{x:0>2}", .{ fh.label(), asked, granted });
    _ = try result(w, .access, .ok);
    try w.word(asked & Attrs.access_all);
    try w.word(granted);
    return .ok;
}

pub fn readdir(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, peer: ?Io.net.IpAddress) !Status {
    const cookie = try r.hyper();
    _ = try r.fixed(8); // cookieverf, ignored: our cookies are the directory's own offsets
    const dircount = try r.word();
    const maxcount = try r.word();
    const requested = try Attrs.readBitmap(r);
    const fh = current orelse return result(w, .readdir, .nofilehandle);
    const view = s.exports.viewFor(fh, peer) catch |err| return result(w, .readdir, fsStatus(err));
    if (cookie == 1 or cookie == 2) return result(w, .readdir, .bad_cookie);
    log("  READDIR \"{s}\" from cookie {d}, dircount {d} maxcount {d}", .{ fh.label(), cookie, dircount, maxcount });
    if (view.pseudo_node) |nid| return readdirPseudo(s, w, nid, fh, cookie, maxcount, requested, peer);

    const exp = view.exp.?;
    var dir = exp.open(s.io, fh) catch |err| {
        log("    -> {t}", .{err});
        return result(w, .readdir, switch (err) {
            error.NotDir => .notdir,
            error.Access => .access,
            error.Stale => .stale,
            else => .noent,
        });
    };
    defer dir.close(s.io);
    const dir_st = Export.statAt(dir.handle, "") catch |err| return result(w, .readdir, fsStatus(err));
    if (refusesView(view, .readdir, fh, dir_st, 4)) return result(w, .readdir, .access);

    var l: Lister = .{ .s = s, .w = w, .view = view, .peer = peer, .dir = dir.handle, .fh = fh, .requested = requested, .fs = fsFor(view, requested), .start = w.pos, .maxcount = maxcount };
    _ = try result(w, .readdir, .ok);
    try w.fixed(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 }); // cookieverf
    var eof = true;
    if (builtin.os.tag == .linux) {
        // The cookie is the entry's d_off, the filesystem's own position
        // for the entry after it (ext4: a hash of the name). A position
        // counted by barge would shift under a client that removes what
        // it lists (rm -r), and the next READDIR would skip entries.
        const linux = std.os.linux;
        if (cookie != 0) {
            var at: i64 = 0;
            const rc = if (@sizeOf(usize) == 4) linux.llseek(dir.handle, @bitCast(cookie), &at, linux.SEEK.SET) else linux.lseek(dir.handle, @bitCast(cookie), linux.SEEK.SET);
            if (linux.errno(rc) != .SUCCESS) return l.fail(.bad_cookie);
        }
        var buf: [8192]u8 align(8) = undefined;
        outer: while (true) {
            const n = linux.getdents64(dir.handle, &buf, buf.len);
            if (linux.errno(n) != .SUCCESS) return l.fail(.io);
            if (n == 0) break;
            var at: usize = 0;
            while (at < n) {
                const rec = at;
                const d: *align(1) const linux.dirent64 = @ptrCast(&buf[rec]);
                at += d.reclen;
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[rec + @offsetOf(linux.dirent64, "name")])), 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                switch (try l.add(name, d.off)) {
                    .listed, .gone => {},
                    .full => {
                        eof = false;
                        break :outer;
                    },
                    .failed => |status| return l.fail(status),
                }
            }
        }
    } else {
        var it = dir.iterate();
        var position: u64 = 3; // 0 starts over; 1 and 2 are reserved by the spec
        while (try it.next(s.io)) |entry| : (position += 1) {
            if (position <= cookie) continue;
            switch (try l.add(entry.name, position)) {
                .listed, .gone => {},
                .full => {
                    eof = false;
                    break;
                },
                .failed => |status| return l.fail(status),
            }
        }
    }
    if (!eof and l.listed == 0) return l.fail(.toosmall);
    try w.word(0); // no more entries
    try w.word(@intFromBool(eof));
    log("    {d} entries, eof={}", .{ l.listed, eof });
    return .ok;
}

fn readdirPseudo(
    s: *Server,
    w: *Xdr.Writer,
    nid: u16,
    fh: Export.Fh,
    cookie: u64,
    maxcount: u32,
    requested: Attrs.Bitmap,
    peer: ?Io.net.IpAddress,
) !Status {
    const start = w.pos;
    _ = try result(w, .readdir, .ok);
    try w.fixed(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 });
    var listed: u32 = 0;
    var eof = true;
    var cid = s.exports.nodes[nid].first_child;
    var pos: u64 = 0;
    while (cid) |i| {
        const ch = s.exports.children[i];
        cid = ch.next;
        const entry_cookie = 3 + pos;
        pos += 1;
        if (entry_cookie <= cookie or !s.exports.childVisible(i, peer)) continue;
        const name = s.exports.childName(i);
        var child_fh: Export.Fh = undefined;
        var described: Export.Stat = undefined;
        var child_fs: Export.StatFs = .{ .id = 0 };
        var err_status: ?Status = null;
        switch (ch.target) {
            .node => |sub| {
                child_fh = s.exports.pseudoFh(sub);
                described = s.exports.pseudoStat(sub, peer, s.boot);
            },
            .exp => |ei| {
                const entry = &s.exports.entries[ei];
                child_fh = entry.exp.root;
                child_fh.setLabel(fh.label(), name);
                if (entry.exp.stat(s.io, entry.exp.root)) |st| {
                    described = st;
                    described.mounted_ino = Exports.pseudoChildMountedId(nid, entry_cookie);
                    if (requested.has(Attrs.A.named_attr)) described.has_named = named.hasNamed(s, child_fh);
                    child_fs = fsForExp(&entry.exp, requested);
                } else |err| {
                    err_status = switch (err) {
                        error.Access => .access,
                        else => .serverfault,
                    };
                }
            },
        }
        const mark = w.pos;
        try w.word(1);
        try w.hyper(entry_cookie);
        try w.bytes(name);
        if (err_status) |status| {
            if (!requested.has(Attrs.A.rdattr_error)) {
                w.pos = start;
                return result(w, .readdir, status);
            }
            try Attrs.writeError(w, status);
        } else {
            _ = try Attrs.write(w, requested, child_fh, described, child_fs, s.limits);
        }
        if (w.pos - start > maxcount) {
            w.pos = mark;
            eof = false;
            break;
        }
        listed += 1;
    }
    if (!eof and listed == 0) {
        w.pos = start;
        return result(w, .readdir, .toosmall);
    }
    try w.word(0);
    try w.word(@intFromBool(eof));
    log("    {d} pseudo entries, eof={}", .{ listed, eof });
    return .ok;
}

/// One READDIR reply being filled, an entry at a time.
const Lister = struct {
    s: *Server,
    w: *Xdr.Writer,
    view: Exports.View,
    peer: ?Io.net.IpAddress,
    dir: i32,
    fh: Export.Fh,
    requested: Attrs.Bitmap,
    fs: Export.StatFs,
    start: usize,
    maxcount: u32,
    listed: u32 = 0,

    const Added = union(enum) { listed, gone, full, failed: Status };

    /// The whole READDIR fails: the reply goes back to where it started.
    fn fail(l: *Lister, status: Status) !Status {
        l.w.pos = l.start;
        return result(l.w, .readdir, status);
    }

    fn add(l: *Lister, name: []const u8, cookie: u64) !Added {
        const w = l.w;
        const mark = w.pos;
        try w.word(1); // another entry follows
        try w.hyper(cookie);
        try w.bytes(name);
        var child_fs = l.fs;
        const failed: ?Status = entry: {
            var z: [256]u8 = undefined;
            if (name.len >= z.len) break :entry .nametoolong;
            @memcpy(z[0..name.len], name);
            z[name.len] = 0;
            const st = Export.statAt(l.dir, @ptrCast(&z)) catch |err| switch (err) {
                error.NoEnt, error.NotDir => { // gone since the listing saw it
                    w.pos = mark;
                    return .gone;
                },
                error.Access => break :entry .access,
                else => break :entry .serverfault,
            };
            const exp = l.view.exp.?;
            var child: Export.Fh = undefined;
            var described = st;
            if (l.s.exports.nestedAt(exp.index, st)) |sub| {
                child = l.s.exports.nestedFh(sub, l.peer) orelse break :entry .access;
                if (l.s.exports.pseudoNode(child)) |nid| {
                    described = l.s.exports.pseudoStat(nid, l.peer, l.s.boot);
                    child_fs = .{ .id = 0 };
                } else described = sub.exp.stat(l.s.io, sub.exp.root) catch |err| switch (err) {
                    error.NoEnt, error.NotDir => {
                        w.pos = mark;
                        return .gone;
                    },
                    error.Access => break :entry .access,
                    else => break :entry .serverfault,
                };
                described.mounted_ino = Exports.nestedMountedId(sub.exp.index);
                if (!child.isPseudo()) child_fs = fsForExp(&sub.exp, l.requested);
            } else {
                child = exp.handleAt(l.dir, @ptrCast(&z)) catch |err| switch (err) {
                    error.NoEnt, error.NotDir => {
                        w.pos = mark;
                        return .gone;
                    },
                    error.Access => break :entry .access,
                    else => break :entry .serverfault,
                };
            }
            child.setLabel(l.fh.label(), name);
            if (l.requested.has(Attrs.A.named_attr)) described.has_named = named.hasNamed(l.s, child);
            _ = try Attrs.write(w, l.requested, child, described, child_fs, l.s.limits);
            break :entry null;
        };
        if (failed) |status| {
            log("    \"{s}\" -> {t}", .{ name, status });
            // Nowhere to put the error, so the whole READDIR fails, with
            // an error READDIR may return (RFC 8881 §15.2).
            if (!l.requested.has(Attrs.A.rdattr_error)) return .{ .failed = if (status == .nametoolong) .serverfault else status };
            try Attrs.writeError(w, status);
        }
        if (w.pos - l.start > l.maxcount) {
            w.pos = mark;
            return .full;
        }
        l.listed += 1;
        return .listed;
    }
};

pub fn read(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    const asked = try r.word();
    const fh = current orelse return result(w, .read, .nofilehandle);
    const view = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, .read, fsStatus(err));
    const sid = resolve(given, seq) orelse {
        log("  READ \"{s}\" with the current stateid, when nothing in this compound returned one -> bad_stateid", .{fh.label()});
        return result(w, .read, .bad_stateid);
    };
    const anonymous = sid.seqid == 0 and std.mem.allEqual(u8, &sid.other, 0);
    const bypass = sid.seqid == 0xffff_ffff and std.mem.allEqual(u8, &sid.other, 0xff);
    s.hold();
    const held = s.ioOpen(sid, fh, seq.clientid);
    const deleg = if (held == null) s.findDeleg(sid, fh, seq.clientid) else .none;
    const generation: Status = if (held) |h| h.status else .ok;
    s.release();
    if (generation != .ok) {
        log("  READ \"{s}\" with seqid {d} of an open that has moved on -> {t}", .{ fh.label(), sid.seqid, generation });
        return result(w, .read, generation);
    }
    if (!anonymous and !bypass and held == null) switch (deleg) {
        .active => {},
        .revoked => {
            log("  READ \"{s}\" with a revoked delegation -> deleg_revoked", .{fh.label()});
            return result(w, .read, .deleg_revoked);
        },
        .none => {
            var what_buf: [160]u8 = undefined;
            s.hold();
            const what = s.stateidWhat(sid, &what_buf);
            s.release();
            log("  READ \"{s}\" with a stateid that is not ours, or not this client's ({s}) -> bad_stateid", .{ fh.label(), what });
            return result(w, .read, .bad_stateid);
        },
    };
    if (extended.specialRead(s, sid, fh, seq.clientid)) |special| if (special != .ok) {
        log("  READ \"{s}\" with the anonymous stateid -> {t}", .{ fh.label(), special });
        return result(w, .read, special);
    };
    const exp = view.exp orelse return result(w, .read, .isdir);
    var file = exp.openFile(s.io, fh) catch |err| {
        log("  READ \"{s}\" -> {t}", .{ fh.label(), err });
        // a symlink opened by handle without O_PATH is ELOOP
        const st: Status = switch (err) {
            error.Access => .access,
            error.Stale => .stale,
            error.Symlink => .symlink,
            // not NOENT: the handle names a file that exists (#31)
            else => fsStatus(err),
        };
        return result(w, .read, st);
    };
    defer if (seq.trailer == null) file.close(s.io); // else the connection closes it, once sent
    const st = Export.statAt(file.handle, "") catch return result(w, .read, .noent);
    if (st.kind != .file) return result(w, .read, if (st.kind == .directory) .isdir else .wrong_type);
    // for an open stateid too, as nfsd's nfs4_check_file asks on every
    // READ: the owner passes even if the mode changed since the OPEN
    if (refusesDataView(view, .read, fh, st, 4)) return result(w, .read, .access);
    const count: u32 = @min(asked, s.limits.max_response - 4096);
    const left = st.size -| offset; // 0 at or past the end, however far: OK, no data and eof (§18.22.3)
    if (seq.last_op and !seq.cachethis) {
        // The reply ends with this operation and nobody will ask for it
        // again, so the bytes need not pass through the buffer at all.
        // No more of them than the session's reply has room for: a short
        // READ, and the client asks for the rest.
        const room = (w.room().len -| 16) & ~@as(usize, 3); // behind operation, status, eof and length
        const have: u32 = @intCast(@min(count, left, room));
        if (have == 0 and @min(count, left) > 0) return error.NoSpace;
        const eof = have == left;
        _ = try result(w, .read, .ok);
        try w.word(@intFromBool(eof));
        try w.word(have);
        // nothing to send is no trailer: Darwin's sendfile takes a length of 0 for the rest of the file
        if (have > 0) seq.trailer = .{ .file = file, .offset = offset, .count = have, .slot = seq.slot, .session = seq.sessionid };
        log("  READ \"{s}\" offset {d} count {d} -> {d} bytes from the file, eof={}", .{ fh.label(), offset, asked, have, eof });
        return .ok;
    }
    const start = w.pos;
    _ = try result(w, .read, .ok);
    const eof_at = try w.hole();
    const len_at = try w.hole();
    const room = w.room();
    const want: usize = @intCast(@min(count, left));
    if (room.len < std.mem.alignForward(usize, want, 4)) return error.NoSpace;
    const n = if (want == 0) 0 else file.readPositionalAll(s.io, room[0..want], offset) catch |err| {
        log("  READ \"{s}\" -> {t}", .{ fh.label(), err });
        w.pos = start;
        return result(w, .read, fsStatus(err));
    };
    try w.advance(n);
    const eof = n == left;
    w.patch(eof_at, @intFromBool(eof));
    w.patch(len_at, @intCast(n));
    log("  READ \"{s}\" offset {d} count {d} -> {d} bytes, eof={}", .{ fh.label(), offset, asked, n, eof });
    return .ok;
}

/// #14: what nfsd_permission asks on every read path, so a client that
/// skips ACCESS, as barge's own clients do when they read with the
/// anonymous stateid, reads no more than a kernel client may. OPEN and
/// ACCESS asked already. LOOKUP and LOOKUPP (search on the directory),
/// READDIR (read on it) and named attributes (read on their file) ask
/// here; the squashed client's class of the mode decides (Export.rights),
/// and with no squash barge's own ids may read whatever a mode bit lets
/// someone read. `want`: 4 read, 1 search.
pub fn refusesView(v: Exports.View, op: protocol.Op, fh: Export.Fh, st: Export.Stat, want: u32) bool {
    if (v.rights(st) & want == want) return false;
    log("  {t} \"{s}\": mode {o} owner {d}:{d} gives no {s} -> access", .{ op, fh.label(), st.mode & 0o7777, st.uid, st.gid, if (want == 1) "search" else "read" });
    return true;
}

/// The data operations on a file's bytes, READ and the COPY source here
/// and the RFC 7862 ones in extended.zig: the owner passes whatever the
/// mode, and a read passes on the execute bit too (Export.mayData).
/// `want`: 4 read, 2 write.
pub fn refusesDataView(v: Exports.View, op: protocol.Op, fh: Export.Fh, st: Export.Stat, want: u32) bool {
    if (v.mayData(st, want)) return false;
    log("  {t} \"{s}\": mode {o} owner {d}:{d} gives no {s} -> access", .{ op, fh.label(), st.mode & 0o7777, st.uid, st.gid, if (want == 2) "write" else "read or execute" });
    return true;
}

/// §8.2.1, §18.32.3: eight bytes that change when the server reboots, or
/// when data a client was told is written may not have reached the disk,
/// so a client can tell whether its UNSTABLE writes survived. barge's boot
/// second, then how many writes, copies and syncs have failed since.
pub fn writeVerf(s: *Server) [8]u8 {
    var v: [8]u8 = undefined;
    std.mem.writeInt(u32, v[0..4], @truncate(s.boot), .big);
    std.mem.writeInt(u32, v[4..8], s.write_failures.load(.acquire), .big);
    return v;
}

/// The status for a WRITE, COPY or sync that failed. Unless the failure
/// says nothing about the disk (a lease being broken, a file gone), what
/// earlier UNSTABLE writes left in the page cache may be lost as well, so
/// the write verifier moves on, as nfsd's commit_reset_write_verifier
/// does, and the client sends that data again rather than trust a COMMIT.
fn dataFailed(s: *Server, op: protocol.Op, fh: Export.Fh, err: anyerror) Status {
    const status = fsStatus(err);
    switch (status) {
        .delay, .stale => {},
        else => _ = s.write_failures.fetchAdd(1, .acq_rel),
    }
    log("  {t} \"{s}\" failed: {t} -> {t}", .{ op, fh.label(), err, status });
    return status;
}

fn split64(v: u64) [2]u32 {
    const lo: u32 = @truncate(v);
    const hi: u32 = @truncate(v >> 32);
    return if (comptime builtin.cpu.arch.endian() == .little) .{ lo, hi } else .{ hi, lo };
}

/// Linux SYNC_FILE_RANGE_WRITE: start asynchronous writeback of dirty
/// pages in [offset, offset + len) without waiting for completion (#30).
pub fn startWriteback(fd: i32, offset: u64, len: u64) !void {
    if (comptime builtin.os.tag != .linux) return;
    if (len == 0) return;
    if (offset > std.math.maxInt(i64) or len > std.math.maxInt(i64) - offset) return error.Invalid;
    const linux = std.os.linux;
    const sync_file_range_write: u32 = 2; // SYNC_FILE_RANGE_WRITE
    const rc: usize = if (comptime builtin.cpu.arch.isArm()) blk: {
        // ARM32 EABI (syscall 341): sys_arm_sync_file_range(fd, flags, off, len)
        // puts flags before off/len so both 64-bit args stay in aligned pairs.
        const off = split64(offset);
        const n = split64(len);
        break :blk linux.syscall6(.sync_file_range, @as(u32, @bitCast(fd)), sync_file_range_write, off[0], off[1], n[0], n[1]);
    } else if (comptime @sizeOf(usize) == 8)
        // 64-bit Linux: sync_file_range(fd, off, len, flags)
        linux.syscall4(.sync_file_range, @as(u32, @bitCast(fd)), offset, len, sync_file_range_write)
    else
        @compileError("unsupported 32-bit Linux target for sync_file_range");
    const e = linux.errno(rc);
    if (e == .NOSYS or e == .OPNOTSUPP) return error.Unsupported;
    try Export.check(e);
}

/// WRITE (§18.32): the bytes a client sends land in the file the stateid
/// opened for write. Every client writes this way; vcopy also uses it as the
/// baseline that moves data through the client, against COPY, which does
/// not. Refused unless the export is writable.
pub fn writeOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    const stable = try r.word(); // stable_how4: UNSTABLE 0, DATA_SYNC 1, FILE_SYNC 2
    const data = try r.bytes();
    const fh = current orelse return result(w, .write, .nofilehandle);
    const view = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, .write, fsStatus(err));
    if (!view.writable or view.isPseudo()) {
        log("  WRITE \"{s}\" on a read-only export -> rofs", .{fh.label()});
        return result(w, .write, .rofs);
    }
    const exp = view.exp.?;
    const sid = resolve(given, seq) orelse return result(w, .write, .bad_stateid);
    if (extended.specialWrite(s, sid, fh, seq.clientid)) |special| {
        if (special != .ok) {
            log("  WRITE \"{s}\" with a special stateid -> {t}", .{ fh.label(), special });
            return result(w, .write, special);
        }
        // no open asked for write access: the data check ALLOCATE makes
        const st = exp.stat(s.io, fh) catch |err| return result(w, .write, fsStatus(err));
        if (st.kind == .directory) return result(w, .write, .isdir);
        if (st.kind != .file) return result(w, .write, .inval);
        if (refusesDataView(view, .write, fh, st, 2)) return result(w, .write, .access);
        return writeData(s, w, view, fh, seq, offset, stable, data);
    }
    var what_buf: [160]u8 = undefined;
    s.hold();
    const held = s.ioOpen(sid, fh, seq.clientid);
    const may_write = if (held) |h| (s.opens[h.slot].?.access & 0x2 != 0) else false;
    const what = if (held == null) s.stateidWhat(sid, &what_buf) else "";
    s.release();
    const h = held orelse {
        log("  WRITE \"{s}\" with a stateid that is not an open or lock of this client's ({s}) -> bad_stateid", .{ fh.label(), what });
        return result(w, .write, .bad_stateid);
    };
    if (h.status != .ok) {
        log("  WRITE \"{s}\" with seqid {d} -> {t}", .{ fh.label(), sid.seqid, h.status });
        return result(w, .write, h.status);
    }
    if (!may_write) {
        // §8.2.5: a valid stateid whose open did not ask for write
        log("  WRITE \"{s}\" with a stateid not open for write -> openmode", .{fh.label()});
        return result(w, .write, .openmode);
    }
    return writeData(s, w, view, fh, seq, offset, stable, data);
}

/// The largest offset a file has: the kernel's are signed.
const offset_max: u64 = std.math.maxInt(i64);

fn writeData(s: *Server, w: *Xdr.Writer, view: Exports.View, fh: Export.Fh, seq: *Sequenced, offset: u64, stable: u32, data: []const u8) !Status {
    if (offset > offset_max - data.len) return result(w, .write, .fbig);
    const change = s.changeBegin(fh, seq.clientid, .data) catch return result(w, .write, .delay);
    defer s.changeEnd(change);
    var file = view.exp.?.openWrite(s.io, fh) catch |err| return result(w, .write, fsStatus(err));
    defer file.close(s.io);
    const as = view.enterWrite(fh, file.handle);
    defer view.leave(as);
    file.writePositionalAll(s.io, data, offset) catch |err| return result(w, .write, dataFailed(s, .write, fh, err));
    if (stable != 0)
        file.sync(s.io) catch |err| return result(w, .write, dataFailed(s, .write, fh, err))
    else
        startWriteback(file.handle, offset, data.len) catch |err| switch (err) {
            error.Unsupported => {},
            else => return result(w, .write, dataFailed(s, .write, fh, err)),
        };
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
/// offset and count of 0 mean "the whole file". It changes no data and
/// fsyncs a read-only descriptor, which breaks no kernel lease, so it is
/// no change to a delegated file (dk 1931).
pub fn commitOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const peer = seq.conn.peer;
    _ = try r.hyper(); // offset
    _ = try r.word(); // count: 0 means to the end of the file
    const fh = current orelse return result(w, .commit, .nofilehandle);
    const view = s.exports.viewFor(fh, peer) catch |err| return result(w, .commit, fsStatus(err));
    if (!view.writable or view.isPseudo()) return result(w, .commit, .rofs);
    // a regular file only: opening a FIFO for reading would wait for a writer (§18.3.4)
    const st = view.exp.?.stat(s.io, fh) catch |err| return result(w, .commit, fsStatus(err));
    switch (st.kind) {
        .file => {},
        .directory => return result(w, .commit, .isdir),
        .symlink => return result(w, .commit, .symlink),
        else => return result(w, .commit, .wrong_type),
    }
    var file = view.exp.?.openFile(s.io, fh) catch |err| return result(w, .commit, fsStatus(err));
    defer file.close(s.io);
    // A writeback error the kernel met before this descriptor was opened
    // still reaches this fsync, once (errseq: an error no descriptor has
    // seen is reported to the next one); the verifier then moves on, so a
    // later COMMIT that sees nothing cannot vouch for the lost data.
    file.sync(s.io) catch |err| return result(w, .commit, dataFailed(s, .commit, fh, err));
    _ = try result(w, .commit, .ok);
    try w.fixed(&s.writeVerf()); // the same verifier WRITE returns
    log("  COMMIT \"{s}\" -> synced", .{fh.label()});
    return .ok;
}

/// COPY (RFC 7862 §15.2), intra-server only: the server copies a range
/// of SAVED_FH (the source) into CURRENT_FH (the destination), so the
/// bytes never cross the network. nfsd's [OP_COPY] has no
/// op_get_currentstateid, so nfsd takes both stateids literally; barge
/// resolves the current stateid (§16.2.3.1.2) for either. The source stateid
/// may be the anonymous value (§8.2.3), which a READ also accepts.
pub fn copyOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, saved: ?Export.Fh, seq: *Sequenced) !Status {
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
    const dst_v = s.exports.viewFor(dst, seq.conn.peer) catch |err| return result(w, .copy, fsStatus(err));
    const src_v = s.exports.viewFor(src, seq.conn.peer) catch |err| return result(w, .copy, fsStatus(err));
    if (!dst_v.writable or dst_v.isPseudo()) return result(w, .copy, .rofs);
    const src_exp = src_v.exp orelse return result(w, .copy, .isdir);
    const dst_exp = dst_v.exp.?;
    // §15.2.3: regular files only. A named attribute's descriptor is its file's, whose data is not its value.
    if (src.named() != .plain or dst.named() != .plain) return result(w, .copy, .wrong_type);
    if (src.eql(&dst)) return result(w, .copy, .inval); // §15.2.3: same file
    // the destination stateid must be one WRITE to CURRENT_FH would take
    const dsid = resolve(dst_sid, seq) orelse return result(w, .copy, .bad_stateid);
    const may_write = extended.validate(s, dsid, dst, seq, true);
    if (may_write != .ok) return result(w, .copy, may_write);
    // no open asked for write access: the kind and the mode are asked here, as writeOp does
    if (extended.isSpecial(dsid)) _ = extended.regular(s, .copy, dst, true, seq.conn.peer) catch |err| return result(w, .copy, extended.status(err));
    // the source stateid must be valid for a READ of SAVED_FH: the
    // anonymous value, the bypass value, or one of this client's opens
    const ssid = resolve(src_sid, seq) orelse return result(w, .copy, .bad_stateid);
    if (extended.specialRead(s, ssid, src, seq.clientid)) |special| {
        // the anonymous value waits out grace and honours deny-read, as READ does
        if (special != .ok) return result(w, .copy, special);
    } else {
        s.hold();
        const held = s.ioOpen(ssid, src, seq.clientid);
        const deleg = if (held == null) s.findDeleg(ssid, src, seq.clientid) else .none;
        s.release();
        if (held) |h| {
            if (h.status != .ok) return result(w, .copy, h.status);
        } else switch (deleg) {
            .active => {},
            .revoked => return result(w, .copy, .deleg_revoked),
            .none => return result(w, .copy, .bad_stateid),
        }
    }
    var in = src_exp.openFile(s.io, src) catch |err| return result(w, .copy, switch (err) {
        error.Access => .access,
        error.Stale => .stale,
        error.Symlink => .wrong_type,
        else => fsStatus(err),
    });
    defer in.close(s.io);
    const src_st = Export.statAt(in.handle, "") catch |err| return result(w, .copy, fsStatus(err));
    if (src_st.kind != .file) return result(w, .copy, .wrong_type);
    if (refusesDataView(src_v, .copy, src, src_st, 4)) return result(w, .copy, .access);
    // §15.2.3: the range has to lie within the source; a count of 0 is all from the offset on
    if (src_off > src_st.size or count > src_st.size - src_off) {
        log("  COPY \"{s}\" offset {d} count {d} of {d} bytes -> inval", .{ src.label(), src_off, count, src_st.size });
        return result(w, .copy, .inval);
    }
    const want = @min(if (count == 0) src_st.size - src_off else count, copy_max);
    if (dst_off > offset_max - want) return result(w, .copy, .fbig);
    // WouldBlock (DELAY): a delegation is being recalled on the destination
    const change = s.changeBegin(dst, seq.clientid, .data) catch return result(w, .copy, .delay);
    defer s.changeEnd(change);
    var out = dst_exp.openWrite(s.io, dst) catch |err| return result(w, .copy, fsStatus(err));
    defer out.close(s.io);
    const as = dst_v.enterWrite(dst, out.handle);
    defer dst_v.leave(as);
    const n = if (want == 0) 0 else s.copyRange(in, out, src_off, dst_off, want) catch |err| return result(w, .copy, dataFailed(s, .copy, dst, err));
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

/// The most one COPY moves: nfsd caps a synchronous COPY at 4 MiB too
/// (fs/nfsd/vfs.c); the client sends another for the rest.
const copy_max: u64 = 1 << 22;

/// Move up to `count` bytes (0, or more than 4 MiB, means copy the 4 MiB
/// cap) from `in` at `src_off` to `out` at `dst_off`, both ranges checked
/// by the caller. copy_file_range(2) on Linux keeps the bytes in the
/// kernel; everywhere else (the Mac that runs `check`) a pread/pwrite
/// loop stands in. Returns the bytes copied.
pub fn copyRange(s: *Server, in: Io.File, out: Io.File, src_off: u64, dst_off: u64, count: u64) !u64 {
    var remaining: u64 = if (count == 0 or count > copy_max) copy_max else count;
    var so: i64 = @intCast(src_off);
    var doo: i64 = @intCast(dst_off);
    var total: u64 = 0;
    if (builtin.os.tag == .linux) {
        var fallback = false;
        while (remaining > 0) {
            const want: usize = @intCast(@min(remaining, @as(u64, 1) << 30));
            const rc = std.os.linux.copy_file_range(in.handle, &so, out.handle, &doo, want, 0);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .XDEV, .OPNOTSUPP => {
                    fallback = true;
                    break;
                },
                else => |e| {
                    log("  copy_file_range: {t}", .{e});
                    try Export.check(e); // ENOSPC is NoSpace, EDQUOT Quota, EIO InputOutput
                    return error.CopyFailed; // not reached: check fails for every errno but SUCCESS
                },
            }
            if (rc == 0) break; // end of source
            total += rc;
            remaining -= rc;
        }
        if (!fallback) return total;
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

fn writeCinfo(w: *Xdr.Writer, before: u64, after: u64) !void {
    try w.word(0); // atomic: false, barge does not hold the directory still
    try w.hyper(before);
    try w.hyper(after);
}

fn dirChangeView(s: *Server, view: Exports.View, dir: Export.Fh) u64 {
    const exp = view.exp orelse return 0;
    return (exp.stat(s.io, dir) catch return 0).change();
}

/// CREATE (§18.4): a directory or a symlink in the current directory,
/// which becomes the current filehandle. Regular files are OPEN's;
/// devices, sockets and fifos barge does not make.
pub fn create(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, peer: ?Io.net.IpAddress) !Status {
    const kind: protocol.nfs4.Ftype = @fromBackingInt(try r.word());
    var target: []const u8 = "";
    switch (kind) {
        .lnk => target = try r.bytes(), // linkdata
        .blk, .chr => _ = try r.fixed(8), // specdata4
        else => {},
    }
    const name = try r.bytes();
    const dir = current.* orelse {
        _ = Attrs.readSettable(r, null) catch {};
        return result(w, .create, .nofilehandle);
    };
    const view = s.exports.viewFor(dir, peer) catch |err| {
        _ = Attrs.readSettable(r, null) catch {};
        return result(w, .create, fsStatus(err));
    };
    const attrs = Attrs.readSettable(r, view.squash) catch |err| switch (err) {
        error.AttrNotSupp => return result(w, .create, .attrnotsupp),
        error.BadOwner => return result(w, .create, .badowner),
        error.Invalid => return result(w, .create, .inval),
        else => return err,
    };
    if (!view.writable or view.isPseudo()) return result(w, .create, .rofs);
    if (kind != .dir and kind != .lnk) {
        log("  CREATE \"{s}\" type {d} -> badtype", .{ name, @backingInt(kind) });
        return result(w, .create, .badtype);
    }
    const before = dirChangeView(s, view, dir);
    const fh = (if (kind == .dir)
        view.mkdirChild(dir, name, attrs.mode orelse 0o755)
    else
        view.symlinkChild(dir, name, target)) catch |err| {
        log("  CREATE \"{s}\" in \"{s}\" -> {t}", .{ name, dir.label(), err });
        return result(w, .create, fsStatus(err));
    };
    const after = dirChangeView(s, view, dir);
    log("  CREATE {s} \"{s}\"", .{ if (kind == .dir) "directory" else "symlink", fh.label() });
    current.* = fh;
    _ = try result(w, .create, .ok);
    try writeCinfo(w, before, after);
    var attrset: Attrs.Bitmap = .{};
    if (kind == .dir) if (attrs.mode) |mode| {
        // the set-id and sticky bits are the ones that may be missing (Export.mkdirChildAs)
        const kept = mode & 0o7000 == 0 or if (view.exp.?.stat(s.io, fh)) |st| st.mode == mode else |_| false;
        if (kept) attrset.set(Attrs.A.mode);
    };
    try attrset.write(w);
    return .ok;
}

/// REMOVE (§18.25): a name in the current directory, file or empty
/// directory alike.
pub fn remove(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const name = try r.bytes();
    const dir = current orelse return result(w, .remove, .nofilehandle);
    const view = s.exports.viewFor(dir, seq.conn.peer) catch |err| return result(w, .remove, fsStatus(err));
    if (!view.writable or view.isPseudo()) return result(w, .remove, .rofs);
    if (entriesRefused(s, view, dir)) |refused| {
        log("  REMOVE \"{s}\" in \"{s}\" -> {t}", .{ name, dir.label(), refused });
        return result(w, .remove, refused);
    }
    const change = s.changeBegin(childOf(s, view.exp.?, dir, name) orelse dir, seq.clientid, .meta) catch return result(w, .remove, .delay);
    defer s.changeEnd(change);
    const before = dirChangeView(s, view, dir);
    view.removeChild(dir, name) catch |err| {
        log("  REMOVE \"{s}\" in \"{s}\" -> {t}", .{ name, dir.label(), err });
        return result(w, .remove, fsStatus(err));
    };
    const after = dirChangeView(s, view, dir);
    log("  REMOVE \"{s}\" in \"{s}\"", .{ name, dir.label() });
    _ = try result(w, .remove, .ok);
    try writeCinfo(w, before, after);
    return .ok;
}

/// RENAME (§18.26): SAVED_FH's `old` becomes CURRENT_FH's `new`.
pub fn rename(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, saved: ?Export.Fh, seq: *Sequenced) !Status {
    const peer = seq.conn.peer;
    const old = try r.bytes();
    const new = try r.bytes();
    const dst = current orelse return result(w, .rename, .nofilehandle);
    const src = saved orelse return result(w, .rename, .nofilehandle);
    const dst_v = s.exports.viewFor(dst, peer) catch |err| return result(w, .rename, fsStatus(err));
    const src_v = s.exports.viewFor(src, peer) catch |err| return result(w, .rename, fsStatus(err));
    if (src.exportIndex() != dst.exportIndex() or src_v.pseudo_node != dst_v.pseudo_node) {
        log("  RENAME \"{s}\" in \"{s}\" to \"{s}\" in \"{s}\" -> xdev", .{ old, src.label(), new, dst.label() });
        return result(w, .rename, .xdev);
    }
    if (!dst_v.writable or dst_v.isPseudo()) return result(w, .rename, .rofs);
    if (entriesRefused(s, src_v, src) orelse entriesRefused(s, dst_v, dst)) |refused| {
        log("  RENAME \"{s}\" in \"{s}\" to \"{s}\" in \"{s}\" -> {t}", .{ old, src.label(), new, dst.label(), refused });
        return result(w, .rename, refused);
    }
    // the file renamed and the one it replaces, each a change by this client (dk 1879)
    const moving = childOf(s, src_v.exp.?, src, old);
    const moved = s.changeBegin(moving orelse src, seq.clientid, .meta) catch return result(w, .rename, .delay);
    defer s.changeEnd(moved);
    // a name that is not there replaces nothing, and must recall nothing (dk 2088)
    const replaced = s.changeBegin((if (moving != null) childOf(s, dst_v.exp.?, dst, new) else null) orelse dst, seq.clientid, .meta) catch return result(w, .rename, .delay);
    defer s.changeEnd(replaced);
    const src_before = dirChangeView(s, src_v, src);
    const dst_before = dirChangeView(s, dst_v, dst);
    dst_v.renameChild(src, old, dst, new) catch |err| {
        log("  RENAME \"{s}\" in \"{s}\" to \"{s}\" in \"{s}\" -> {t}", .{ old, src.label(), new, dst.label(), err });
        return result(w, .rename, fsStatus(err));
    };
    if (protocol.delegations and moved.i != null) {
        s.hold();
        @import("background.zig").drainNotifications(s);
        s.release();
    }
    log("  RENAME \"{s}\" in \"{s}\" to \"{s}\" in \"{s}\"", .{ old, src.label(), new, dst.label() });
    _ = try result(w, .rename, .ok);
    try writeCinfo(w, src_before, dirChangeView(s, src_v, src));
    try writeCinfo(w, dst_before, dirChangeView(s, dst_v, dst));
    return .ok;
}

/// LINK (§18.9): a new name `new` in CURRENT_FH for the file SAVED_FH
/// names. The current filehandle stays the directory.
pub fn link(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, saved: ?Export.Fh, seq: *Sequenced) !Status {
    const peer = seq.conn.peer;
    const name = try r.bytes();
    const dir = current orelse return result(w, .link, .nofilehandle);
    const file = saved orelse return result(w, .link, .nofilehandle);
    const dir_v = s.exports.viewFor(dir, peer) catch |err| return result(w, .link, fsStatus(err));
    const file_v = s.exports.viewFor(file, peer) catch |err| return result(w, .link, fsStatus(err));
    if (dir.exportIndex() != file.exportIndex() or dir_v.pseudo_node != file_v.pseudo_node) {
        log("  LINK \"{s}\" as \"{s}\" in \"{s}\" -> xdev", .{ file.label(), name, dir.label() });
        return result(w, .link, .xdev);
    }
    if (!dir_v.writable or dir_v.isPseudo()) return result(w, .link, .rofs);
    const exp = dir_v.exp.?;
    const st = exp.stat(s.io, file) catch return result(w, .link, .stale);
    if (st.kind == .directory) return result(w, .link, .isdir);
    if (entriesRefused(s, dir_v, dir)) |refused| {
        log("  LINK \"{s}\" as \"{s}\" in \"{s}\" -> {t}", .{ file.label(), name, dir.label(), refused });
        return result(w, .link, refused);
    }
    const change = s.changeBegin(file, seq.clientid, .meta) catch return result(w, .link, .delay);
    defer s.changeEnd(change);
    const before = dirChangeView(s, dir_v, dir);
    _ = dir_v.linkChild(file, dir, name) catch |err| {
        log("  LINK \"{s}\" as \"{s}\" in \"{s}\" -> {t}", .{ file.label(), name, dir.label(), err });
        return result(w, .link, fsStatus(err));
    };
    log("  LINK \"{s}\" as \"{s}\" in \"{s}\"", .{ file.label(), name, dir.label() });
    _ = try result(w, .link, .ok);
    try writeCinfo(w, before, dirChangeView(s, dir_v, dir));
    return .ok;
}

/// The handle of `name` in `dir`, the file a RENAME or REMOVE changes,
/// so that the change is counted on that file and not on the directory.
/// Looked up whether or not a delegation is live: a delegation granted
/// between that check and changeBegin would not see the change in
/// flight (dk 1931). Only with delegations on.
fn childOf(s: *Server, exp: *const Export, dir: Export.Fh, name: []const u8) ?Export.Fh {
    if (!protocol.delegations or !s.delegations_enabled) return null;
    return exp.child(dir, name) catch null;
}

/// Whether the mode of directory `dir` gives this client write and
/// search, which REMOVE, RENAME and LINK need. Asked before changeBegin,
/// so that a client the kernel is going to refuse cannot recall another
/// client's delegation (dk 1931); the kernel still decides the rest
/// (the sticky bit, ACLs). A handle that is no directory is NOTDIR here,
/// as nfsd's fh_verify(S_IFDIR) answers, for the same reason; one that
/// cannot be stat'ed is left to the operation to report.
fn entriesRefused(s: *Server, view: Exports.View, dir: Export.Fh) ?Status {
    const exp = view.exp orelse return null;
    const st = exp.stat(s.io, dir) catch return null;
    if (st.kind != .directory) return .notdir;
    // Without squash the kernel checks the real credentials, including
    // root's search override and access granted through an ACL.
    if (view.squash == null) return null;
    return if (view.rights(st) & 3 == 3) null else .access;
}

/// What a SETATTR asks for, before anything is tried.
fn logSettable(fh: Export.Fh, a: Attrs.Settable) void {
    var buf: [160]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    if (a.size) |v| out.print(" size={d}", .{v}) catch {};
    if (a.mode) |v| out.print(" mode={o}", .{v}) catch {};
    if (a.uid) |v| out.print(" uid={d}", .{v}) catch {};
    if (a.gid) |v| out.print(" gid={d}", .{v}) catch {};
    if (a.atime != null) out.print(" atime", .{}) catch {};
    if (a.mtime != null) out.print(" mtime", .{}) catch {};
    log("  SETATTR \"{s}\" asks:{s}", .{ fh.label(), out.buffered() });
}

/// SETATTR (§18.30): size, mode, owner, group and the two times, in
/// that order, each as the squashed client (Export.Setter). A size
/// change names a stateid that may write the file, or the anonymous or
/// bypass one. The reply carries the attributes set, on failure too.
pub fn setattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    var done: Attrs.Bitmap = .{};
    const fh = current orelse {
        _ = Attrs.readSettable(r, null) catch {};
        return setattrResult(w, .nofilehandle, done);
    };
    const view = s.exports.viewFor(fh, seq.conn.peer) catch |err| {
        _ = Attrs.readSettable(r, null) catch {};
        return setattrResult(w, fsStatus(err), done);
    };
    const attrs = Attrs.readSettable(r, view.squash) catch |err| switch (err) {
        error.AttrNotSupp => return setattrResult(w, .attrnotsupp, done),
        error.BadOwner => return setattrResult(w, .badowner, done),
        error.Invalid => return setattrResult(w, .inval, done),
        else => return err,
    };
    logSettable(fh, attrs);
    if (!view.writable or view.isPseudo()) return setattrResult(w, .rofs, done);
    const exp = view.exp.?;
    if (attrs.size != null) {
        const sid = resolve(given, seq) orelse return setattrResult(w, .bad_stateid, done);
        if (extended.specialWrite(s, sid, fh, seq.clientid)) |special| {
            if (special != .ok) {
                log("  SETATTR \"{s}\" size with a special stateid -> {t}", .{ fh.label(), special });
                return setattrResult(w, special, done);
            }
        } else {
            s.hold();
            const held = s.ioOpen(sid, fh, seq.clientid);
            const may_write = if (held) |h| (s.opens[h.slot].?.access & 0x2 != 0) else false;
            s.release();
            const h = held orelse {
                log("  SETATTR \"{s}\" size with a stateid that is not this client's -> bad_stateid", .{fh.label()});
                return setattrResult(w, .bad_stateid, done);
            };
            if (h.status != .ok) return setattrResult(w, h.status, done);
            if (!may_write) return setattrResult(w, .openmode, done);
        }
    }
    const st = exp.stat(s.io, fh) catch |err| return setattrResult(w, fsStatus(err), done);
    if (attrs.size != null and st.kind != .file) return setattrResult(w, if (st.kind == .directory) .isdir else .inval, done);
    const change = s.changeBegin(fh, seq.clientid, if (attrs.size != null) .data else .meta) catch return setattrResult(w, .delay, done);
    defer s.changeEnd(change);
    var setter = view.setter(fh) catch |err| return setattrResult(w, fsStatus(err), done);
    defer setter.deinit();
    const failed: ?anyerror = blk: {
        if (attrs.size) |size| {
            setter.truncate(size) catch |err| break :blk err;
            done.set(Attrs.A.size);
        }
        // Every client is the one squashed user, so a file it may write
        // is its own as far as mode and times go: chmod and utimes that
        // the kernel refuses for want of ownership are made with barge's
        // ids when the squashed ids may write the file (copyfile, cp -p,
        // dot_clean -m on files another uid made). chown is never relaxed:
        // a squashed chown still needs the kernel's leave.
        const writer = view.squash != null and view.rights(st) & 2 != 0;
        // Linux keeps no mode for a symlink and refuses the chmod; nfsd
        // passes over it as well (nfsd_setattr)
        if (builtin.os.tag == .linux and st.kind == .symlink and attrs.mode != null) {
            done.set(Attrs.A.mode);
        } else if (attrs.mode) |mode| {
            setter.chmod(mode) catch |err| {
                if (err != error.Access or !writer) break :blk err;
                setter.own_ids = true;
                defer setter.own_ids = false;
                setter.chmod(mode) catch |again| break :blk again;
            };
            done.set(Attrs.A.mode);
        }
        if (attrs.uid != null or attrs.gid != null) {
            // all_squash squashes the ids a client asks for as well as
            // the ones it calls with: an owner or group on a squashed
            // export is the squashed one (mv across filesystems gives the
            // copy the Mac's own 501/20, which is the squashed user here)
            const ids = view.squash;
            // giving a file the ids it has, as asked or as squashed, is no
            // change, and needs no right
            var uid = if (attrs.uid == st.uid) null else attrs.uid;
            var gid = if (attrs.gid == st.gid) null else attrs.gid;
            if (ids) |q| {
                if (uid != null) uid = if (q.uid == st.uid) null else q.uid;
                if (gid != null) gid = if (q.gid == st.gid) null else q.gid;
            }
            if (uid != null or gid != null) setter.chown(uid, gid) catch |err| break :blk err;
            // chown has cleared the set-id bits that the mode asked for
            if (uid != null or gid != null) if (attrs.mode) |mode| if (mode & 0o6000 != 0) setter.chmod(mode) catch |err| break :blk err;
            if (attrs.uid != null) done.set(Attrs.A.owner);
            if (attrs.gid != null) done.set(Attrs.A.owner_group);
        }
        if (attrs.atime != null or attrs.mtime != null) {
            setter.utimes(attrs.atime, attrs.mtime) catch |err| {
                if (err != error.Access or !writer) break :blk err;
                setter.own_ids = true;
                defer setter.own_ids = false;
                setter.utimes(attrs.atime, attrs.mtime) catch |again| break :blk again;
            };
            if (attrs.atime != null) done.set(Attrs.A.time_access_set);
            if (attrs.mtime != null) done.set(Attrs.A.time_modify_set);
        }
        break :blk null;
    };
    if (failed) |err| {
        const status: Status = if (err == error.Access and (attrs.uid != null or attrs.gid != null) and !done.has(Attrs.A.owner)) .perm else fsStatus(err);
        log("  SETATTR \"{s}\" -> {t} ({t})", .{ fh.label(), status, err });
        return setattrResult(w, status, done);
    }
    log("  SETATTR \"{s}\": {d} attribute(s)", .{ fh.label(), done.count() });
    return setattrResult(w, .ok, done);
}

fn setattrResult(w: *Xdr.Writer, status: Status, done: Attrs.Bitmap) !Status {
    _ = try result(w, .setattr, status);
    try done.write(w);
    return status;
}

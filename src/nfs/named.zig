//! Named attributes (RFC 8881 §5.3, OPENATTR §18.17): a file's attribute
//! directory and the attributes in it, kept as the file's extended
//! attributes ("user.<name>" on Linux). The macOS client mounted with
//! `namedattr` keeps xattrs and resource forks here instead of in "._"
//! AppleDouble files. Values are read and written whole: ext4 holds
//! about 4 KB of them per inode, Linux at most 64 KB per value.
const std = @import("std");
const builtin = @import("builtin");
const Xdr = @import("../xdr.zig");
const Export = @import("../export.zig");
const Attrs = @import("attributes.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const Op = protocol.Op;
const Status = protocol.Status;
const Sequenced = Server.Sequenced;
const compound = @import("compound.zig");
const result = compound.result;
const fsStatus = compound.fsStatus;
const opens = @import("opens.zig");
const readStateid = opens.readStateid;
const resolve = opens.resolve;

const AttrName = [Export.attr_name_max]u8;

fn attrStatus(err: anyerror) Status {
    return switch (err) {
        error.NoAttr => .noent,
        error.TooBig, error.NoSpace => .nospc,
        error.Invalid => .inval, // a symlink, or a filesystem with no user xattrs
        else => fsStatus(err),
    };
}

/// The stat of any handle: a plain one's own; for the attribute
/// directory and its attributes, made from the file's.
pub fn statFh(s: *Server, fh: Export.Fh, peer: ?std.Io.net.IpAddress) !Export.Stat {
    const v = try s.exports.viewFor(fh, peer);
    if (v.pseudo_node) |nid| return s.exports.pseudoStat(nid, peer, s.boot);
    const exp = v.exp.?;
    if (fh.named() == .plain) return exp.stat(s.io, fh);
    const base = exp.baseOf(fh);
    var st = try exp.stat(s.io, base);
    const tag = std.hash.Wyhash.hash(st.ino, fh.wire()[0 .. fh.len - Export.Fh.tag_len]);
    st.ino = (1 << 63) | (tag >> 1);
    st.nlink = 1;
    st.used = 0;
    switch (fh.named()) {
        .dir => {
            st.kind = .attrdir;
            st.mode = (st.mode & 0o777) | ((st.mode & 0o444) >> 2); // searchable where readable
            st.size = 4096;
        },
        .attr => {
            st.kind = .named;
            st.mode &= 0o666;
            var name: AttrName = undefined;
            const attr = exp.attrName(&fh, &name) catch |err| return if (err == error.NoAttr) error.NoEnt else err;
            st.size = exp.xattrSizeAs(v.squash, base, attr) catch |err| return if (err == error.NoAttr) error.NoEnt else err;
        },
        .plain => unreachable,
    }
    return st;
}

/// Whether the file has any named attribute: attribute 7, which the
/// macOS client reads to skip OPENATTR for a file with none.
pub fn hasNamed(s: *Server, fh: Export.Fh) bool {
    if (fh.named() != .plain or fh.isPseudo()) return false;
    const exp = s.exports.byHandle(fh) orelse return false;
    var buf: [1024]u8 = undefined;
    const names = exp.xattrList(fh, &buf) catch return false;
    return names.len > 0;
}

/// OPENATTR (§18.17): the current file's attribute directory. It always
/// exists for a file or directory; createdir changes nothing.
pub fn openattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, peer: ?std.Io.net.IpAddress) !Status {
    const createdir = try r.boolean();
    const fh = current.* orelse return result(w, .openattr, .nofilehandle);
    if (fh.named() != .plain) return result(w, .openattr, .wrong_type);
    const v = s.exports.viewFor(fh, peer) catch |err| return result(w, .openattr, fsStatus(err));
    const exp = v.exp orelse return result(w, .openattr, if (createdir) .rofs else .noent);
    const st = exp.stat(s.io, fh) catch |err| return result(w, .openattr, fsStatus(err));
    if (st.kind != .file and st.kind != .directory) {
        log("  OPENATTR \"{s}\": a {t} has no named attributes -> noent", .{ fh.label(), st.kind });
        return result(w, .openattr, .noent);
    }
    current.* = try exp.attrDir(fh);
    log("  OPENATTR \"{s}\" createdir={}", .{ fh.label(), createdir });
    return result(w, .openattr, .ok);
}

/// The operations whose meaning changes on a named handle; null for the
/// rest, which run as for any handle (PUTFH, GETFH, SAVEFH, GETATTR,
/// ACCESS, OPEN, CLOSE, ...).
pub fn operation(s: *Server, op: Op, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, saved: *?Export.Fh, seq: *Sequenced) !?Status {
    const fh = current.*.?;
    const peer = seq.conn.peer;
    return switch (op) {
        .lookup => try lookup(s, r, w, current, peer),
        .lookupp => blk: {
            const v = s.exports.viewFor(fh, peer) catch |err| break :blk try result(w, .lookupp, fsStatus(err));
            const exp = v.exp orelse break :blk try result(w, .lookupp, .stale);
            current.* = if (fh.named() == .dir) exp.baseOf(fh) else try exp.attrDir(exp.baseOf(fh));
            break :blk try result(w, .lookupp, .ok);
        },
        .readdir => try readdir(s, r, w, fh, peer),
        .read => try read(s, r, w, fh, seq),
        .write => try write(s, r, w, fh, seq),
        .commit => blk: {
            _ = try r.hyper();
            _ = try r.word();
            _ = try result(w, .commit, .ok);
            try w.fixed(&s.writeVerf());
            break :blk .ok;
        },
        .setattr => try setattr(s, r, w, fh, seq),
        .remove => try remove(s, r, w, fh, seq),
        .rename => try rename(s, r, w, fh, saved.*, seq),
        .openattr => blk: {
            _ = try r.boolean();
            break :blk try result(w, .openattr, .wrong_type);
        },
        .create, .link, .readlink, .lock, .lockt, .locku => blk: {
            log("  {t} on the named attribute handle \"{s}\" -> notsupp", .{ op, fh.label() });
            break :blk try result(w, op, .notsupp);
        },
        else => null,
    };
}

/// #14: a file's named attributes are as readable as the file. statFh
/// gives the attribute directory and each attribute the file's read bits
/// (the directory searchable where readable), so LOOKUP, READDIR and READ
/// on them all come down to whether the squashed client may read the file.
fn readable(s: *Server, op: Op, fh: Export.Fh, peer: ?std.Io.net.IpAddress) Status {
    const v = s.exports.viewFor(fh, peer) catch |err| return fsStatus(err);
    const exp = v.exp orelse return .stale;
    const base = exp.baseOf(fh);
    const st = exp.stat(s.io, base) catch |err| return fsStatus(err);
    return if (@import("files.zig").refusesView(v, op, base, st, 4)) .access else .ok;
}

fn lookup(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, peer: ?std.Io.net.IpAddress) !Status {
    const name = try r.bytes();
    const dir = current.*.?;
    if (dir.named() != .dir) return result(w, .lookup, .notdir);
    const v = s.exports.viewFor(dir, peer) catch |err| return result(w, .lookup, fsStatus(err));
    const exp = v.exp orelse return result(w, .lookup, .stale);
    const may = readable(s, .lookup, dir, peer);
    if (may != .ok) return result(w, .lookup, may);
    const fh = exp.attrFile(dir, name) catch |err| return result(w, .lookup, fsStatus(err));
    _ = v.xattrSize(exp.baseOf(dir), name) catch |err| {
        log("  LOOKUP named \"{s}\" in \"{s}\" -> {t}", .{ name, dir.label(), attrStatus(err) });
        return result(w, .lookup, attrStatus(err));
    };
    log("  LOOKUP named \"{s}\" in \"{s}\"", .{ name, dir.label() });
    current.* = fh;
    return result(w, .lookup, .ok);
}

/// Names in a list NUL after each, by where they begin, ordered by cookie.
const Order = struct {
    exp: *const Export,
    names: []const u8,

    fn name(o: Order, i: u16) []const u8 {
        return std.mem.sliceTo(o.names[i..], 0);
    }

    fn before(o: Order, a: u16, b: u16) bool {
        return o.exp.attrCookie(o.name(a)) < o.exp.attrCookie(o.name(b));
    }
};

fn readdir(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, dir: Export.Fh, peer: ?std.Io.net.IpAddress) !Status {
    const cookie = try r.hyper();
    _ = try r.fixed(8);
    _ = try r.word(); // dircount
    const maxcount = try r.word();
    const requested = try Attrs.readBitmap(r);
    if (dir.named() != .dir) return result(w, .readdir, .notdir);
    if (cookie == 1 or cookie == 2) return result(w, .readdir, .bad_cookie);
    const v = s.exports.viewFor(dir, peer) catch |err| return result(w, .readdir, fsStatus(err));
    const exp = v.exp orelse return result(w, .readdir, .stale);
    const may = readable(s, .readdir, dir, peer);
    if (may != .ok) return result(w, .readdir, may);
    var buf: [Export.xattr_max]u8 = undefined;
    const names = exp.xattrList(exp.baseOf(dir), &buf) catch |err| return result(w, .readdir, attrStatus(err));
    const start = w.pos;
    _ = try result(w, .readdir, .ok);
    try w.fixed(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 });
    // in the order of their cookies, those after the client's: where each
    // name begins in `buf`, no more than one in two bytes
    var at: [Export.xattr_max / 2]u16 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |name| {
        if (name.len == 0 or exp.attrCookie(name) <= cookie) continue;
        at[n] = @intCast(name.ptr - names.ptr);
        n += 1;
    }
    const order: Order = .{ .exp = exp, .names = names };
    std.mem.sortUnstable(u16, at[0..n], order, Order.before);
    var eof = true;
    var listed: u32 = 0;
    for (at[0..n]) |i| {
        const name = order.name(i);
        const mark = w.pos;
        const fh = exp.attrFile(dir, name) catch continue;
        const st = statFh(s, fh, peer) catch continue;
        try w.word(1);
        try w.hyper(exp.attrCookie(name));
        try w.bytes(name);
        _ = try Attrs.write(w, requested, fh, st, .{ .id = v.fsId() }, s.limits);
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
    log("  READDIR named \"{s}\": {d} entries", .{ dir.label(), listed });
    return .ok;
}

/// A stateid READ, WRITE or a SETATTR of size may use on a named
/// attribute: an open of it (or a lock under one), or the anonymous and
/// bypass values. A WRITE or SETATTR with either of those is the one
/// writeOp takes (§8.2.3; dk 1879): grace and a deny-write open refuse
/// it, and it is no open's, so mayWrite asks the file's mode. Every other
/// all-zeros or all-ones value, the one CLOSE leaves as the current
/// stateid included, is no open's and so BAD_STATEID.
fn ioCheck(s: *Server, sid: Server.Stateid, fh: Export.Fh, clientid: u64, writing: bool) Status {
    if (@import("extended.zig").isSpecial(sid))
        return if (writing) @import("extended.zig").specialWrite(s, sid, fh, clientid).? else .ok;
    s.hold();
    defer s.release();
    const held = s.ioOpen(sid, fh, clientid) orelse return .bad_stateid;
    if (held.status != .ok) return held.status;
    if (writing and s.opens[held.slot].?.access & 0x2 == 0) return .openmode;
    return .ok;
}

/// With a special stateid no open asked for write access: the file's mode
/// decides, as for its other named checks.
fn mayWrite(s: *Server, op: Op, v: @import("../exports.zig").View, base: Export.Fh, sid: Server.Stateid) Status {
    if (!@import("extended.zig").isSpecial(sid)) return .ok;
    const st = v.exp.?.stat(s.io, base) catch |err| return fsStatus(err);
    return if (@import("files.zig").refusesView(v, op, base, st, 2)) .access else .ok;
}

fn read(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, fh: Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    const count = try r.word();
    if (fh.named() != .attr) return result(w, .read, .isdir);
    const v = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, .read, fsStatus(err));
    const exp = v.exp orelse return result(w, .read, .stale);
    const sid = resolve(given, seq) orelse return result(w, .read, .bad_stateid);
    const check = ioCheck(s, sid, fh, seq.clientid, false);
    if (check != .ok) return result(w, .read, check);
    const may = readable(s, .read, fh, seq.conn.peer);
    if (may != .ok) return result(w, .read, may);
    var buf: [Export.xattr_max]u8 = undefined;
    var name: AttrName = undefined;
    const attr = exp.attrName(&fh, &name) catch |err| return result(w, .read, attrStatus(err));
    const len = v.xattrGet(exp.baseOf(fh), attr, &buf) catch |err| return result(w, .read, attrStatus(err));
    const from: usize = @intCast(@min(offset, len));
    const n = @min(count, len - from);
    _ = try result(w, .read, .ok);
    try w.word(@intFromBool(from + n >= len));
    try w.bytes(buf[from..][0..n]);
    log("  READ named \"{s}\" offset {d} -> {d} of {d} bytes", .{ fh.label(), offset, n, len });
    return .ok;
}

/// Serialize the read and replacement on the base inode, including
/// both sides of an attribute rename and aliases in other exports.
pub fn lockAttrs(s: *Server, base: Export.Fh) *std.Io.Mutex {
    const fid = base.wire()[2 .. base.len - Export.Fh.tag_len];
    const lock = &s.attr_locks[@intCast(std.hash.Wyhash.hash(0, fid) % s.attr_locks.len)];
    lock.lockUncancelable(s.io);
    return lock;
}

pub fn write(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, fh: Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    _ = try r.word(); // stable: an xattr is written whole and synchronously
    const data = try r.bytes();
    if (fh.named() != .attr) return result(w, .write, .isdir);
    const v = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, .write, fsStatus(err));
    const exp = v.exp orelse return result(w, .write, .rofs);
    if (!v.writable) return result(w, .write, .rofs);
    const sid = resolve(given, seq) orelse return result(w, .write, .bad_stateid);
    const check = ioCheck(s, sid, fh, seq.clientid, true);
    if (check != .ok) return result(w, .write, check);
    if (offset > Export.xattr_max or data.len > Export.xattr_max - offset) return result(w, .write, .fbig);
    const base = exp.baseOf(fh);
    const may = mayWrite(s, .write, v, base, sid);
    if (may != .ok) return result(w, .write, may);
    // the holder of a delegation on the file keeps it (dk 1879)
    const change = s.changeBegin(base, seq.clientid, .meta) catch return result(w, .write, .delay);
    defer s.changeEnd(change);
    const lock = lockAttrs(s, base);
    defer lock.unlock(s.io);
    var name: AttrName = undefined;
    const attr = exp.attrName(&fh, &name) catch |err| return result(w, .write, attrStatus(err));
    var buf: [Export.xattr_max]u8 = undefined;
    const old = v.xattrGet(base, attr, &buf) catch |err| switch (err) {
        error.NoAttr => 0,
        else => return result(w, .write, attrStatus(err)),
    };
    const off: usize = @intCast(offset);
    if (off > old) @memset(buf[old..off], 0);
    @memcpy(buf[off..][0..data.len], data);
    const len = @max(old, off + data.len);
    v.xattrSet(base, attr, buf[0..len], .any) catch |err| {
        log("  WRITE named \"{s}\" {d} bytes -> {t}", .{ fh.label(), len, err });
        return result(w, .write, attrStatus(err));
    };
    _ = try result(w, .write, .ok);
    try w.word(@intCast(data.len));
    try w.word(2); // FILE_SYNC4
    try w.fixed(&s.writeVerf());
    log("  WRITE named \"{s}\" offset {d} -> {d} bytes, value now {d}", .{ fh.label(), offset, data.len, len });
    return .ok;
}

/// SETATTR on a named handle: a named attribute's size, cut or padded
/// with zeros, by a stateid that may WRITE it (§18.30.3); the rest is
/// the file's, and not set here.
fn setattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, fh: Export.Fh, seq: *Sequenced) !Status {
    const peer = seq.conn.peer;
    const given = try readStateid(r);
    const v_opt = s.exports.viewFor(fh, peer) catch null;
    const attrs = Attrs.readSettable(r, if (v_opt) |v| v.squash else null) catch |err| switch (err) {
        error.AttrNotSupp, error.BadOwner => return setattrDone(w, .attrnotsupp, .{}),
        error.Invalid => return setattrDone(w, .inval, .{}),
        else => return err,
    };
    const v = s.exports.viewFor(fh, peer) catch |err| return setattrDone(w, fsStatus(err), .{});
    const exp = v.exp orelse return setattrDone(w, .rofs, .{});
    var done: Attrs.Bitmap = .{};
    if (attrs.size) |size| {
        if (fh.named() != .attr) return setattrDone(w, .isdir, done);
        if (!v.writable) return setattrDone(w, .rofs, done);
        const sid = resolve(given, seq) orelse return setattrDone(w, .bad_stateid, done);
        const check = ioCheck(s, sid, fh, seq.clientid, true);
        if (check != .ok) return setattrDone(w, check, done);
        if (size > Export.xattr_max) return setattrDone(w, .fbig, done);
        const base = exp.baseOf(fh);
        const may = mayWrite(s, .setattr, v, base, sid);
        if (may != .ok) return setattrDone(w, may, done);
        const change = s.changeBegin(base, seq.clientid, .meta) catch return setattrDone(w, .delay, done);
        defer s.changeEnd(change);
        const lock = lockAttrs(s, base);
        defer lock.unlock(s.io);
        var name: AttrName = undefined;
        const attr = exp.attrName(&fh, &name) catch |err| return setattrDone(w, attrStatus(err), done);
        var buf: [Export.xattr_max]u8 = undefined;
        const old = v.xattrGet(base, attr, &buf) catch |err| return setattrDone(w, attrStatus(err), done);
        const n: usize = @intCast(size);
        if (n > old) @memset(buf[old..n], 0);
        v.xattrSet(base, attr, buf[0..n], .replace) catch |err| return setattrDone(w, attrStatus(err), done);
        done.set(Attrs.A.size);
    }
    log("  SETATTR named \"{s}\": size {?d}", .{ fh.label(), attrs.size });
    return setattrDone(w, .ok, done);
}

fn setattrDone(w: *Xdr.Writer, status: Status, done: Attrs.Bitmap) !Status {
    _ = try result(w, .setattr, status);
    try done.write(w);
    return status;
}

fn baseChange(s: *Server, exp: *const Export, dir: Export.Fh) u64 {
    return (exp.stat(s.io, exp.baseOf(dir)) catch return 0).change();
}

fn cinfo(w: *Xdr.Writer, before: u64, after: u64) !void {
    try w.word(0);
    try w.hyper(before);
    try w.hyper(after);
}

fn remove(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, dir: Export.Fh, seq: *Sequenced) !Status {
    const peer = seq.conn.peer;
    const name = try r.bytes();
    if (dir.named() != .dir) return result(w, .remove, .notdir);
    const v = s.exports.viewFor(dir, peer) catch |err| return result(w, .remove, fsStatus(err));
    const exp = v.exp orelse return result(w, .remove, .rofs);
    if (!v.writable) return result(w, .remove, .rofs);
    const before = baseChange(s, exp, dir);
    const base = exp.baseOf(dir);
    const change = s.changeBegin(base, seq.clientid, .meta) catch return result(w, .remove, .delay);
    defer s.changeEnd(change);
    const lock = lockAttrs(s, base);
    defer lock.unlock(s.io);
    v.xattrRemove(exp.baseOf(dir), name) catch |err| {
        log("  REMOVE named \"{s}\" in \"{s}\" -> {t}", .{ name, dir.label(), attrStatus(err) });
        return result(w, .remove, attrStatus(err));
    };
    log("  REMOVE named \"{s}\" in \"{s}\"", .{ name, dir.label() });
    _ = try result(w, .remove, .ok);
    try cinfo(w, before, baseChange(s, exp, dir));
    return .ok;
}

/// RENAME between the names of one file's attribute directory.
fn rename(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, dst: Export.Fh, saved: ?Export.Fh, seq: *Sequenced) !Status {
    const peer = seq.conn.peer;
    const old = try r.bytes();
    const new = try r.bytes();
    const src = saved orelse return result(w, .rename, .nofilehandle);
    if (dst.named() != .dir or src.named() != .dir or !src.eql(&dst)) return result(w, .rename, .xdev);
    const v = s.exports.viewFor(dst, peer) catch |err| return result(w, .rename, fsStatus(err));
    const exp = v.exp orelse return result(w, .rename, .rofs);
    if (!v.writable) return result(w, .rename, .rofs);
    _ = exp.attrFile(dst, new) catch |err| return result(w, .rename, fsStatus(err));
    const base = exp.baseOf(dst);
    const before = baseChange(s, exp, dst);
    const change = s.changeBegin(base, seq.clientid, .meta) catch return result(w, .rename, .delay);
    defer s.changeEnd(change);
    const lock = lockAttrs(s, base);
    defer lock.unlock(s.io);
    var buf: [Export.xattr_max]u8 = undefined;
    const len = v.xattrGet(base, old, &buf) catch |err| return result(w, .rename, attrStatus(err));
    if (!std.mem.eql(u8, old, new)) { // onto itself changes nothing (§18.26.3)
        v.xattrSet(base, new, buf[0..len], .any) catch |err| return result(w, .rename, attrStatus(err));
        v.xattrRemove(base, old) catch |err| return result(w, .rename, attrStatus(err));
    }
    log("  RENAME named \"{s}\" to \"{s}\" in \"{s}\"", .{ old, new, dst.label() });
    _ = try result(w, .rename, .ok);
    const after = baseChange(s, exp, dst);
    try cinfo(w, before, after);
    try cinfo(w, before, after);
    return .ok;
}

/// OPEN of `name` in an attribute directory: an existing attribute, or a
/// new empty one when creating; size 0 in the create attributes empties
/// it. The handle is the attribute's; the open is an ordinary one.
pub fn openChild(v: @import("../exports.zig").View, dir: Export.Fh, name: []const u8, creating: bool, exclusive: bool, truncate: bool) !struct { fh: Export.Fh, created: bool } {
    const exp = v.exp.?;
    const fh = try exp.attrFile(dir, name);
    const base = exp.baseOf(dir);
    const exists = if (v.xattrSize(base, name)) |_| true else |err| switch (err) {
        error.NoAttr => false,
        else => return err,
    };
    if (!exists and !creating) return error.NoEnt;
    if (exists and exclusive) return error.Exist;
    if (!exists or truncate) try v.xattrSet(base, name, "", if (exists) .replace else .create);
    return .{ .fh = fh, .created = !exists };
}

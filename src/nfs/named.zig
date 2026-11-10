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
pub fn statFh(s: *Server, fh: Export.Fh) !Export.Stat {
    if (fh.named() == .plain) return s.export_dir.stat(s.io, fh);
    const base = s.export_dir.baseOf(fh);
    var st = try s.export_dir.stat(s.io, base);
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
            st.size = s.export_dir.xattrSize(base, fh.attrName()) catch |err| return if (err == error.NoAttr) error.NoEnt else err;
        },
        .plain => unreachable,
    }
    return st;
}

/// Whether the file has any named attribute: attribute 7, which the
/// macOS client reads to skip OPENATTR for a file with none.
pub fn hasNamed(s: *Server, fh: Export.Fh) bool {
    if (fh.named() != .plain) return false;
    var buf: [1024]u8 = undefined;
    const names = s.export_dir.xattrList(fh, &buf) catch return false;
    return names.len > 0;
}

/// OPENATTR (§18.17): the current file's attribute directory. It always
/// exists for a file or directory; createdir changes nothing.
pub fn openattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh) !Status {
    const createdir = try r.boolean();
    const fh = current.* orelse return result(w, .openattr, .nofilehandle);
    if (fh.named() != .plain) return result(w, .openattr, .wrong_type);
    const st = s.export_dir.stat(s.io, fh) catch |err| return result(w, .openattr, fsStatus(err));
    if (st.kind != .file and st.kind != .directory) {
        log("  OPENATTR \"{s}\": a {t} has no named attributes -> noent", .{ fh.label(), st.kind });
        return result(w, .openattr, .noent);
    }
    current.* = try s.export_dir.attrDir(fh);
    log("  OPENATTR \"{s}\" createdir={}", .{ fh.label(), createdir });
    return result(w, .openattr, .ok);
}

/// The operations whose meaning changes on a named handle; null for the
/// rest, which run as for any handle (PUTFH, GETFH, SAVEFH, GETATTR,
/// ACCESS, OPEN, CLOSE, ...).
pub fn operation(s: *Server, op: Op, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh, saved: *?Export.Fh, seq: *Sequenced) !?Status {
    const fh = current.*.?;
    return switch (op) {
        .lookup => try lookup(s, r, w, current),
        .lookupp => blk: {
            current.* = if (fh.named() == .dir) s.export_dir.baseOf(fh) else try s.export_dir.attrDir(s.export_dir.baseOf(fh));
            break :blk try result(w, .lookupp, .ok);
        },
        .readdir => try readdir(s, r, w, fh),
        .read => try read(s, r, w, fh, seq),
        .write => try write(s, r, w, fh, seq),
        .commit => blk: {
            _ = try r.hyper();
            _ = try r.word();
            _ = try result(w, .commit, .ok);
            try w.fixed(&s.writeVerf());
            break :blk .ok;
        },
        .setattr => try setattr(s, r, w, fh),
        .remove => try remove(s, r, w, fh),
        .rename => try rename(s, r, w, fh, saved.*),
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
fn readable(s: *Server, op: Op, fh: Export.Fh) Status {
    const base = s.export_dir.baseOf(fh);
    const st = s.export_dir.stat(s.io, base) catch |err| return fsStatus(err);
    return if (@import("files.zig").refuses(s, op, base, st, 4)) .access else .ok;
}

fn lookup(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: *?Export.Fh) !Status {
    const name = try r.bytes();
    const dir = current.*.?;
    if (dir.named() != .dir) return result(w, .lookup, .notdir);
    const may = readable(s, .lookup, dir);
    if (may != .ok) return result(w, .lookup, may);
    const fh = s.export_dir.attrFile(dir, name) catch |err| return result(w, .lookup, fsStatus(err));
    _ = s.export_dir.xattrSize(s.export_dir.baseOf(dir), name) catch |err| {
        log("  LOOKUP named \"{s}\" in \"{s}\" -> {t}", .{ name, dir.label(), attrStatus(err) });
        return result(w, .lookup, attrStatus(err));
    };
    log("  LOOKUP named \"{s}\" in \"{s}\"", .{ name, dir.label() });
    current.* = fh;
    return result(w, .lookup, .ok);
}

fn readdir(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, dir: Export.Fh) !Status {
    const cookie = try r.hyper();
    _ = try r.fixed(8);
    _ = try r.word(); // dircount
    const maxcount = try r.word();
    const requested = try Attrs.readBitmap(r);
    if (dir.named() != .dir) return result(w, .readdir, .notdir);
    if (cookie == 1 or cookie == 2) return result(w, .readdir, .bad_cookie);
    const may = readable(s, .readdir, dir);
    if (may != .ok) return result(w, .readdir, may);
    var buf: [Export.xattr_max]u8 = undefined;
    const names = s.export_dir.xattrList(s.export_dir.baseOf(dir), &buf) catch |err| return result(w, .readdir, attrStatus(err));
    const start = w.pos;
    _ = try result(w, .readdir, .ok);
    try w.fixed(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 });
    var position: u64 = 3;
    var eof = true;
    var listed: u32 = 0;
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |name| : (position += 1) {
        if (name.len == 0) break;
        if (position <= cookie) continue;
        const mark = w.pos;
        const fh = s.export_dir.attrFile(dir, name) catch continue;
        const st = statFh(s, fh) catch continue;
        try w.word(1);
        try w.hyper(position);
        try w.bytes(name);
        _ = try Attrs.write(w, requested, fh, st, .{}, s.limits);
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

/// A stateid READ or WRITE may use on a named attribute: an open of it
/// (or a lock under one), or the anonymous and bypass values for a read.
/// WRITE takes the open's stateid (§5.3), as writeOp does: the macOS
/// client sends it on every named WRITE and the specials only on READ.
/// Every other all-zeros or all-ones value, the one CLOSE leaves as the
/// current stateid included, is no open's and so BAD_STATEID (§8.2.3).
fn ioCheck(s: *Server, sid: Server.Stateid, fh: Export.Fh, clientid: u64, writing: bool) Status {
    const anonymous = sid.seqid == 0 and std.mem.allEqual(u8, &sid.other, 0);
    const bypass = sid.seqid == 0xffff_ffff and std.mem.allEqual(u8, &sid.other, 0xff);
    if (anonymous or bypass) return if (writing) .bad_stateid else .ok;
    s.hold();
    defer s.release();
    const held = s.ioOpen(sid, fh, clientid) orelse return .bad_stateid;
    if (held.status != .ok) return held.status;
    if (writing and s.opens[held.slot].?.access & 0x2 == 0) return .openmode;
    return .ok;
}

fn read(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, fh: Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    const count = try r.word();
    if (fh.named() != .attr) return result(w, .read, .isdir);
    const sid = resolve(given, seq) orelse return result(w, .read, .bad_stateid);
    const check = ioCheck(s, sid, fh, seq.clientid, false);
    if (check != .ok) return result(w, .read, check);
    const may = readable(s, .read, fh);
    if (may != .ok) return result(w, .read, may);
    var buf: [Export.xattr_max]u8 = undefined;
    const len = s.export_dir.xattrGet(s.export_dir.baseOf(fh), fh.attrName(), &buf) catch |err| return result(w, .read, attrStatus(err));
    const from: usize = @intCast(@min(offset, len));
    const n = @min(count, len - from);
    _ = try result(w, .read, .ok);
    try w.word(@intFromBool(from + n >= len));
    try w.bytes(buf[from..][0..n]);
    log("  READ named \"{s}\" offset {d} -> {d} of {d} bytes", .{ fh.label(), offset, n, len });
    return .ok;
}

fn write(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, fh: Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    _ = try r.word(); // stable: an xattr is written whole and synchronously
    const data = try r.bytes();
    if (fh.named() != .attr) return result(w, .write, .isdir);
    if (!s.writable) return result(w, .write, .rofs);
    const sid = resolve(given, seq) orelse return result(w, .write, .bad_stateid);
    const check = ioCheck(s, sid, fh, seq.clientid, true);
    if (check != .ok) return result(w, .write, check);
    if (offset + data.len > Export.xattr_max) return result(w, .write, .fbig);
    const base = s.export_dir.baseOf(fh);
    var buf: [Export.xattr_max]u8 = undefined;
    const old = s.export_dir.xattrGet(base, fh.attrName(), &buf) catch |err| switch (err) {
        error.NoAttr => 0,
        else => return result(w, .write, attrStatus(err)),
    };
    const off: usize = @intCast(offset);
    if (off > old) @memset(buf[old..off], 0);
    @memcpy(buf[off..][0..data.len], data);
    const len = @max(old, off + data.len);
    s.export_dir.xattrSet(base, fh.attrName(), buf[0..len], .any) catch |err| {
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
/// with zeros; the rest is the file's, and not set here.
fn setattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, fh: Export.Fh) !Status {
    _ = try readStateid(r);
    const attrs = Attrs.readSettable(r, s.export_dir.squash) catch |err| switch (err) {
        error.AttrNotSupp, error.BadOwner => return setattrDone(w, .attrnotsupp, .{}),
        else => return err,
    };
    var done: Attrs.Bitmap = .{};
    if (attrs.size) |size| {
        if (fh.named() != .attr) return setattrDone(w, .isdir, done);
        if (!s.writable) return setattrDone(w, .rofs, done);
        if (size > Export.xattr_max) return setattrDone(w, .fbig, done);
        const base = s.export_dir.baseOf(fh);
        var buf: [Export.xattr_max]u8 = undefined;
        const old = s.export_dir.xattrGet(base, fh.attrName(), &buf) catch |err| return setattrDone(w, attrStatus(err), done);
        const n: usize = @intCast(size);
        if (n > old) @memset(buf[old..n], 0);
        s.export_dir.xattrSet(base, fh.attrName(), buf[0..n], .replace) catch |err| return setattrDone(w, attrStatus(err), done);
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

fn baseChange(s: *Server, dir: Export.Fh) u64 {
    return (s.export_dir.stat(s.io, s.export_dir.baseOf(dir)) catch return 0).change();
}

fn cinfo(w: *Xdr.Writer, before: u64, after: u64) !void {
    try w.word(0);
    try w.hyper(before);
    try w.hyper(after);
}

fn remove(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, dir: Export.Fh) !Status {
    const name = try r.bytes();
    if (dir.named() != .dir) return result(w, .remove, .notdir);
    if (!s.writable) return result(w, .remove, .rofs);
    const before = baseChange(s, dir);
    s.export_dir.xattrRemove(s.export_dir.baseOf(dir), name) catch |err| {
        log("  REMOVE named \"{s}\" in \"{s}\" -> {t}", .{ name, dir.label(), attrStatus(err) });
        return result(w, .remove, attrStatus(err));
    };
    log("  REMOVE named \"{s}\" in \"{s}\"", .{ name, dir.label() });
    _ = try result(w, .remove, .ok);
    try cinfo(w, before, baseChange(s, dir));
    return .ok;
}

/// RENAME between the names of one file's attribute directory.
fn rename(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, dst: Export.Fh, saved: ?Export.Fh) !Status {
    const old = try r.bytes();
    const new = try r.bytes();
    const src = saved orelse return result(w, .rename, .nofilehandle);
    if (dst.named() != .dir or src.named() != .dir or !src.eql(&dst)) return result(w, .rename, .xdev);
    if (!s.writable) return result(w, .rename, .rofs);
    _ = s.export_dir.attrFile(dst, new) catch |err| return result(w, .rename, fsStatus(err));
    const base = s.export_dir.baseOf(dst);
    const before = baseChange(s, dst);
    var buf: [Export.xattr_max]u8 = undefined;
    const len = s.export_dir.xattrGet(base, old, &buf) catch |err| return result(w, .rename, attrStatus(err));
    s.export_dir.xattrSet(base, new, buf[0..len], .any) catch |err| return result(w, .rename, attrStatus(err));
    s.export_dir.xattrRemove(base, old) catch |err| return result(w, .rename, attrStatus(err));
    log("  RENAME named \"{s}\" to \"{s}\" in \"{s}\"", .{ old, new, dst.label() });
    _ = try result(w, .rename, .ok);
    const after = baseChange(s, dst);
    try cinfo(w, before, after);
    try cinfo(w, before, after);
    return .ok;
}

/// OPEN of `name` in an attribute directory: an existing attribute, or a
/// new empty one when creating; size 0 in the create attributes empties
/// it. The handle is the attribute's; the open is an ordinary one.
pub fn openChild(s: *Server, dir: Export.Fh, name: []const u8, creating: bool, exclusive: bool, truncate: bool) !struct { fh: Export.Fh, created: bool } {
    const fh = try s.export_dir.attrFile(dir, name);
    const base = s.export_dir.baseOf(dir);
    const exists = if (s.export_dir.xattrSize(base, name)) |_| true else |err| switch (err) {
        error.NoAttr => false,
        else => return err,
    };
    if (!exists and !creating) return error.NoEnt;
    if (exists and exclusive) return error.Exist;
    if (!exists or truncate) try s.export_dir.xattrSet(base, name, "", if (exists) .replace else .create);
    return .{ .fh = fh, .created = !exists };
}

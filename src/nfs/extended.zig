//! Optional NFSv4.2 sparse-file, allocation and reflink operations (RFC 7862).
const std = @import("std");
const builtin = @import("builtin");
const Xdr = @import("../xdr.zig");
const Export = @import("../export.zig");
const Server = @import("server.zig");
const protocol = @import("protocol.zig");
const Status = protocol.Status;
const Op = protocol.Op;
const Stateid = Server.Stateid;
const Sequenced = Server.Sequenced;
const opens = @import("opens.zig");
const compound = @import("compound.zig");
const result = compound.result;
const fsStatus = compound.fsStatus;

/// A read with a special stateid (§8.2.3), as nfsd's check_special_stateids
/// treats it: the anonymous value (all zeros) waits out a grace period that
/// protects reclaimed deny reservations and is refused by a deny-read open;
/// the bypass value (all ones) reads past both. Null for any other stateid.
/// READ, READ_PLUS, SEEK and the COPY source all ask here (#14).
pub fn specialRead(s: *Server, sid: Stateid, fh: Export.Fh, clientid: u64) ?Status {
    return specialIo(s, sid, fh, clientid, false);
}

/// A write with a special stateid: WRITE, a SETATTR of size, a WRITE of a
/// named attribute. §8.2.3 treats the bypass value there as the anonymous
/// one, as nfsd's check_special_stateids does: a grace period that
/// protects reclaimed deny reservations holds it off, and a deny-write
/// open refuses it. The macOS client writes back what it still has
/// cached after its last CLOSE of a file with the bypass value (dk 1879).
/// No open checked the caller's access, so the caller asks the mode as
/// well. Null for any other stateid.
pub fn specialWrite(s: *Server, sid: Stateid, fh: Export.Fh, clientid: u64) ?Status {
    return specialIo(s, sid, fh, clientid, true);
}

pub fn isSpecial(sid: Stateid) bool {
    return (sid.seqid == 0 and std.mem.allEqual(u8, &sid.other, 0)) or
        (sid.seqid == 0xffffffff and std.mem.allEqual(u8, &sid.other, 0xff));
}

fn specialIo(s: *Server, sid: Stateid, fh: Export.Fh, clientid: u64, write: bool) ?Status {
    if (!isSpecial(sid)) return null;
    if (sid.seqid == 0xffffffff and !write) return .ok;
    s.hold();
    defer s.release();
    if (s.inGrace() and s.deny_grace) return .grace;
    if (s.shareConflict(fh, if (write) 2 else 1, 0, clientid)) return .share_denied;
    return .ok;
}

fn validate(s: *Server, sid: Stateid, fh: Export.Fh, seq: *Sequenced, write: bool) Status {
    if (!write) if (specialRead(s, sid, fh, seq.clientid)) |special| return special;
    s.hold();
    defer s.release();
    if (s.ioOpen(sid, fh, seq.clientid)) |held| {
        if (held.status != .ok) return held.status;
        if (s.opens[held.slot].?.access & @as(u32, if (write) 2 else 1) == 0) return .openmode;
        return .ok;
    }
    if (!write) switch (s.findDeleg(sid, fh, seq.clientid)) {
        .active => return .ok,
        .revoked => return .deleg_revoked,
        .none => {},
    };
    return .bad_stateid;
}

fn regular(s: *Server, op: Op, fh: Export.Fh, write: bool, peer: ?std.Io.net.IpAddress) !@import("../exports.zig").View {
    if (fh.named() != .plain) return error.WrongType;
    const v = try s.exports.viewFor(fh, peer);
    const exp = v.exp orelse return error.IsDir;
    const st = try exp.stat(s.io, fh);
    if (st.kind == .directory) return error.IsDir;
    if (st.kind == .symlink) return error.Symlink;
    if (st.kind != .file) return error.WrongType;
    if (@import("files.zig").refusesDataView(v, op, fh, st, if (write) 2 else 4)) return error.Access;
    return v;
}

fn status(err: anyerror) Status {
    return switch (err) {
        error.WrongType => .wrong_type,
        error.IsDir => .isdir,
        error.Symlink => .symlink,
        error.Unsupported => .notsupp,
        error.NoExtent => .nxio,
        else => fsStatus(err),
    };
}

/// Native lseek handles both 32-bit Linux (_llseek) and Darwin's reversed constants.
pub fn extent(fd: i32, offset: u64, hole: bool) !?u64 {
    if (offset > std.math.maxInt(i64)) return error.Invalid;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const whence: u32 = if (hole) 4 else 3;
        var found: i64 = 0;
        const rc = if (@sizeOf(usize) == 4)
            linux.llseek(fd, @intCast(offset), &found, whence)
        else
            linux.lseek(fd, @intCast(offset), whence);
        if (linux.errno(rc) == .NXIO) return null;
        if (linux.errno(rc) == .INVAL or linux.errno(rc) == .OPNOTSUPP) return error.Unsupported;
        try Export.check(linux.errno(rc));
        return if (@sizeOf(usize) == 4) @intCast(found) else rc;
    }
    const rc = std.c.lseek(fd, @intCast(offset), if (hole) 3 else 4);
    if (rc < 0) {
        const e = std.posix.errno(rc);
        if (e == .NXIO) return null;
        if (e == .INVAL or e == .OPNOTSUPP) return error.Unsupported;
        try Export.check(e);
    }
    return @intCast(rc);
}

pub fn seek(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const sid = opens.resolve(try opens.readStateid(r), seq) orelse return result(w, .seek, .bad_stateid);
    const offset = try r.hyper();
    const what = try r.word();
    const fh = current orelse return result(w, .seek, .nofilehandle);
    if (what > 1) return result(w, .seek, .inval);
    const valid = validate(s, sid, fh, seq, false);
    if (valid != .ok) return result(w, .seek, valid);
    const v = regular(s, .seek, fh, false, seq.conn.peer) catch |err| return result(w, .seek, status(err));
    var file = v.exp.?.openFile(s.io, fh) catch |err| return result(w, .seek, status(err));
    defer file.close(s.io);
    const st = try Export.statAt(file.handle, "");
    if (offset > st.size) return result(w, .seek, .nxio);
    const found = extent(file.handle, offset, what == 1) catch |err| return result(w, .seek, status(err));
    const at = found orelse st.size;
    _ = try result(w, .seek, .ok);
    try w.word(@intFromBool(at >= st.size));
    try w.hyper(at);
    return .ok;
}

pub fn allocate(s: *Server, op: Op, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const sid = opens.resolve(try opens.readStateid(r), seq) orelse return result(w, op, .bad_stateid);
    const offset = try r.hyper();
    const length = try r.hyper();
    const fh = current orelse return result(w, op, .nofilehandle);
    const chk = s.exports.viewFor(fh, seq.conn.peer) catch |err| return result(w, op, status(err));
    if (chk.isPseudo()) return result(w, op, .isdir);
    if (!chk.writable) return result(w, op, .rofs);
    if (length == 0 or offset > std.math.maxInt(i64) or length > std.math.maxInt(i64) - offset) return result(w, op, .inval);
    const valid = validate(s, sid, fh, seq, true);
    if (valid != .ok) return result(w, op, valid);
    const v = regular(s, op, fh, true, seq.conn.peer) catch |err| return result(w, op, status(err));
    if (builtin.os.tag != .linux) return result(w, op, .notsupp);
    const change = s.changeBegin(fh, seq.clientid, .data) catch return result(w, op, .delay);
    defer s.changeEnd(change);
    var file = v.exp.?.openWrite(s.io, fh) catch |err| return result(w, op, status(err));
    defer file.close(s.io);
    const as = v.enterWrite(fh, file.handle);
    defer v.leave(as);
    const linux = std.os.linux;
    const rc = linux.fallocate(file.handle, if (op == .deallocate) 3 else 0, @intCast(offset), @intCast(length));
    if (linux.errno(rc) == .OPNOTSUPP or linux.errno(rc) == .NOSYS) return result(w, op, .notsupp);
    Export.check(linux.errno(rc)) catch |err| return result(w, op, status(err));
    return result(w, op, .ok);
}

/// Return a bounded DATA segment or a HOLE segment (RFC 7862 §15.10.3).
pub fn readPlus(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const sid = opens.resolve(try opens.readStateid(r), seq) orelse return result(w, .read_plus, .bad_stateid);
    const offset = try r.hyper();
    const asked = try r.word();
    const fh = current orelse return result(w, .read_plus, .nofilehandle);
    if (offset > std.math.maxInt(i64)) return result(w, .read_plus, .inval);
    const valid = validate(s, sid, fh, seq, false);
    if (valid != .ok) return result(w, .read_plus, valid);
    const v = regular(s, .read_plus, fh, false, seq.conn.peer) catch |err| return result(w, .read_plus, status(err));
    var file = v.exp.?.openFile(s.io, fh) catch |err| return result(w, .read_plus, status(err));
    defer file.close(s.io);
    const st = try Export.statAt(file.handle, "");
    s.hold();
    const session = &s.findClient(seq.clientid).?.session.?;
    const limit = @min(session.granted.maxresponsesize, if (seq.cachethis) session.granted.maxresponsesize_cached else s.limits.max_response);
    s.release();
    const available = @min(w.buf.len, limit) -| w.pos;
    if (available < 32) return error.NoSpace;
    var data_end = st.size;
    if (asked > 0 and offset < st.size) {
        const next_data = extent(file.handle, offset, false) catch offset;
        if (next_data == null or next_data.? > offset) {
            if (available < 36) return error.NoSpace;
            const end = @min(next_data orelse st.size, @min(st.size, offset + @as(u64, asked)));
            _ = try result(w, .read_plus, .ok);
            try w.word(@intFromBool(end >= st.size));
            try w.word(1);
            try w.word(1); // NFS4_CONTENT_HOLE
            try w.hyper(offset);
            try w.hyper(end - offset);
            return .ok;
        }
        data_end = @min(st.size, (extent(file.handle, offset, true) catch st.size) orelse st.size);
    }
    const count: usize = @intCast(@min(asked, @min((available - 32) & ~@as(usize, 3), data_end -| offset)));
    _ = try result(w, .read_plus, .ok);
    const eof_at = try w.hole();
    try w.word(1); // contents<>
    try w.word(0); // NFS4_CONTENT_DATA
    try w.hyper(offset);
    const len_at = try w.hole();
    const n = try file.readPositionalAll(s.io, w.room()[0..count], offset);
    try w.advance(n);
    w.patch(eof_at, @intFromBool(offset + n >= st.size));
    w.patch(len_at, @intCast(n));
    return .ok;
}

pub fn clone(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, saved: ?Export.Fh, seq: *Sequenced) !Status {
    const source_sid = opens.resolve(try opens.readStateid(r), seq) orelse return result(w, .clone, .bad_stateid);
    const target_sid = opens.resolve(try opens.readStateid(r), seq) orelse return result(w, .clone, .bad_stateid);
    const source_offset = try r.hyper();
    const target_offset = try r.hyper();
    const asked = try r.hyper();
    const target = current orelse return result(w, .clone, .nofilehandle);
    const source = saved orelse return result(w, .clone, .nofilehandle);
    const dst_chk = s.exports.viewFor(target, seq.conn.peer) catch |err| return result(w, .clone, status(err));
    if (dst_chk.isPseudo()) return result(w, .clone, .isdir);
    if (!dst_chk.writable) return result(w, .clone, .rofs);
    for ([_]struct { Stateid, Export.Fh, bool }{ .{ source_sid, source, false }, .{ target_sid, target, true } }) |item| {
        const valid = validate(s, item[0], item[1], seq, item[2]);
        if (valid != .ok) return result(w, .clone, valid);
        _ = regular(s, .clone, item[1], item[2], seq.conn.peer) catch |err| return result(w, .clone, status(err));
    }
    const src_v = s.exports.viewFor(source, seq.conn.peer) catch |err| return result(w, .clone, status(err));
    const src_exp = src_v.exp orelse return result(w, .clone, .isdir);
    const dst_exp = dst_chk.exp.?;
    const st = src_exp.stat(s.io, source) catch |err| return result(w, .clone, status(err));
    if (source_offset > st.size) return result(w, .clone, .inval);
    const length = if (asked == 0) st.size - source_offset else asked;
    if (length > st.size - source_offset or target_offset > std.math.maxInt(i64) or length > std.math.maxInt(i64) - target_offset) return result(w, .clone, .inval);
    if (source.eql(&target) and source_offset < target_offset + length and target_offset < source_offset + length) return result(w, .clone, .inval);
    if (builtin.os.tag != .linux) return result(w, .clone, .notsupp);
    var input = src_exp.openFile(s.io, source) catch |err| return result(w, .clone, status(err));
    defer input.close(s.io);
    const change = s.changeBegin(target, seq.clientid, .data) catch return result(w, .clone, .delay);
    defer s.changeEnd(change);
    var output = dst_exp.openWrite(s.io, target) catch |err| return result(w, .clone, status(err));
    defer output.close(s.io);
    const Range = extern struct { src_fd: i64, src_offset: u64, src_length: u64, dest_offset: u64 };
    var range: Range = .{ .src_fd = input.handle, .src_offset = source_offset, .src_length = length, .dest_offset = target_offset };
    if (length == 0) return result(w, .clone, .ok); // ioctl length=0 means through EOF
    const as = dst_chk.enterWrite(target, output.handle);
    defer dst_chk.leave(as);
    const linux = std.os.linux;
    const rc = linux.ioctl(output.handle, 0x4020940d, @intFromPtr(&range)); // Linux FICLONERANGE
    if (linux.errno(rc) == .OPNOTSUPP or linux.errno(rc) == .NOTTY or linux.errno(rc) == .NOSYS) return result(w, .clone, .notsupp);
    Export.check(linux.errno(rc)) catch |err| return result(w, .clone, status(err));
    return result(w, .clone, .ok);
}

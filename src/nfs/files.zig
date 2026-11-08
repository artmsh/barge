//! Metadata, directory listings, READ, WRITE, COMMIT and COPY.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const Xdr = @import("../xdr.zig");
const Export = @import("../export.zig");
const Attrs = @import("attributes.zig");
const log = @import("../log.zig").log;
const protocol = @import("protocol.zig");
const Server = @import("server.zig");
const Status = protocol.Status;
const Sequenced = Server.Sequenced;
const result = @import("compound.zig").result;
const resolve = @import("opens.zig").resolve;
const readStateid = @import("opens.zig").readStateid;

pub fn getattr(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
    const requested = try Attrs.readBitmap(r);
    const fh = current orelse return result(w, .getattr, .nofilehandle);
    const st = s.export_dir.stat(s.io, fh) catch |err| {
        log("  GETATTR \"{s}\" -> {t}", .{ fh.label(), err });
        return result(w, .getattr, .noent);
    };
    _ = try result(w, .getattr, .ok);
    const written = try Attrs.write(w, requested, fh, st, s.limits);
    log("  GETATTR \"{s}\": {d} of {d} requested attributes", .{ fh.label(), written, requested.count() });
    return .ok;
}

pub fn accessOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
    const asked = try r.word();
    const fh = current orelse return result(w, .access, .nofilehandle);
    const st = s.export_dir.stat(s.io, fh) catch return result(w, .access, .noent);
    // Read-only by construction: nothing past READ, LOOKUP and EXECUTE is
    // ever granted, and those follow the mode's r and x bits, any class.
    var rights: u32 = 0;
    if (st.mode & 0o444 != 0) rights |= Attrs.access_read;
    if (st.mode & 0o111 != 0) rights |= if (st.kind == .directory) Attrs.access_lookup else Attrs.access_execute;
    const granted = asked & rights;
    log("  ACCESS \"{s}\" asked 0x{x:0>2} -> 0x{x:0>2}", .{ fh.label(), asked, granted });
    _ = try result(w, .access, .ok);
    try w.word(asked & Attrs.access_all);
    try w.word(granted);
    return .ok;
}

pub fn readdir(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
    const cookie = try r.hyper();
    _ = try r.fixed(8); // cookieverf, ignored: our cookies are positions
    const dircount = try r.word();
    const maxcount = try r.word();
    const requested = try Attrs.readBitmap(r);
    const fh = current orelse return result(w, .readdir, .nofilehandle);
    if (cookie == 1 or cookie == 2) return result(w, .readdir, .bad_cookie);
    log("  READDIR \"{s}\" from cookie {d}, dircount {d} maxcount {d}", .{ fh.label(), cookie, dircount, maxcount });

    var dir = s.export_dir.open(s.io, fh) catch |err| {
        log("    -> {t}", .{err});
        return result(w, .readdir, if (err == error.NotDir) .notdir else .noent);
    };
    defer dir.close(s.io);

    const start = w.pos;
    _ = try result(w, .readdir, .ok);
    try w.fixed(&[8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 }); // cookieverf
    var it = dir.iterate();
    var position: u64 = 3; // 0 starts over; 1 and 2 are reserved by the spec
    var listed: u32 = 0;
    var eof = true;
    while (try it.next(s.io)) |entry| : (position += 1) {
        if (position <= cookie) continue;
        const mark = w.pos;
        try w.word(1); // another entry follows
        try w.hyper(position);
        try w.bytes(entry.name);
        const failed: ?Status = entry: {
            var z: [256]u8 = undefined;
            if (entry.name.len >= z.len) break :entry .nametoolong;
            @memcpy(z[0..entry.name.len], entry.name);
            z[entry.name.len] = 0;
            const st = Export.statAt(dir.handle, @ptrCast(&z)) catch |err| switch (err) {
                error.NoEnt, error.NotDir => { // gone since the iterator saw it
                    w.pos = mark;
                    continue;
                },
                error.Access => break :entry .access,
                else => break :entry .serverfault,
            };
            var child = s.export_dir.handleAt(dir.handle, @ptrCast(&z)) catch |err| switch (err) {
                error.NoEnt, error.NotDir => {
                    w.pos = mark;
                    continue;
                },
                error.Access => break :entry .access,
                else => break :entry .serverfault,
            };
            child.setLabel(fh.label(), entry.name);
            _ = try Attrs.write(w, requested, child, st, s.limits);
            break :entry null;
        };
        if (failed) |status| {
            log("    \"{s}\" -> {t}", .{ entry.name, status });
            if (!requested.has(11)) {
                // Nowhere to put the error, so the whole READDIR fails, with
                // an error READDIR may return (RFC 8881 §15.2).
                w.pos = start;
                return result(w, .readdir, if (status == .nametoolong) .serverfault else status);
            }
            try Attrs.writeError(w, status);
        }
        if (w.pos - start > maxcount) {
            w.pos = mark;
            eof = false;
            if (listed == 0) {
                w.pos = start;
                return result(w, .readdir, .toosmall);
            }
            break;
        }
        listed += 1;
    }
    try w.word(0); // no more entries
    try w.word(@intFromBool(eof));
    log("    {d} entries, eof={}", .{ listed, eof });
    return .ok;
}

pub fn read(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    const asked = try r.word();
    const fh = current orelse return result(w, .read, .nofilehandle);
    const sid = resolve(given, seq) orelse {
        log("  READ \"{s}\" with the current stateid, when nothing in this compound returned one -> bad_stateid", .{fh.label()});
        return result(w, .read, .bad_stateid);
    };
    const anonymous = sid.seqid == 0 and std.mem.allEqual(u8, &sid.other, 0);
    const bypass = sid.seqid == 0xffff_ffff and std.mem.allEqual(u8, &sid.other, 0xff);
    s.hold();
    const held = s.lookupOpen(sid, fh, seq.clientid);
    const known = held != null or s.lookupDeleg(sid, fh, seq.clientid) != null;
    const generation: Status = if (held) |slot| s.checkSeqid(sid, slot) else .ok;
    s.release();
    if (generation != .ok) {
        log("  READ \"{s}\" with seqid {d} of an open that has moved on -> {t}", .{ fh.label(), sid.seqid, generation });
        return result(w, .read, generation);
    }
    if (!anonymous and !bypass and !known) {
        log("  READ \"{s}\" with a stateid that is not ours, or not this client's -> bad_stateid", .{fh.label()});
        return result(w, .read, .bad_stateid);
    }
    var file = s.export_dir.openFile(s.io, fh) catch |err| {
        log("  READ \"{s}\" -> {t}", .{ fh.label(), err });
        // a symlink opened by handle without O_PATH is ELOOP
        const st: Status = switch (err) {
            error.Access => .access,
            error.Stale => .stale,
            error.Symlink => .symlink,
            else => .noent,
        };
        return result(w, .read, st);
    };
    const st = Export.statAt(file.handle, "") catch {
        file.close(s.io);
        return result(w, .read, .noent);
    };
    if (st.kind != .file) {
        file.close(s.io);
        return result(w, .read, if (st.kind == .directory) .isdir else .wrong_type);
    }
    const count: u32 = @min(asked, s.limits.max_response - 4096);
    if (seq.last_op and !seq.cachethis) {
        // The reply ends with this operation and nobody will ask for it
        // again, so the bytes need not pass through the buffer at all.
        const have: u32 = @intCast(@min(count, st.size -| offset));
        const eof = offset + have >= st.size;
        _ = try result(w, .read, .ok);
        try w.word(@intFromBool(eof));
        try w.word(have);
        seq.trailer = .{ .file = file, .offset = offset, .count = have, .slot = seq.slot, .session = seq.sessionid };
        log("  READ \"{s}\" offset {d} count {d} -> {d} bytes from the file, eof={}", .{ fh.label(), offset, asked, have, eof });
        return .ok;
    }
    defer file.close(s.io);
    _ = try result(w, .read, .ok);
    const eof_at = try w.hole();
    const len_at = try w.hole();
    const room = w.room();
    if (room.len < count + 3) return error.NoSpace;
    const n = try file.readPositionalAll(s.io, room[0..count], offset);
    try w.advance(n);
    const eof = offset + n >= st.size;
    w.patch(eof_at, @intFromBool(eof));
    w.patch(len_at, @intCast(n));
    log("  READ \"{s}\" offset {d} count {d} -> {d} bytes, eof={}", .{ fh.label(), offset, asked, n, eof });
    return .ok;
}

/// §8.2.1: eight bytes that change when the server reboots, so a client
/// can tell an UNSTABLE write survived a restart. barge's boot second.
pub fn writeVerf(s: *Server) [8]u8 {
    var v: [8]u8 = undefined;
    std.mem.writeInt(u64, &v, s.boot, .big);
    return v;
}

/// WRITE (§18.32): the bytes a client sends land in the file the dst
/// stateid opened for write. barge needs it for the baseline copy
/// (vcopy) that moves data through the client, against COPY, which does
/// not. Refused unless the export is writable.
pub fn writeOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh, seq: *Sequenced) !Status {
    const given = try readStateid(r);
    const offset = try r.hyper();
    const stable = try r.word(); // stable_how4: UNSTABLE 0, DATA_SYNC 1, FILE_SYNC 2
    const data = try r.bytes();
    const fh = current orelse return result(w, .write, .nofilehandle);
    if (!s.writable) {
        log("  WRITE \"{s}\" on a read-only export -> rofs", .{fh.label()});
        return result(w, .write, .rofs);
    }
    const sid = resolve(given, seq) orelse return result(w, .write, .bad_stateid);
    s.hold();
    const slot = s.lookupOpen(sid, fh, seq.clientid);
    const may_write = if (slot) |sl| (s.opens[sl].?.access & 0x2 != 0) else false;
    s.release();
    if (slot == null) return result(w, .write, .bad_stateid);
    if (!may_write) {
        // §8.2.5: a valid stateid whose open did not ask for write
        log("  WRITE \"{s}\" with a stateid not open for write -> openmode", .{fh.label()});
        return result(w, .write, .openmode);
    }
    var file = s.export_dir.openWrite(s.io, fh) catch |err| return result(w, .write, switch (err) {
        error.WouldBlock => .delay,
        error.Access => .access,
        error.Stale => .stale,
        else => .serverfault,
    });
    defer file.close(s.io);
    file.writePositionalAll(s.io, data, offset) catch return result(w, .write, .serverfault);
    if (stable != 0) _ = std.posix.system.fsync(file.handle);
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
/// offset and count of 0 mean "the whole file".
pub fn commitOp(s: *Server, r: *Xdr.Reader, w: *Xdr.Writer, current: ?Export.Fh) !Status {
    _ = try r.hyper(); // offset
    _ = try r.word(); // count: 0 means to the end of the file
    const fh = current orelse return result(w, .commit, .nofilehandle);
    if (!s.writable) return result(w, .commit, .rofs);
    var file = s.export_dir.openWrite(s.io, fh) catch |err| return result(w, .commit, switch (err) {
        error.WouldBlock => .delay,
        error.Access => .access,
        error.Stale => .stale,
        else => .serverfault,
    });
    defer file.close(s.io);
    _ = std.posix.system.fsync(file.handle);
    _ = try result(w, .commit, .ok);
    try w.fixed(&s.writeVerf()); // the same verifier WRITE returns
    log("  COMMIT \"{s}\" -> synced", .{fh.label()});
    return .ok;
}

/// COPY (RFC 7862 §15.2), intra-server only: the server copies a range
/// of SAVED_FH (the source) into CURRENT_FH (the destination), so the
/// bytes never cross the network. nfsd's [OP_COPY] has no
/// op_get_currentstateid, so COPY takes both stateids literally, not
/// the compound's current one; barge matches that. The source stateid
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
    if (!s.writable) return result(w, .copy, .rofs);
    if (src.eql(&dst)) return result(w, .copy, .inval); // §15.2.3: same file
    // the destination stateid must be a write-capable open of CURRENT_FH
    const dsid = resolve(dst_sid, seq) orelse return result(w, .copy, .bad_stateid);
    s.hold();
    const dslot = s.lookupOpen(dsid, dst, seq.clientid);
    const may_write = if (dslot) |sl| (s.opens[sl].?.access & 0x2 != 0) else false;
    s.release();
    if (dslot == null) return result(w, .copy, .bad_stateid);
    if (!may_write) return result(w, .copy, .openmode);
    // the source stateid must be valid for a READ of SAVED_FH: the
    // anonymous value, the bypass value, or one of this client's opens
    const ssid = resolve(src_sid, seq) orelse return result(w, .copy, .bad_stateid);
    const anon = ssid.seqid == 0 and std.mem.allEqual(u8, &ssid.other, 0);
    const bypass = ssid.seqid == 0xffff_ffff and std.mem.allEqual(u8, &ssid.other, 0xff);
    if (!anon and !bypass) {
        s.hold();
        const known = s.lookupOpen(ssid, src, seq.clientid) != null or s.lookupDeleg(ssid, src, seq.clientid) != null;
        s.release();
        if (!known) return result(w, .copy, .bad_stateid);
    }
    var in = s.export_dir.openFile(s.io, src) catch |err| return result(w, .copy, switch (err) {
        error.Access => .access,
        error.Stale => .stale,
        else => .noent,
    });
    defer in.close(s.io);
    var out = s.export_dir.openWrite(s.io, dst) catch |err| return result(w, .copy, switch (err) {
        error.WouldBlock => .delay, // a delegation is being recalled on the destination
        error.Access => .access,
        error.Stale => .stale,
        else => .serverfault,
    });
    defer out.close(s.io);
    const n = s.copyRange(in, out, src_off, dst_off, count) catch return result(w, .copy, .serverfault);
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

/// Move up to `count` bytes (0, or more than 4 MiB, means copy the 4 MiB
/// cap) from `in` at `src_off`
/// to `out` at `dst_off`. copy_file_range(2) on Linux keeps the bytes
/// in the kernel; everywhere else (the Mac that runs `check`) a
/// pread/pwrite loop stands in. Returns the bytes copied.
pub fn copyRange(s: *Server, in: Io.File, out: Io.File, src_off: u64, dst_off: u64, count: u64) !u64 {
    const cap: u64 = 1 << 22; // nfsd caps one synchronous COPY at 4 MiB (fs/nfsd/vfs.c); the client re-issues COPY for the rest
    var remaining: u64 = if (count == 0 or count > cap) cap else count;
    var so: i64 = @intCast(src_off);
    var doo: i64 = @intCast(dst_off);
    var total: u64 = 0;
    if (builtin.os.tag == .linux) {
        while (remaining > 0) {
            const want: usize = @intCast(@min(remaining, @as(u64, 1) << 30));
            const rc = std.os.linux.copy_file_range(in.handle, &so, out.handle, &doo, want, 0);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => |e| {
                    log("  copy_file_range: {t}", .{e});
                    return error.CopyFailed;
                },
            }
            if (rc == 0) break; // end of source
            total += rc;
            remaining -= rc;
        }
        return total;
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

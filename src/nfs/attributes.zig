//! NFS attribute bitmaps and values.
const std = @import("std");
const Export = @import("../export.zig");
const Xdr = @import("../xdr.zig");
const Nfs4 = @import("protocol.zig");
const nfs4 = Nfs4.nfs4;
pub const A = nfs4.Attr;
const Ftype = nfs4.Ftype;

pub const supported = [_]u8{
    A.supported_attrs,
    A.type,
    A.fh_expire_type,
    A.change,
    A.size,
    A.link_support,
    A.symlink_support,
    A.named_attr,
    A.fsid,
    A.unique_handles,
    A.lease_time,
    A.rdattr_error,
    A.aclsupport,
    A.case_insensitive,
    A.case_preserving,
    A.chown_restricted,
    A.filehandle,
    A.fileid,
    A.files_avail,
    A.files_free,
    A.files_total,
    A.hidden,
    A.homogeneous,
    A.maxfilesize,
    A.maxlink,
    A.maxname,
    A.maxread,
    A.maxwrite,
    A.mode,
    A.no_trunc,
    A.numlinks,
    A.owner,
    A.owner_group,
    A.rawdev,
    A.space_avail,
    A.space_free,
    A.space_total,
    A.space_used,
    A.time_access,
    A.time_metadata,
    A.time_modify,
    A.mounted_on_fileid,
    A.suppattr_exclcreat,
    A.clone_blksize,
};
pub const words = 3; // suppattr_exclcreat (75) lives in the third word

pub const access_read: u32 = nfs4.access4_read;
pub const access_lookup: u32 = nfs4.access4_lookup;
pub const access_modify: u32 = nfs4.access4_modify;
pub const access_extend: u32 = nfs4.access4_extend;
pub const access_delete: u32 = nfs4.access4_delete;
pub const access_execute: u32 = nfs4.access4_execute;
/// The six RFC 8881 bits barge answers; the xattr ones (RFC 8276) it does not.
pub const access_all: u32 = access_read | access_lookup | access_modify | access_extend | access_delete | access_execute;

/// The attributes that need the filesystem's statfs, not the file's stat.
pub fn wantsFs(b: Bitmap) bool {
    for ([_]u8{ A.files_avail, A.files_free, A.files_total, A.space_avail, A.space_free, A.space_total, A.clone_blksize }) |bit| if (b.has(bit)) return true;
    return false;
}

/// The settable attributes barge applies: size, mode, owner,
/// owner_group, time_access_set and time_modify_set.
/// OPEN and CREATE use mode and size; SETATTR all of them. Any other
/// attribute is NFS4ERR_ATTRNOTSUPP. An owner or group that is not a
/// number (RFC 8881 §5.9: the macOS client sends user@domain) is the
/// squashed id on an all_squash export, where every id a client names
/// is squashed anyway, and NFS4ERR_BADOWNER on any other.
pub const Settable = struct {
    mode: ?u32 = null,
    size: ?u64 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    atime: ?Export.SetTime = null,
    mtime: ?Export.SetTime = null,
};

pub fn readSettable(r: *Xdr.Reader, squash: ?Export.Ids) !Settable {
    const bits = try readBitmap(r);
    var v: Xdr.Reader = .{ .buf = try r.bytes() };
    var out: Settable = .{};
    var bit: u8 = 0;
    while (bit < words * 32) : (bit += 1) {
        if (!bits.has(bit)) continue;
        switch (bit) {
            A.size => out.size = try v.hyper(),
            // hidden: barge answers false for every file, and the macOS client
            // sends that back in every create; false is no change, true is one
            // barge cannot make
            A.hidden => if (try v.word() != 0) {
                @import("../log.zig").log("  settable attribute hidden = true -> attrnotsupp", .{});
                return error.AttrNotSupp;
            },
            A.mode => out.mode = try v.word() & 0o7777,
            A.owner => out.uid = try settableId(try v.bytes(), if (squash) |q| q.uid else null, "owner"),
            A.owner_group => out.gid = try settableId(try v.bytes(), if (squash) |q| q.gid else null, "owner_group"),
            A.time_access_set, A.time_modify_set => { // settime4: SET_TO_SERVER_TIME4 0, SET_TO_CLIENT_TIME4 1 and an nfstime4
                const t: Export.SetTime = if (try v.word() == 1) .{ .at = .{ .sec = @bitCast(try v.hyper()), .nsec = try v.word() } } else .now;
                if (t == .at and t.at.nsec >= std.time.ns_per_s) return error.Invalid; // §3.3.1; utimensat gives some of them a meaning
                if (bit == A.time_access_set) out.atime = t else out.mtime = t;
            },
            else => {
                @import("../log.zig").log("  settable attribute {d} is not one barge sets -> attrnotsupp", .{bit});
                return error.AttrNotSupp;
            },
        }
    }
    // to chown(2) that id means "leave it as it is"
    if (out.uid == std.math.maxInt(u32) or out.gid == std.math.maxInt(u32)) return error.BadOwner;
    return out;
}

/// A numeric owner or group, or a named one taken as the squashed id.
fn settableId(given: []const u8, squashed: ?u32, what: []const u8) !u32 {
    // digits alone: parseInt takes a sign and underscores as well
    const digits = for (given) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
    if (digits) if (std.fmt.parseInt(u32, given, 10)) |n| {
        if (n != std.math.maxInt(u32)) return n; // chown's "leave it as it is", no id
    } else |_| {};
    const log = @import("../log.zig").log;
    if (squashed) |q| {
        log("  settable {s} \"{s}\" is not a number: the squashed id {d}", .{ what, given, q });
        return q;
    }
    log("  settable {s} \"{s}\" is not a number -> badowner", .{ what, given });
    return error.BadOwner;
}

pub const Bitmap = struct {
    w: [words]u32 = .{ 0, 0, 0 },

    pub fn has(b: Bitmap, bit: u8) bool {
        return b.w[bit / 32] >> @intCast(bit % 32) & 1 == 1;
    }

    pub fn set(b: *Bitmap, bit: u8) void {
        b.w[bit / 32] |= @as(u32, 1) << @intCast(bit % 32);
    }

    pub fn count(b: Bitmap) u32 {
        return @as(u32, @popCount(b.w[0])) + @popCount(b.w[1]) + @popCount(b.w[2]);
    }

    pub fn write(b: Bitmap, w: *Xdr.Writer) !void {
        try w.word(words);
        for (b.w) |x| try w.word(x);
    }
};

/// Write-only attributes: SETATTR takes them, GETATTR never answers
/// them (§5.6). They must be in supported_attrs all the same, or the
/// Linux client drops them from every SETATTR it sends (touch, utimes).
pub const write_only = [_]u8{ A.time_access_set, A.time_modify_set };

pub const supported_bitmap: Bitmap = blk: {
    var b: Bitmap = .{};
    for (supported) |bit| b.set(bit);
    for (write_only) |bit| b.set(bit);
    break :blk b;
};

pub fn readBitmap(r: *Xdr.Reader) !Bitmap {
    const n = try r.word();
    var b: Bitmap = .{};
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const x = try r.word();
        if (i < words) b.w[i] = x;
    }
    return b;
}

/// fattr4: the bitmap of what is actually answered, then the values in
/// bit order as one opaque. Returns how many attributes were written.
pub fn write(w: *Xdr.Writer, requested: Bitmap, fh: Export.Fh, st: Export.Stat, fs: Export.StatFs, limits: Nfs4.Limits) !u32 {
    var scratch: [1024]u8 = undefined;
    var v: Xdr.Writer = .{ .buf = &scratch };
    var answered: Bitmap = .{};
    var n: u32 = 0;
    for (supported) |bit| {
        if (!requested.has(bit)) continue;
        try value(&v, bit, fh, st, fs, limits);
        answered.set(bit);
        n += 1;
    }
    try answered.write(w);
    try w.bytes(v.written());
    return n;
}

/// The fattr4 of an entry READDIR lists but cannot describe: rdattr_error
/// alone, its value the reason (RFC 8881 §18.23.3).
pub fn writeError(w: *Xdr.Writer, status: Nfs4.Status) !void {
    var only: Bitmap = .{};
    only.set(A.rdattr_error);
    try only.write(w);
    var reason: [4]u8 = undefined;
    std.mem.writeInt(u32, &reason, @backingInt(status), .big);
    try w.bytes(&reason);
}

pub fn value(v: *Xdr.Writer, bit: u8, fh: Export.Fh, st: Export.Stat, fs: Export.StatFs, limits: Nfs4.Limits) !void {
    switch (bit) {
        A.supported_attrs => try supported_bitmap.write(v), // supported_attrs
        A.type => try v.word(switch (st.kind) { // type: nfs_ftype4
            .file => @backingInt(Ftype.reg),
            .directory => @backingInt(Ftype.dir),
            .symlink => @backingInt(Ftype.lnk),
            .attrdir => @backingInt(Ftype.attrdir),
            .named => @backingInt(Ftype.namedattr),
            .block => @backingInt(Ftype.blk),
            .character => @backingInt(Ftype.chr),
            .socket => @backingInt(Ftype.sock),
            .fifo => @backingInt(Ftype.fifo),
        }),
        A.fh_expire_type => try v.word(0), // fh_expire_type: FH4_PERSISTENT
        A.change => try v.hyper(st.change()),
        A.size => try v.hyper(st.size),
        A.link_support => try v.word(1), // link_support
        A.symlink_support => try v.word(1), // symlink_support
        A.named_attr => try v.word(@intFromBool(st.has_named)), // named_attr: this object has some
        A.fsid => { // fsid
            try v.hyper(0x6261_7267); // "barg"
            try v.hyper(fs.id);
        },
        A.unique_handles => try v.word(1), // unique_handles: true, one handle per inode
        A.lease_time => try v.word(limits.lease),
        A.rdattr_error => try v.word(0), // rdattr_error: NFS4_OK, except in a READDIR entry that failed
        A.aclsupport => try v.word(0), // aclsupport: none
        A.case_insensitive => try v.word(0), // case_insensitive
        A.case_preserving => try v.word(1), // case_preserving
        A.chown_restricted => try v.word(1), // chown_restricted
        A.filehandle => try v.bytes(fh.wire()), // filehandle
        A.fileid => try v.hyper(st.ino), // fileid
        A.files_avail => try v.hyper(fs.files_free), // files_avail: statfs has no per-user count
        A.files_free => try v.hyper(fs.files_free), // files_free
        A.files_total => try v.hyper(fs.files_total), // files_total
        A.hidden => try v.word(0), // hidden
        A.homogeneous => try v.word(1), // homogeneous
        A.maxfilesize => try v.hyper(1 << 63), // maxfilesize
        A.maxlink => try v.word(65000), // maxlink: ext4's EXT4_LINK_MAX
        A.maxname => try v.word(255), // maxname
        A.maxread => try v.hyper(limits.max_response - 4096), // maxread
        A.maxwrite => try v.hyper(limits.max_request - 4096), // maxwrite
        A.mode => try v.word(st.mode), // mode
        A.no_trunc => try v.word(1), // no_trunc
        A.numlinks => try v.word(st.nlink), // numlinks
        A.owner => try v.bytes(try numeric(st.uid)), // owner
        A.owner_group => try v.bytes(try numeric(st.gid)), // owner_group
        A.rawdev => { // rawdev
            try v.word(st.rdev[0]);
            try v.word(st.rdev[1]);
        },
        A.space_avail => try v.hyper(fs.space_avail), // space_avail
        A.space_free => try v.hyper(fs.space_free), // space_free
        A.space_total => try v.hyper(fs.space_total), // space_total
        A.space_used => try v.hyper(st.used), // space_used: what the object occupies
        A.time_access => try nfstime(v, st.atime), // time_access
        A.time_metadata => try nfstime(v, st.ctime), // time_metadata
        A.time_modify => try nfstime(v, st.mtime), // time_modify
        A.mounted_on_fileid => try v.hyper(st.mounted_ino orelse st.ino), // mounted_on_fileid
        A.suppattr_exclcreat => { // suppattr_exclcreat: mode, which EXCLUSIVE4_1 then carries
            var b: Bitmap = .{};
            b.set(A.mode);
            try b.write(v);
        },
        A.clone_blksize => try v.word(fs.clone_blksize), // native filesystem reflink granularity
        else => unreachable,
    }
}

pub fn nfstime(v: *Xdr.Writer, t: Export.Stat.Time) !void {
    try v.hyper(@bitCast(t.sec));
    try v.word(t.nsec);
}

threadlocal var numeric_buf: [16]u8 = undefined;

/// RFC 8881 §5.9: a decimal string with no leading zeros may stand for a uid or gid.
pub fn numeric(id: u32) ![]const u8 {
    return std.fmt.bufPrint(&numeric_buf, "{d}", .{id});
}

//! NFS attribute bitmaps and values.
const std = @import("std");
const Export = @import("../export.zig");
const Xdr = @import("../xdr.zig");
const Nfs4 = @import("protocol.zig");

pub const supported = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 16, 17, 18, 19, 20, 21, 22, 23, 25, 26, 27, 28, 29, 30, 31, 33, 34, 35, 36, 37, 41, 42, 43, 44, 45, 47, 52, 53, 55, 75, 77 };
pub const words = 3; // bit 75 lives in the third word

pub const access_read: u32 = 0x01;
pub const access_lookup: u32 = 0x02;
pub const access_modify: u32 = 0x04;
pub const access_extend: u32 = 0x08;
pub const access_delete: u32 = 0x10;
pub const access_execute: u32 = 0x20;
pub const access_all: u32 = 0x3f;

/// The attributes that need the filesystem's statfs, not the file's stat.
pub fn wantsFs(b: Bitmap) bool {
    for ([_]u8{ 21, 22, 23, 42, 43, 44, 77 }) |bit| if (b.has(bit)) return true;
    return false;
}

/// The settable attributes barge applies: size (4), mode (33), owner
/// (36), owner_group (37), time_access_set (48), time_modify_set (54).
/// OPEN and CREATE use mode and size; SETATTR all of them. Any other
/// attribute is NFS4ERR_ATTRNOTSUPP; an owner that is not a number
/// (RFC 8881 §5.9) is NFS4ERR_BADOWNER.
pub const Settable = struct {
    mode: ?u32 = null,
    size: ?u64 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    atime: ?Export.SetTime = null,
    mtime: ?Export.SetTime = null,
};

pub fn readSettable(r: *Xdr.Reader) !Settable {
    const bits = try readBitmap(r);
    var v: Xdr.Reader = .{ .buf = try r.bytes() };
    var out: Settable = .{};
    var bit: u8 = 0;
    while (bit < words * 32) : (bit += 1) {
        if (!bits.has(bit)) continue;
        switch (bit) {
            4 => out.size = try v.hyper(),
            // hidden: barge answers false for every file, and the macOS client
            // sends that back in every create; false is no change, true is one
            // barge cannot make
            25 => if (try v.word() != 0) {
                @import("../log.zig").log("  settable attribute hidden = true -> attrnotsupp", .{});
                return error.AttrNotSupp;
            },
            33 => out.mode = try v.word() & 0o7777,
            36 => out.uid = std.fmt.parseInt(u32, try v.bytes(), 10) catch return error.BadOwner,
            37 => out.gid = std.fmt.parseInt(u32, try v.bytes(), 10) catch return error.BadOwner,
            48, 54 => { // settime4: SET_TO_SERVER_TIME4 0, SET_TO_CLIENT_TIME4 1 and an nfstime4
                const t: Export.SetTime = if (try v.word() == 1) .{ .at = .{ .sec = @bitCast(try v.hyper()), .nsec = try v.word() } } else .now;
                if (bit == 48) out.atime = t else out.mtime = t;
            },
            else => {
                @import("../log.zig").log("  settable attribute {d} is not one barge sets -> attrnotsupp", .{bit});
                return error.AttrNotSupp;
            },
        }
    }
    return out;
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
        return @popCount(b.w[0]) + @popCount(b.w[1]) + @popCount(b.w[2]);
    }

    pub fn write(b: Bitmap, w: *Xdr.Writer) !void {
        try w.word(words);
        for (b.w) |x| try w.word(x);
    }
};

/// Write-only attributes: SETATTR takes them, GETATTR never answers
/// them (§5.6). They must be in supported_attrs all the same, or the
/// Linux client drops them from every SETATTR it sends (touch, utimes).
pub const write_only = [_]u8{ 48, 54 }; // time_access_set, time_modify_set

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

/// The fattr4 of an entry READDIR lists but cannot describe: attribute
/// 11 alone, its value the reason (RFC 8881 §18.23.3).
pub fn writeError(w: *Xdr.Writer, status: Nfs4.Status) !void {
    var only: Bitmap = .{};
    only.set(11);
    try only.write(w);
    var reason: [4]u8 = undefined;
    std.mem.writeInt(u32, &reason, @backingInt(status), .big);
    try w.bytes(&reason);
}

pub fn value(v: *Xdr.Writer, bit: u8, fh: Export.Fh, st: Export.Stat, fs: Export.StatFs, limits: Nfs4.Limits) !void {
    switch (bit) {
        0 => try supported_bitmap.write(v), // supported_attrs
        1 => try v.word(switch (st.kind) { // type: nfs_ftype4
            .file => 1,
            .directory => 2,
            .symlink => 5,
            .attrdir => 4, // NF4ATTRDIR
            .named => 9, // NF4NAMEDATTR
            .other => 7, // NF4SOCK, the least wrong of the rest
        }),
        2 => try v.word(0), // fh_expire_type: FH4_PERSISTENT
        3 => try v.hyper(st.change()),
        4 => try v.hyper(st.size),
        5 => try v.word(1), // link_support
        6 => try v.word(1), // symlink_support
        7 => try v.word(@intFromBool(st.has_named)), // named_attr: this object has some
        8 => { // fsid
            try v.hyper(0x6261_7267); // "barg"
            try v.hyper(0);
        },
        9 => try v.word(1), // unique_handles: true, one handle per inode
        10 => try v.word(limits.lease),
        11 => try v.word(0), // rdattr_error: NFS4_OK, except in a READDIR entry that failed
        13 => try v.word(0), // aclsupport: none
        16 => try v.word(0), // case_insensitive
        17 => try v.word(1), // case_preserving
        18 => try v.word(1), // chown_restricted
        19 => try v.bytes(fh.wire()), // filehandle
        20 => try v.hyper(st.ino), // fileid
        21 => try v.hyper(fs.files_free), // files_avail: statfs has no per-user count
        22 => try v.hyper(fs.files_free), // files_free
        23 => try v.hyper(fs.files_total), // files_total
        25 => try v.word(0), // hidden
        26 => try v.word(1), // homogeneous
        27 => try v.hyper(1 << 63), // maxfilesize
        28 => try v.word(65000), // maxlink: ext4's EXT4_LINK_MAX
        29 => try v.word(255), // maxname
        30 => try v.hyper(limits.max_response - 4096), // maxread
        31 => try v.hyper(limits.max_request - 4096), // maxwrite
        33 => try v.word(st.mode), // mode
        34 => try v.word(1), // no_trunc
        35 => try v.word(st.nlink), // numlinks
        36 => try v.bytes(try numeric(st.uid)), // owner
        37 => try v.bytes(try numeric(st.gid)), // owner_group
        41 => { // rawdev
            try v.word(0);
            try v.word(0);
        },
        42 => try v.hyper(fs.space_avail), // space_avail
        43 => try v.hyper(fs.space_free), // space_free
        44 => try v.hyper(fs.space_total), // space_total
        45 => try v.hyper(st.used), // space_used: what the object occupies
        47 => try nfstime(v, st.atime), // time_access
        52 => try nfstime(v, st.ctime), // time_metadata
        53 => try nfstime(v, st.mtime), // time_modify
        55 => try v.hyper(st.ino), // mounted_on_fileid
        75 => { // suppattr_exclcreat: mode, which EXCLUSIVE4_1 then carries
            var b: Bitmap = .{};
            b.set(33);
            try b.write(v);
        },
        77 => try v.word(fs.clone_blksize), // native filesystem reflink granularity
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

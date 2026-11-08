//! NFS attribute bitmaps and values.
const std = @import("std");
const Export = @import("../export.zig");
const Xdr = @import("../xdr.zig");
const Nfs4 = @import("protocol.zig");

pub const supported = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 16, 17, 18, 19, 20, 21, 22, 23, 25, 26, 27, 28, 29, 30, 31, 33, 34, 35, 36, 37, 41, 42, 43, 44, 45, 47, 52, 53, 55, 75 };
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
    for ([_]u8{ 21, 22, 23, 42, 43, 44 }) |bit| if (b.has(bit)) return true;
    return false;
}

/// What a create's fattr4 asks for, of what barge applies: mode (33)
/// and size (4). owner, owner_group and the two times are read and
/// left alone -- the owner is the squashed client's, and setting times
/// is SETATTR's work (#3) -- so they are not in the attrset a reply
/// reports. Any other attribute is NFS4ERR_ATTRNOTSUPP.
pub const Settable = struct {
    mode: ?u32 = null,
    size: ?u64 = null,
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
            33 => out.mode = try v.word() & 0o7777,
            36, 37 => _ = try v.bytes(), // owner, owner_group
            48, 54 => if (try v.word() == 1) { // time_access_set, time_modify_set: SET_TO_CLIENT_TIME4
                _ = try v.hyper();
                _ = try v.word();
            },
            else => return error.AttrNotSupp,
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

pub const supported_bitmap: Bitmap = blk: {
    var b: Bitmap = .{};
    for (supported) |bit| b.set(bit);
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
            .other => 7, // NF4SOCK, the least wrong of the rest
        }),
        2 => try v.word(0), // fh_expire_type: FH4_PERSISTENT
        3 => try v.hyper(st.change()),
        4 => try v.hyper(st.size),
        5 => try v.word(1), // link_support
        6 => try v.word(1), // symlink_support
        7 => try v.word(0), // named_attr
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

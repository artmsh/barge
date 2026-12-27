//! Filesystem handles, export confinement and file access.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");

/// One directory, read-only unless the server is writable. A filehandle is the filesystem's own
/// handle for the file, signed with a key only barge has, and a path is only
/// ever a label in the log.
const Export = @This();

dir: Io.Dir,
name: []const u8,
/// The SipHash-2-4 key every handle is signed with, from barge.key.
key: [16]u8,
/// The export directory's handle, and the path the kernel has for it,
/// which every path barge is shown later must start with.
root: Fh = .{},
prefix: [1024]u8 = undefined,
prefix_len: usize = 0,
/// macOS: the filesystem the export is on, for fsgetpath.
fsid: [2]i32 = .{ 0, 0 },
/// The export's number, carried in every handle after the type byte and
/// authenticated by SipHash-2-4 (#27): its place in the exports table when
/// barge first saw its path (Exports.keepNumbers).
index: u8 = 0,
root_dev: u64 = 0,
root_ino: u64 = 0,
/// Linux: the mount the export is on. Another mount below it is not part
/// of the export (handleAt).
mount_id: ?i32 = null,
/// all_squash: every client is this uid and gid. Whatever changes the
/// export (creates, removes, renames, links) runs with this thread's
/// filesystem ids set to these (Linux), so the kernel checks permissions
/// against them and new files belong to them. Null: barge's own ids.
squash: ?Ids = null,
/// The supplementary groups barge started with, put back after a
/// squashed call (setgroups is per thread at the system-call level).
groups: [32]u32 = undefined,
groups_len: u32 = 0,

pub const Ids = struct { uid: u32, gid: u32 };

pub const Fh = struct {
    buf: [max_len]u8 = undefined,
    len: u8 = 0,
    /// The path below the export the handle had when barge last
    /// resolved it, for the log only.
    text: [max_label]u8 = undefined,
    text_len: u8 = 0,
    /// The file may have a set-uid or set-gid bit: false only where
    /// PUTFH's stat has just shown that it has none (View.enterWrite).
    set_id: bool = true,

    pub const max_len = 128; // NFS4_FHSIZE
    pub const tag_len = 8;
    pub const max_label = 96;
    pub const pseudo_export: u8 = 0xff;
    pub const pseudo_kind: u8 = 0xff;

    /// The handle as sent on the wire: the kernel's handle type in one
    /// byte, the export index in one byte, the kernel's handle, and the tag.
    pub fn wire(fh: *const Fh) []const u8 {
        return fh.buf[0..fh.len];
    }

    pub fn label(fh: *const Fh) []const u8 {
        return fh.text[0..fh.text_len];
    }

    /// Whether this handle names a pseudo-filesystem directory rather than a real export.
    pub fn isPseudo(fh: *const Fh) bool {
        return fh.named() == .plain and fh.len >= 2 + tag_len and fh.buf[1] == pseudo_export;
    }

    /// Export index carried in this handle (or `pseudo_export` for pseudo-nodes).
    pub fn exportIndex(fh: *const Fh) u8 {
        return switch (fh.named()) {
            .plain => fh.buf[1],
            .dir, .attr => fh.buf[3],
        };
    }

    /// A file's own handle, its named attribute directory (OPENATTR,
    /// §5.3), or one named attribute in it. The two named forms carry
    /// the file's handle body (kernel type, export index and kernel handle)
    /// after a marker byte and its length, and the attribute's name after
    /// that, or under a marker of its own the name's digest when the name
    /// is too long for the handle; the tag signs it all, as it signs a
    /// plain handle.
    pub const Named = enum { plain, dir, attr };

    pub fn named(fh: *const Fh) Named {
        if (fh.len < 2 + tag_len) return .plain;
        return switch (fh.buf[0]) {
            named_dir => .dir,
            named_attr, named_digest => .attr,
            else => .plain,
        };
    }

    /// Equal handles name one inode, through every name it has.
    pub fn eql(a: *const Fh, b: *const Fh) bool {
        return std.mem.eql(u8, a.wire(), b.wire());
    }

    /// The label: `dir` and `name` joined, or `dir` alone when `name` is
    /// empty, cut to max_label bytes.
    pub fn setLabel(fh: *Fh, dir: []const u8, name: []const u8) void {
        const sep: []const u8 = if (name.len == 0 or std.mem.eql(u8, dir, "/")) "" else "/";
        var at: usize = 0;
        for ([_][]const u8{ dir, sep, name }) |part| {
            const n = @min(part.len, max_label - at);
            @memcpy(fh.text[at..][0..n], part[0..n]);
            at += n;
        }
        fh.text_len = @intCast(at);
    }
};

pub const named_dir: u8 = 0xf0;
pub const named_attr: u8 = 0xf1;
pub const named_digest: u8 = 0xf2;

/// The longest attribute name: Linux's XATTR_NAME_MAX less "user.", macOS's XATTR_MAXNAMELEN.
pub const attr_name_max = if (builtin.os.tag == .linux) 255 - "user.".len else 127;
const digest_len = Digest.mac_length;

/// The named attribute directory of the file `base` names.
pub fn attrDir(e: *const Export, base: Fh) !Fh {
    if (base.named() != .plain) return error.WrongType;
    const body = base.buf[0 .. base.len - Fh.tag_len];
    var fh: Fh = .{ .len = @intCast(2 + body.len + Fh.tag_len) };
    fh.buf[0] = named_dir;
    fh.buf[1] = @intCast(body.len);
    @memcpy(fh.buf[2..][0..body.len], body);
    Tag.create(fh.buf[2 + body.len ..][0..Fh.tag_len], fh.buf[0 .. 2 + body.len], &e.key);
    fh.setLabel(base.label(), "@");
    return fh;
}

/// The named attribute `name` in the attribute directory `dir`.
pub fn attrFile(e: *const Export, dir: Fh, name: []const u8) !Fh {
    if (dir.named() != .dir) return error.WrongType;
    if (!validName(name)) return error.BadName;
    if (name.len > attr_name_max) return error.NameTooLong;
    const blen: usize = dir.buf[1];
    const fits = 2 + blen + name.len + Fh.tag_len <= Fh.max_len;
    const digest = e.nameDigest(name);
    const what: []const u8 = if (fits) name else &digest;
    if (2 + blen + what.len + Fh.tag_len > Fh.max_len) return error.NameTooLong; // no handle of a filesystem barge serves is that long
    var fh: Fh = .{ .len = @intCast(2 + blen + what.len + Fh.tag_len) };
    fh.buf[0] = if (fits) named_attr else named_digest;
    fh.buf[1] = @intCast(blen);
    @memcpy(fh.buf[2..][0..blen], dir.buf[2..][0..blen]);
    @memcpy(fh.buf[2 + blen ..][0..what.len], what);
    Tag.create(fh.buf[2 + blen + what.len ..][0..Fh.tag_len], fh.buf[0 .. 2 + blen + what.len], &e.key);
    fh.setLabel(dir.label(), name);
    return fh;
}

fn nameDigest(e: *const Export, name: []const u8) [digest_len]u8 {
    var out: [digest_len]u8 = undefined;
    Digest.create(&out, name, &e.key);
    return out;
}

/// The attribute's name, for a named attribute's handle: from the handle,
/// or, where that has only its digest, the one of the file's attributes
/// that has this digest.
pub fn attrName(e: *const Export, fh: *const Fh, buf: *[attr_name_max]u8) ![]const u8 {
    const what = fh.buf[2 + @as(usize, fh.buf[1]) .. fh.len - Fh.tag_len];
    if (fh.buf[0] == named_attr) return what;
    var list: [xattr_max]u8 = undefined;
    var it = std.mem.splitScalar(u8, try e.xattrList(e.baseOf(fh.*), &list), 0);
    while (it.next()) |name| {
        if (name.len == 0 or name.len > buf.len or !std.mem.eql(u8, &e.nameDigest(name), what)) continue;
        @memcpy(buf[0..name.len], name);
        return buf[0..name.len];
    }
    return error.NoAttr;
}

/// READDIR's cookie for the attribute `name`: from the name, not its place
/// in the list, so that it holds while others come and go. 0 starts a
/// listing, 1 and 2 are reserved (§18.23.3), and the top bit is left clear
/// as in the filesystems' own. Two names of one file with one cookie, one
/// chance in 2^63 for each pair, could cost a listing one of them. Never
/// from Tag: a client chooses the name, and would be shown the tag that
/// signs a handle of those bytes.
pub fn attrCookie(e: *const Export, name: []const u8) u64 {
    return @max(3, std.mem.readInt(u64, e.nameDigest(name)[0..8], .little) >> 1);
}

/// The handle of the file a named handle belongs to.
pub fn baseOf(e: *const Export, fh: Fh) Fh {
    if (fh.named() == .plain) return fh;
    const blen: usize = fh.buf[1];
    const body = fh.buf[2..][0..blen];
    var base = e.sign(body[0], body[2..]);
    base.setLabel(fh.label(), "");
    return base;
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

const Tag = std.crypto.auth.siphash.SipHash64(2, 4);
const Digest = std.crypto.auth.siphash.SipHash128(2, 4);

/// struct file_handle from name_to_handle_at(2), with room for the
/// largest kernel handle that fits once the type byte and the tag are
/// added.
const KernelHandle = extern struct {
    bytes: u32,
    kind: i32,
    fid: [Fh.max_len - 2 - Fh.tag_len]u8,
};

/// The filehandle for a kernel handle: its type, the 1-byte export index,
/// its bytes, and a SipHash-2-4 of all three under barge's key.
pub fn sign(e: *const Export, kind: u8, fid: []const u8) Fh {
    var fh: Fh = .{ .len = @intCast(2 + fid.len + Fh.tag_len) };
    fh.buf[0] = kind;
    fh.buf[1] = e.index;
    @memcpy(fh.buf[2..][0..fid.len], fid);
    Tag.create(fh.buf[2 + fid.len ..][0..Fh.tag_len], fh.buf[0 .. 2 + fid.len], &e.key);
    return fh;
}

/// Take the number `index`, which the root's handle then carries.
pub fn renumber(e: *Export, index: u8) void {
    e.index = index;
    var root = e.sign(e.root.buf[0], e.root.buf[2 .. e.root.len - Fh.tag_len]);
    root.setLabel(e.root.label(), "");
    e.root = root;
}

/// Verify and copy a wire filehandle under `key` without tying it to one export yet.
pub fn decodeWire(key: *const [16]u8, raw: []const u8) error{ BadHandle, Forged }!Fh {
    if (raw.len < 2 + 4 + Fh.tag_len or raw.len > Fh.max_len) return error.BadHandle;
    const body = raw[0 .. raw.len - Fh.tag_len];
    var tag: [Fh.tag_len]u8 = undefined;
    Tag.create(&tag, body, key);
    if (!std.crypto.timing_safe.eql([Fh.tag_len]u8, tag, raw[body.len..][0..Fh.tag_len].*)) return error.Forged;
    var fh: Fh = .{ .len = @intCast(raw.len) };
    @memcpy(fh.buf[0..raw.len], raw);
    if (fh.named() != .plain) {
        const blen: usize = fh.buf[1];
        if (blen < 2 + 4 or 2 + blen + Fh.tag_len > fh.len) return error.BadHandle;
        if (fh.named() == .dir and fh.len != 2 + blen + Fh.tag_len) return error.BadHandle;
        if (fh.buf[0] == named_digest and fh.len != 2 + blen + digest_len + Fh.tag_len) return error.BadHandle;
    }
    return fh;
}

/// A filehandle from the wire. One of the wrong size is malformed; one
/// whose tag is not the one barge would write is not barge's.
pub fn decode(e: *const Export, raw: []const u8) error{ BadHandle, Forged }!Fh {
    return decodeWire(&e.key, raw);
}

pub fn check(errno: std.posix.E) !void {
    if (builtin.os.tag != .linux and errno == .NOATTR) return error.NoAttr;
    return switch (errno) {
        .SUCCESS => {},
        .NOENT => error.NoEnt,
        .NOTDIR => error.NotDir,
        .ACCES, .PERM => error.Access,
        .AGAIN => error.WouldBlock,
        .EXIST => error.Exist,
        .STALE => error.Stale,
        .LOOP => error.Symlink,
        .OVERFLOW => error.HandleTooBig,
        .NOTEMPTY => error.NotEmpty,
        .NODATA => error.NoAttr, // ENODATA on Linux is ENOATTR on macOS
        .RANGE, .@"2BIG" => error.TooBig,
        .XDEV => error.CrossDevice,
        .ISDIR => error.IsDir,
        .NAMETOOLONG => error.NameTooLong,
        .NOSPC => error.NoSpace,
        .DQUOT => error.Quota,
        .ROFS => error.ReadOnly,
        .MLINK => error.TooManyLinks,
        .INVAL, .ILSEQ => error.Invalid, // a name that is not UTF-8, on macOS (§14.4)
        .BUSY => error.Busy,
        .FBIG => error.FileTooBig,
        .NXIO, .NODEV => error.NoDevice, // a socket, or a device nothing drives, opened
        .IO => error.InputOutput,
        else => |other| std.posix.unexpectedErrno(other),
    };
}

/// Run as the squashed client from here to `leave`: fsuid, fsgid and
/// the supplementary groups of this thread only. open_by_handle_at needs
/// CAP_DAC_READ_SEARCH, which a non-zero fsuid drops, so every handle a
/// call needs is resolved before this. Returns whether anything changed.
pub fn enter(e: *const Export) bool {
    return e.enterIds(e.squash);
}

pub fn enterIds(_: *const Export, ids_opt: ?Ids) bool {
    if (builtin.os.tag != .linux) return false;
    const ids = ids_opt orelse return false;
    const linux = std.os.linux;
    const one = [1]u32{ids.gid};
    _ = linux.setgroups(1, &one);
    _ = linux.syscall1(if (@hasField(linux.SYS, "setfsgid32")) .setfsgid32 else .setfsgid, ids.gid);
    _ = linux.syscall1(if (@hasField(linux.SYS, "setfsuid32")) .setfsuid32 else .setfsuid, ids.uid);
    return true;
}

/// Back to barge's own ids. An fsuid of 0 again brings back the
/// filesystem capabilities `enter` dropped.
pub fn leave(e: *const Export, entered: bool) void {
    if (builtin.os.tag != .linux or !entered) return;
    const linux = std.os.linux;
    _ = linux.syscall1(if (@hasField(linux.SYS, "setfsuid32")) .setfsuid32 else .setfsuid, linux.getuid());
    _ = linux.syscall1(if (@hasField(linux.SYS, "setfsgid32")) .setfsgid32 else .setfsgid, linux.getgid());
    _ = linux.setgroups(e.groups_len, &e.groups);
}

/// The filehandle check every create, remove, rename and link makes of
/// a name: one component, no NUL, and room for the NUL barge adds.
fn nameZ(name: []const u8, z: *[256]u8) ![*:0]const u8 {
    if (!validName(name)) return error.BadName;
    if (name.len >= z.len) return error.NameTooLong;
    @memcpy(z[0..name.len], name);
    z[name.len] = 0;
    return @ptrCast(z);
}

fn rcCheck(rc: anytype) !void {
    try check(std.posix.errno(rc));
}

/// name_to_handle_at into `h`; the id of the mount the file is on.
fn kernelHandle(dirfd: i32, name: [*:0]const u8, h: *KernelHandle) !i32 {
    const linux = std.os.linux;
    h.* = .{ .bytes = @sizeOf(@FieldType(KernelHandle, "fid")), .kind = 0, .fid = undefined };
    var mount_id: i32 = 0;
    const flags: u32 = if (name[0] == 0) linux.AT.EMPTY_PATH else 0;
    const errno = linux.errno(linux.name_to_handle_at(dirfd, name, @ptrCast(h), &mount_id, flags));
    if (errno == .OPNOTSUPP) return error.NoHandles;
    try check(errno);
    return mount_id;
}

/// The handle for `name` in the directory `dirfd`, or for `dirfd`
/// itself when `name` is "". A symlink gets a handle of its own. What is
/// mounted below the export gets none: a kernel handle does not say which
/// filesystem it is from, and resolve would look for it in the export's,
/// where another file, outside the export even, may have the same one.
pub fn handleAt(e: *const Export, dirfd: i32, name: [*:0]const u8) !Fh {
    if (builtin.os.tag == .linux) {
        var h: KernelHandle = undefined;
        // NoHandles: a mounted filesystem without any, as proc is
        const mount_id = kernelHandle(dirfd, name, &h) catch |err| return if (err == error.NoHandles) error.Access else err;
        if (mount_id != e.mount_id) return error.Access;
        if (h.kind < 0 or h.kind > 255) return error.HandleTooBig;
        return e.sign(@intCast(h.kind), h.fid[0..h.bytes]);
    }
    // macOS has no name_to_handle_at; the inode number is the handle,
    // and fsgetpath turns it back into a path
    const st = try statAt(dirfd, name);
    var ino: [8]u8 = undefined;
    std.mem.writeInt(u64, &ino, st.ino, .little);
    return e.sign(0, &ino);
}

extern "c" fn fsgetpath(buf: [*]u8, size: usize, fsid: *const [2]i32, obj_id: u64) isize;

pub const How = enum { look, read, write, list };

/// open_by_handle_at's flags for `how`. LARGEFILE: a raw syscall gets no
/// O_LARGEFILE from libc, and a 32-bit kernel (the NAS) then refuses to
/// open a file over 2 GiB (EOVERFLOW) and stops writes at 2^31-1 (EFBIG);
/// 64-bit kernels force the flag (#31).
fn withLargefile(flags: std.os.linux.O) std.os.linux.O {
    var f = flags;
    if (@hasField(std.os.linux.O, "LARGEFILE")) f.LARGEFILE = true;
    return f;
}

pub fn handleFlags(how: How) std.os.linux.O {
    return switch (how) {
        .look => .{ .PATH = true, .CLOEXEC = true },
        // NONBLOCK: a FIFO opens at once, to be seen for one, instead of waiting for a writer
        .read => withLargefile(.{ .NONBLOCK = true, .CLOEXEC = true }),
        .write => withLargefile(.{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }),
        .list => .{ .DIRECTORY = true, .CLOEXEC = true },
    };
}

/// A descriptor on the file `fh` names, found by its handle and not by
/// a path. On Linux that is open_by_handle_at against the export's
/// filesystem, with O_PATH to look, which needs no permission on the file
/// and works on a symlink. On macOS it is the path fsgetpath gives for
/// the inode, which has to be inside the export.
pub fn resolve(e: *const Export, fh_in: *const Fh, how: How) !i32 {
    if (fh_in.isPseudo()) return error.Stale;
    if (fh_in.exportIndex() != e.index) return error.Stale;
    // a named handle's descriptor is its file's; callers that care tell them apart
    const base = if (fh_in.named() == .plain) fh_in.* else e.baseOf(fh_in.*);
    const fh = &base;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var h: KernelHandle = .{ .bytes = fh.len - 2 - Fh.tag_len, .kind = fh.buf[0], .fid = undefined };
        @memcpy(h.fid[0..h.bytes], fh.buf[2..][0..h.bytes]);
        const rc = linux.syscall3(.open_by_handle_at, @as(usize, @bitCast(@as(isize, e.dir.handle))), @intFromPtr(&h), @as(u32, @bitCast(handleFlags(how))));
        try check(linux.errno(rc));
        return @intCast(rc);
    }
    if (fh.len != 2 + 8 + Fh.tag_len or fh.buf[0] != 0) return error.Stale;
    var path: [1024]u8 = undefined;
    const ino = std.mem.readInt(u64, fh.buf[2..10], .little);
    const n = fsgetpath(&path, path.len, &e.fsid, ino);
    if (n <= 0) return switch (std.posix.errno(n)) {
        .ACCES, .PERM => error.Access,
        else => error.Stale,
    };
    if (e.below(std.mem.sliceTo(&path, 0)) == null) return error.Stale;
    const flags: std.c.O = switch (how) {
        .look => .{ .SYMLINK = true, .NONBLOCK = true, .CLOEXEC = true },
        .read => .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true },
        .write => .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true },
        .list => .{ .DIRECTORY = true, .CLOEXEC = true },
    };
    const fd = std.c.open(@ptrCast(&path), flags);
    if (fd < 0) {
        const err = std.posix.errno(fd);
        if (err == .NOENT) return error.Stale;
        try check(err);
    }
    errdefer close(fd);
    // A rename can replace the path between fsgetpath and open.
    const st = try statAt(fd, "");
    if (st.ino != ino or st.dev != e.root_dev) return error.Stale;
    return fd;
}

pub fn close(fd: i32) void {
    _ = std.posix.system.close(fd);
}

/// PATH_MAX. A target that fills the buffer may have been cut off.
pub const link_max = 4096;

/// The target of the symlink `fh` names (Part 3's READLINK, kept from the
/// repository): readlinkat on the O_PATH descriptor the handle opens on
/// Linux, readlink of the path the kernel has for it on macOS.
pub fn readlink(e: *const Export, fh: Fh, buf: *[link_max]u8) error{ NameTooLong, NoEnt, Access, Inval, Io, Stale }![]const u8 {
    const fd = e.resolve(&fh, .look) catch |err| return switch (err) {
        error.NoEnt => error.NoEnt,
        error.Access => error.Access,
        error.Stale => error.Stale,
        else => error.Inval,
    };
    defer close(fd);
    const rc: usize = if (builtin.os.tag == .linux)
        std.os.linux.readlinkat(fd, "", buf, buf.len)
    else blk: {
        var path: [1024]u8 = undefined;
        const p = pathOf(fd, &path) orelse return error.Stale;
        var z: [1025]u8 = undefined;
        @memcpy(z[0..p.len], p);
        z[p.len] = 0;
        break :blk @as(usize, @bitCast(@as(isize, std.c.readlink(@ptrCast(&z), buf, buf.len))));
    };
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return error.NoEnt,
        .ACCES => return error.Access,
        .INVAL => return error.Inval,
        else => return error.Io,
    }
    if (rc == buf.len) return error.NameTooLong;
    return buf[0..rc];
}

/// The path the kernel has for `fd` now: /proc/self/fd on Linux,
/// F_GETPATH on macOS.
pub fn pathOf(fd: i32, buf: *[1024]u8) ?[]const u8 {
    if (builtin.os.tag == .linux) {
        var link: [32]u8 = undefined;
        const z = std.mem.printSentinel(&link, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
        const n = std.os.linux.readlink(z, buf, buf.len);
        if (std.os.linux.errno(n) != .SUCCESS) return null;
        return buf[0..n];
    }
    if (std.c.fcntl(fd, std.c.F.GETPATH, buf) < 0) return null;
    return std.mem.sliceTo(buf, 0);
}

/// `path` below the export, "/" for the export itself, or null when it
/// is not inside the export.
pub fn below(e: *const Export, path: []const u8) ?[]const u8 {
    return under(e.prefix[0..e.prefix_len], path);
}

fn under(prefix: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, prefix, "/")) return path;
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    if (path.len == prefix.len) return "/";
    if (path[prefix.len] != '/') return null;
    return path[prefix.len..];
}

/// Whether the directory `dirfd` is the export or inside it, by the paths
/// the kernel has for both now: the export itself may have been renamed.
fn inside(e: *const Export, dirfd: i32) bool {
    var own_buf: [1024]u8 = undefined;
    const own = pathOf(e.dir.handle, &own_buf) orelse return false;
    var fd = dirfd;
    defer if (fd != dirfd) close(fd);
    while (true) {
        var buf: [1024]u8 = undefined;
        if (pathOf(fd, &buf)) |path| return under(own, path) != null;
        if (builtin.os.tag != .linux) return false;
        // A path over PATH_MAX, which /proc does not show. Eight names up it
        // still has 2,048 bytes, so that is not above the export.
        const rc = std.os.linux.openat(fd, "../../../../../../../..", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return false;
        if (fd != dirfd) close(fd);
        fd = @intCast(rc);
    }
}

/// The label for `fh`, from the descriptor `fd` on it. A file the kernel
/// found by handle with nothing in the dentry cache has no parent, and
/// /proc/self/fd names it "/"; the label is then its inode number.
/// Returns whether there was a path below the export.
pub fn describe(e: *const Export, fh: *Fh, fd: i32, ino: u64) bool {
    var buf: [1024]u8 = undefined;
    if (pathOf(fd, &buf)) |path| if (e.below(path)) |rest| {
        fh.setLabel(rest, "");
        return true;
    };
    var num: [24]u8 = undefined;
    fh.setLabel(std.fmt.bufPrint(&num, "inode {d}", .{ino}) catch "?", "");
    return false;
}

/// The export: its handle and the path every other must start with.
pub fn init(dir: Io.Dir, name: []const u8, key: [16]u8) !Export {
    return initAt(dir, name, key, 0);
}

/// An export at table slot `index` (encoded into every handle it signs).
pub fn initAt(dir: Io.Dir, name: []const u8, key: [16]u8, index: u8) !Export {
    var e: Export = .{ .dir = dir, .name = name, .key = key, .index = index };
    var buf: [1024]u8 = undefined;
    const path = pathOf(dir.handle, &buf) orelse return error.NoPath;
    @memcpy(e.prefix[0..path.len], path);
    e.prefix_len = path.len;
    if (builtin.os.tag != .linux) {
        var fs: Statfs = undefined;
        if (fstatfs(dir.handle, &fs) != 0) return error.NoFsid;
        e.fsid = fs.fsid;
    }
    const rst = try statAt(dir.handle, "");
    e.root_dev = rst.dev;
    e.root_ino = rst.ino;
    if (builtin.os.tag == .linux) {
        var h: KernelHandle = undefined;
        e.mount_id = try kernelHandle(dir.handle, "", &h);
    }
    e.root = try e.handleAt(dir.handle, "");
    e.root.setLabel("/", "");
    return e;
}

/// macOS's struct statfs, as far as f_fsid, and the rest of its 2,168 bytes.
const Statfs = extern struct { bsize: u32, iosize: i32, blocks: u64, bfree: u64, bavail: u64, files: u64, ffree: u64, fsid: [2]i32, rest: [2112]u8 };
extern "c" fn fstatfs(fd: c_int, buf: *Statfs) c_int;

/// The handle for `name` in the directory `dir`.
pub fn child(e: *const Export, dir: Fh, name: []const u8) !Fh {
    if (!validName(name)) return error.BadName;
    var z: [256]u8 = undefined;
    if (name.len >= z.len) return error.NameTooLong;
    @memcpy(z[0..name.len], name);
    z[name.len] = 0;
    const fd = try e.resolve(&dir, .look);
    defer close(fd);
    var fh = try e.handleAt(fd, @ptrCast(&z));
    fh.setLabel(dir.label(), name);
    return fh;
}

/// The directory above `fh`, or null at the export's root. The kernel
/// gives every directory it finds by handle a path, and a parent whose
/// path is not inside the export is refused.
pub fn parent(e: *const Export, fh: Fh) !?Fh {
    if (fh.eql(&e.root)) return null;
    const fd = try e.resolve(&fh, .look);
    defer close(fd);
    const up: i32 = if (builtin.os.tag == .linux) blk: {
        const rc = std.os.linux.openat(fd, "..", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
        try check(std.os.linux.errno(rc));
        break :blk @intCast(rc);
    } else blk: {
        const rc = std.c.openat(fd, "..", .{ .DIRECTORY = true, .CLOEXEC = true });
        if (rc < 0) try check(std.posix.errno(rc));
        break :blk rc;
    };
    defer close(up);
    if (!e.inside(up)) return error.Outside;
    var p = try e.handleAt(up, "");
    if (!e.describe(&p, up, 0)) p.setLabel(fh.label(), "..");
    return p;
}

/// PUTFH's check: the inode the handle names, if it still has a name or
/// is kept open/delegated by barge (#23). On Linux an unlinked inode
/// with a held descriptor outlives its last name, and open_by_handle_at
/// still finds it; otherwise a link count of 0 is NFS4ERR_STALE as
/// surely as ESTALE is. So is a directory outside the export, which one
/// moved out of it is, and what a handle of something mounted below the
/// export names, if an older barge gave one out. A file found by handle
/// may have no path to tell by.
pub fn find(e: *const Export, fh: *Fh, keep_unlinked: bool) !Stat {
    const fd = try e.resolve(fh, .look);
    defer close(fd);
    const st = try statAt(fd, "");
    if (st.nlink == 0 and !keep_unlinked) return error.Unlinked;
    if (!e.describe(fh, fd, st.ino) and st.kind == .directory and !e.inside(fd)) return error.Outside;
    fh.set_id = st.mode & 0o6000 != 0;
    return st;
}

pub const Stat = struct {
    kind: enum { file, directory, symlink, block, character, socket, fifo, attrdir, named },
    dev: u64 = 0,
    /// A device's major and minor numbers.
    rdev: [2]u32 = .{ 0, 0 },
    ino: u64,
    /// When non-null (mountpoint entry in READDIR), reported as mounted_on_fileid.
    mounted_ino: ?u64 = null,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    size: u64,
    /// Bytes the file occupies on disk: st_blocks of 512 bytes.
    used: u64 = 0,
    /// The file has named attributes (attribute 7), when asked.
    has_named: bool = false,
    atime: Time,
    mtime: Time,
    ctime: Time,

    pub const Time = struct { sec: i64, nsec: u32 };

    /// The change attribute: the inode's change time in nanoseconds, which
    /// is time_metadata (§5.8.1.4), as Part 2 chose.
    pub fn change(st: Stat) u64 {
        return @as(u64, @bitCast(st.ctime.sec)) *% std.time.ns_per_s +% st.ctime.nsec;
    }
};

pub fn stat(e: *const Export, io: Io, fh: Fh) !Stat {
    _ = io;
    const fd = try e.resolve(&fh, .look);
    defer close(fd);
    return statAt(fd, "");
}

/// `name` in the directory `dirfd`, not following a symlink, or `dirfd`
/// itself when `name` is "", which works on an O_PATH descriptor. statx,
/// because its record is the same on every architecture and its times are
/// 64 bits on the NAS too, where stat64 has 32 without a sign.
pub fn statAt(dirfd: i32, name: [*:0]const u8) !Stat {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | @as(u32, if (name[0] == 0) linux.AT.EMPTY_PATH else 0);
        try check(linux.errno(linux.statx(dirfd, name, flags, linux.STATX.BASIC_STATS, &st)));
        return .{
            .kind = kindOf(st.mode),
            .ino = st.ino,
            .dev = @as(u64, st.dev_major) << 32 | st.dev_minor,
            .rdev = .{ st.rdev_major, st.rdev_minor },
            .mode = st.mode & 0o7777,
            .nlink = st.nlink,
            .uid = st.uid,
            .gid = st.gid,
            .size = st.size,
            .used = st.blocks * 512,
            .atime = .{ .sec = st.atime.sec, .nsec = st.atime.nsec },
            .mtime = .{ .sec = st.mtime.sec, .nsec = st.mtime.nsec },
            .ctime = .{ .sec = st.ctime.sec, .nsec = st.ctime.nsec },
        };
    }
    var st: std.c.Stat = undefined;
    const rc = if (name[0] == 0) std.c.fstat(dirfd, &st) else std.c.fstatat(dirfd, name, &st, std.c.AT.SYMLINK_NOFOLLOW);
    try check(std.posix.errno(rc));
    const rdev: u32 = @bitCast(st.rdev);
    return .{
        .kind = kindOf(st.mode),
        .ino = st.ino,
        .dev = @as(u32, @bitCast(st.dev)),
        .rdev = .{ rdev >> 24, rdev & 0xff_ffff },
        .mode = @as(u32, st.mode) & 0o7777,
        .nlink = st.nlink,
        .uid = st.uid,
        .gid = st.gid,
        .size = @intCast(st.size),
        .used = @as(u64, @intCast(st.blocks)) * 512,
        .atime = time(st.atime()),
        .mtime = time(st.mtime()),
        .ctime = time(st.ctime()),
    };
}

fn kindOf(mode: u32) @FieldType(Stat, "kind") {
    const S = std.posix.S;
    return switch (mode & S.IFMT) {
        S.IFREG => .file,
        S.IFDIR => .directory,
        S.IFLNK => .symlink,
        S.IFBLK => .block,
        S.IFCHR => .character,
        S.IFSOCK => .socket,
        else => .fifo,
    };
}

pub fn time(ts: std.c.timespec) Stat.Time {
    return .{ .sec = @intCast(ts.sec), .nsec = @intCast(ts.nsec) };
}

pub fn openFile(e: *const Export, io: Io, fh: Fh) !Io.File {
    _ = io;
    return .{ .handle = try e.resolve(&fh, .read), .flags = .{ .nonblocking = false } };
}

/// A descriptor on `fh` open for writing. O_NONBLOCK so that opening an
/// inode barge has delegated fails with EWOULDBLOCK rather than blocking
/// on the lease break; the caller maps that to NFS4ERR_DELAY.
pub fn openWrite(e: *const Export, io: Io, fh: Fh) !Io.File {
    _ = io;
    return .{ .handle = try e.resolve(&fh, .write), .flags = .{ .nonblocking = false } };
}

pub const Created = struct { fh: Fh, existed: bool };

/// OPEN with create (§18.16.3-4): `name` in directory `dir`, created
/// with `mode` if it is not there. `exclusive` makes a name already there
/// NFS4ERR_EXIST unless `verifier` (EXCLUSIVE4, EXCLUSIVE4_1) matches a
/// size-0 regular file whose `atime`/`mtime` carry it; UNCHECKED opens
/// it instead, cut to zero bytes when the create attributes set size 0
/// (what O_CREAT|O_TRUNC sends). The create and verifier timestamps run
/// as the squashed client, so permission is the directory's and the file
/// and verifier belong to the client.
pub fn createChild(e: *const Export, dir: Fh, name: []const u8, exclusive: bool, verifier: ?[8]u8, mode: u32, truncate: bool) !Created {
    return e.createChildAs(e.squash, dir, name, exclusive, verifier, mode, truncate);
}

/// `createChild` running under an explicit per-rule `squash` identity.
pub fn createChildAs(e: *const Export, ids: ?Ids, dir: Fh, name: []const u8, exclusive: bool, verifier: ?[8]u8, mode: u32, truncate: bool) !Created {
    var z: [256]u8 = undefined;
    const path = try nameZ(name, &z);
    const dirfd = try e.resolve(&dir, .look);
    defer close(dirfd);
    var existed = false;
    {
        const as = e.enterIds(ids);
        defer e.leave(as);
        const created = if (verifier) |v| createVerified(dirfd, path, mode, v) else openAt(dirfd, path, .create, mode);
        if (created) |fd| {
            close(fd);
        } else |err| {
            if (err != error.Exist or (exclusive and verifier == null)) return err;
            if (verifier) |v| {
                if (!matchesVerifier(dirfd, path, v)) return error.Exist;
            } else {
                existed = true;
                _ = try e.handleAt(dirfd, path); // refuses a file of another mount before it is emptied
                if (truncate) close(try openAt(dirfd, path, .truncate, 0));
            }
        }
    }
    var fh = try e.handleAt(dirfd, path);
    fh.setLabel(dir.label(), name);
    return .{ .fh = fh, .existed = existed };
}

/// `path`, made with the verifier in its times. Where the filesystem has
/// O_TMPFILE the file gets its name last, so that no crash leaves one
/// without the verifier, which would refuse the client's repeated create.
fn createVerified(dirfd: i32, path: [*:0]const u8, mode: u32, verf: [8]u8) !i32 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        if (statAt(dirfd, path)) |_| return error.Exist else |err| if (err != error.NoEnt) return err;
        const rc = linux.openat(dirfd, ".", .{ .ACCMODE = .WRONLY, .TMPFILE = true, .DIRECTORY = true, .CLOEXEC = true }, mode);
        switch (linux.errno(rc)) {
            .OPNOTSUPP => {},
            else => |errno| {
                try check(errno);
                const fd: i32 = @intCast(rc);
                errdefer close(fd);
                try setVerifier(fd, verf);
                var link: [32]u8 = undefined;
                const unnamed = std.fmt.bufPrintSentinel(&link, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
                try rcCheck(linux.linkat(linux.AT.FDCWD, unnamed, dirfd, path, linux.AT.SYMLINK_FOLLOW));
                return fd;
            },
        }
    }
    const fd = try openAt(dirfd, path, .create, mode);
    errdefer close(fd);
    try setVerifier(fd, verf);
    return fd;
}

fn verifierTimes(verf: [8]u8) struct { atime: i64, mtime: i64 } {
    // Same layout as Linux nfsd: 31-bit big-endian seconds in mtime/atime, nsec 0.
    return .{
        .mtime = @intCast(std.mem.readInt(u32, verf[0..4], .big) & 0x7fff_ffff),
        .atime = @intCast(std.mem.readInt(u32, verf[4..8], .big) & 0x7fff_ffff),
    };
}

fn setVerifier(fd: i32, verf: [8]u8) !void {
    const t = verifierTimes(verf);
    if (builtin.os.tag == .linux) {
        const times = [2]std.os.linux.timespec{
            .{ .sec = @intCast(t.atime), .nsec = 0 },
            .{ .sec = @intCast(t.mtime), .nsec = 0 },
        };
        try rcCheck(std.os.linux.futimens(fd, &times));
    } else {
        const times = [2]std.c.timespec{
            .{ .sec = @intCast(t.atime), .nsec = 0 },
            .{ .sec = @intCast(t.mtime), .nsec = 0 },
        };
        try rcCheck(std.c.futimens(fd, &times));
    }
}

fn matchesVerifier(dirfd: i32, path: [*:0]const u8, verf: [8]u8) bool {
    const st = statAt(dirfd, path) catch return false;
    const t = verifierTimes(verf);
    return st.kind == .file and st.size == 0 and
        st.atime.sec == t.atime and st.atime.nsec == 0 and
        st.mtime.sec == t.mtime and st.mtime.nsec == 0;
}

const OpenHow = enum { create, truncate };

fn openAt(dirfd: i32, path: [*:0]const u8, how: OpenHow, mode: u32) !i32 {
    if (builtin.os.tag == .linux) {
        const flags: std.os.linux.O = withLargefile(switch (how) {
            .create => .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
            // O_NONBLOCK: a delegated file is EWOULDBLOCK, not a wait on the lease break
            .truncate => .{ .ACCMODE = .WRONLY, .TRUNC = true, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true },
        });
        const rc = std.os.linux.openat(dirfd, path, flags, mode);
        try rcCheck(rc);
        return @intCast(rc);
    }
    const flags: std.c.O = switch (how) {
        .create => .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
        .truncate => .{ .ACCMODE = .WRONLY, .TRUNC = true, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true },
    };
    const rc = std.c.openat(dirfd, path, flags, @as(std.c.mode_t, @intCast(mode)));
    try rcCheck(rc);
    return rc;
}

/// CREATE (§18.4) of a directory: mkdirat as the squashed client.
pub fn mkdirChild(e: *const Export, dir: Fh, name: []const u8, mode: u32) !Fh {
    return e.mkdirChildAs(e.squash, dir, name, mode);
}

pub fn mkdirChildAs(e: *const Export, ids: ?Ids, dir: Fh, name: []const u8, mode: u32) !Fh {
    var z: [256]u8 = undefined;
    const path = try nameZ(name, &z);
    const dirfd = try e.resolve(&dir, .look);
    defer close(dirfd);
    {
        const as = e.enterIds(ids);
        defer e.leave(as);
        if (builtin.os.tag == .linux)
            try rcCheck(std.os.linux.mkdirat(dirfd, path, mode))
        else
            try rcCheck(std.c.mkdirat(dirfd, path, @intCast(mode)));
    }
    var fh = try e.handleAt(dirfd, path);
    fh.setLabel(dir.label(), name);
    // mkdir leaves out set-gid, and macOS the sticky bit too. One that
    // chmod is refused as well is missing from CREATE's attrset.
    if (mode & 0o7000 != 0 and (try statAt(dirfd, path)).mode & 0o7000 != mode & 0o7000) {
        var setter = try Setter.initAs(e, ids, fh);
        defer setter.deinit();
        setter.chmod(mode) catch {};
    }
    return fh;
}

/// CREATE of a symlink: symlinkat as the squashed client. The target is
/// the client's text, stored as given (§18.4.3).
pub fn symlinkChild(e: *const Export, dir: Fh, name: []const u8, target: []const u8) !Fh {
    return e.symlinkChildAs(e.squash, dir, name, target);
}

pub fn symlinkChildAs(e: *const Export, ids: ?Ids, dir: Fh, name: []const u8, target: []const u8) !Fh {
    var z: [256]u8 = undefined;
    const path = try nameZ(name, &z);
    if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) return error.Invalid;
    var t: [link_max + 1]u8 = undefined;
    if (target.len >= t.len) return error.NameTooLong;
    @memcpy(t[0..target.len], target);
    t[target.len] = 0;
    const dirfd = try e.resolve(&dir, .look);
    defer close(dirfd);
    {
        const as = e.enterIds(ids);
        defer e.leave(as);
        if (builtin.os.tag == .linux)
            try rcCheck(std.os.linux.symlinkat(@ptrCast(&t), dirfd, path))
        else
            try rcCheck(std.c.symlinkat(@ptrCast(&t), dirfd, path));
    }
    var fh = try e.handleAt(dirfd, path);
    fh.setLabel(dir.label(), name);
    return fh;
}

/// REMOVE (§18.25): unlinkat, with AT_REMOVEDIR when the name is a
/// directory, as the squashed client.
pub fn removeChild(e: *const Export, dir: Fh, name: []const u8) !void {
    return e.removeChildAs(e.squash, dir, name);
}

pub fn removeChildAs(e: *const Export, ids: ?Ids, dir: Fh, name: []const u8) !void {
    var z: [256]u8 = undefined;
    const path = try nameZ(name, &z);
    const dirfd = try e.resolve(&dir, .look);
    defer close(dirfd);
    const st = try statAt(dirfd, path);
    // AT_REMOVEDIR: 0x200 on Linux, 0x80 on macOS
    const flags: u32 = if (st.kind != .directory) 0 else if (builtin.os.tag == .linux) 0x200 else 0x80;
    const as = e.enterIds(ids);
    defer e.leave(as);
    if (builtin.os.tag == .linux)
        try rcCheck(std.os.linux.unlinkat(dirfd, path, flags))
    else
        try rcCheck(std.c.unlinkat(dirfd, path, flags));
}

/// RENAME (§18.26): renameat from one directory to another, as the
/// squashed client.
pub fn renameChild(e: *const Export, src: Fh, old: []const u8, dst: Fh, new: []const u8) !void {
    return e.renameChildAs(e.squash, src, old, dst, new);
}

pub fn renameChildAs(e: *const Export, ids: ?Ids, src: Fh, old: []const u8, dst: Fh, new: []const u8) !void {
    var zo: [256]u8 = undefined;
    var zn: [256]u8 = undefined;
    const from = try nameZ(old, &zo);
    const to = try nameZ(new, &zn);
    const sfd = try e.resolve(&src, .look);
    defer close(sfd);
    const dfd = try e.resolve(&dst, .look);
    defer close(dfd);
    const as = e.enterIds(ids);
    defer e.leave(as);
    if (builtin.os.tag == .linux)
        try rcCheck(std.os.linux.renameat(sfd, from, dfd, to))
    else
        try rcCheck(std.c.renameat(sfd, from, dfd, to));
}

/// LINK (§18.9): a new name in `dir` for the file `fh` names. linkat
/// with AT_EMPTY_PATH needs CAP_DAC_READ_SEARCH, which the squashed
/// thread has dropped, so the link is made through the descriptor's
/// /proc/self/fd entry with AT_SYMLINK_FOLLOW (Linux), or the path the
/// kernel has for it (macOS).
pub fn linkChild(e: *const Export, fh: Fh, dir: Fh, name: []const u8) !Fh {
    return e.linkChildAs(e.squash, fh, dir, name);
}

pub fn linkChildAs(e: *const Export, ids: ?Ids, fh: Fh, dir: Fh, name: []const u8) !Fh {
    var z: [256]u8 = undefined;
    const path = try nameZ(name, &z);
    const fd = try e.resolve(&fh, .look);
    defer close(fd);
    const dirfd = try e.resolve(&dir, .look);
    defer close(dirfd);
    var src: [1025]u8 = undefined;
    if (builtin.os.tag == .linux) {
        _ = std.fmt.bufPrintSentinel(&src, "/proc/self/fd/{d}", .{fd}, 0) catch return error.NameTooLong;
    } else {
        var buf: [1024]u8 = undefined;
        const p = pathOf(fd, &buf) orelse return error.Stale;
        @memcpy(src[0..p.len], p);
        src[p.len] = 0;
    }
    {
        const as = e.enterIds(ids);
        defer e.leave(as);
        if (builtin.os.tag == .linux)
            try rcCheck(std.os.linux.linkat(std.os.linux.AT.FDCWD, @ptrCast(&src), dirfd, path, std.os.linux.AT.SYMLINK_FOLLOW))
        else
            try rcCheck(std.c.linkat(std.c.AT.FDCWD, @ptrCast(&src), dirfd, path, 0));
    }
    var out = try e.handleAt(dirfd, path);
    out.setLabel(dir.label(), name);
    return out;
}

/// A time SETATTR sets: the server's clock, or the client's value.
pub const SetTime = union(enum) { now, at: Stat.Time };

/// SETATTR's changes to the file `fh` names (§18.30), each made as the
/// squashed client through the descriptor's /proc/self/fd entry (Linux)
/// or the path the kernel has for it (macOS), so the kernel's rules
/// apply: only the owner chmods or sets an explicit time, write
/// permission truncates or sets the time to now, and nobody gives a
/// file away (EPERM).
pub const Setter = struct {
    e: *const Export,
    fd: i32,
    squash: ?Ids = null,
    path: [1025]u8 = undefined,
    /// Run chmod and utimes with barge's own ids, not the squashed
    /// client's: for a file the squashed client may write but does not
    /// own (see Server.setattr).
    own_ids: bool = false,

    fn enter(st: *const Setter) bool {
        return if (st.own_ids) false else st.e.enterIds(st.squash);
    }

    pub fn init(e: *const Export, fh: Fh) !Setter {
        return initAs(e, e.squash, fh);
    }

    pub fn initAs(e: *const Export, ids: ?Ids, fh: Fh) !Setter {
        var st: Setter = .{ .e = e, .fd = try e.resolve(&fh, .look), .squash = ids };
        errdefer close(st.fd);
        if (builtin.os.tag == .linux) {
            _ = std.fmt.bufPrintSentinel(&st.path, "/proc/self/fd/{d}", .{st.fd}, 0) catch return error.NameTooLong;
        } else {
            var buf: [1024]u8 = undefined;
            const p = pathOf(st.fd, &buf) orelse return error.Stale;
            @memcpy(st.path[0..p.len], p);
            st.path[p.len] = 0;
        }
        return st;
    }

    pub fn deinit(st: *Setter) void {
        close(st.fd);
    }

    fn z(st: *const Setter) [*:0]const u8 {
        return @ptrCast(&st.path);
    }

    pub fn truncate(st: *const Setter, size: u64) !void {
        if (size > std.math.maxInt(i64)) return error.FileTooBig;
        const as = st.e.enterIds(st.squash);
        defer st.e.leave(as);
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            // O_NONBLOCK: a delegated file is EWOULDBLOCK (NFS4ERR_DELAY), not a wait
            const rc = linux.openat(linux.AT.FDCWD, st.z(), withLargefile(.{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }), 0);
            try rcCheck(rc);
            defer close(@intCast(rc));
            try rcCheck(linux.ftruncate(@intCast(rc), @intCast(size)));
        } else {
            const fd = std.c.open(st.z(), .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true });
            if (fd < 0) try rcCheck(fd);
            defer close(fd);
            try rcCheck(std.c.ftruncate(fd, @intCast(size)));
        }
    }

    pub fn chmod(st: *const Setter, mode: u32) !void {
        const as = st.enter();
        defer st.e.leave(as);
        if (builtin.os.tag == .linux)
            try rcCheck(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, st.z(), mode))
        else
            try rcCheck(std.c.fchmodat(std.c.AT.FDCWD, st.z(), @intCast(mode), std.c.AT.SYMLINK_NOFOLLOW));
    }

    /// -1 leaves an id as it is.
    pub fn chown(st: *const Setter, uid: ?u32, gid: ?u32) !void {
        const keep: u32 = 0xffff_ffff;
        const as = st.e.enterIds(st.squash);
        defer st.e.leave(as);
        if (builtin.os.tag == .linux)
            try rcCheck(std.os.linux.fchownat(std.os.linux.AT.FDCWD, st.z(), uid orelse keep, gid orelse keep, 0))
        else
            try rcCheck(std.c.fchownat(std.c.AT.FDCWD, st.z(), uid orelse keep, gid orelse keep, std.c.AT.SYMLINK_NOFOLLOW));
    }

    pub fn utimes(st: *const Setter, atime: ?SetTime, mtime: ?SetTime) !void {
        const as = st.enter();
        defer st.e.leave(as);
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            // 64-bit times on the NAS too, whose own timespec ends in 2038
            const times = [2]linux.kernel_timespec{ spec(linux.kernel_timespec, linux.UTIME, atime), spec(linux.kernel_timespec, linux.UTIME, mtime) };
            const number: linux.SYS = if (@hasField(linux.SYS, "utimensat_time64")) .utimensat_time64 else .utimensat;
            try rcCheck(linux.syscall4(number, @as(u32, @bitCast(@as(i32, linux.AT.FDCWD))), @intFromPtr(st.z()), @intFromPtr(&times), 0));
        } else {
            const times = [2]std.c.timespec{ spec(std.c.timespec, std.c.UTIME, atime), spec(std.c.timespec, std.c.UTIME, mtime) };
            try rcCheck(std.c.utimensat(std.c.AT.FDCWD, st.z(), &times, std.c.AT.SYMLINK_NOFOLLOW));
        }
    }

    fn spec(comptime T: type, comptime U: type, t: ?SetTime) T {
        const v = t orelse return .{ .sec = 0, .nsec = U.OMIT.nsec };
        return switch (v) {
            .now => .{ .sec = 0, .nsec = U.NOW.nsec },
            .at => |at| .{ .sec = at.sec, .nsec = @intCast(at.nsec) }, // readSettable has checked nsec
        };
    }
};

/// What the squashed client may do to a file of this mode and owner, by
/// the mode bits of its class: owner, group, or other. With no squash,
/// barge's own ids decide, and root may do anything but execute a file
/// that nobody may. Returns the r, w and x bits (4, 2, 1).
pub fn rights(e: *const Export, st: Stat) u32 {
    return rightsFor(e.squash, st);
}

pub fn rightsFor(squash_ids: ?Ids, st: Stat) u32 {
    const ids = squash_ids orelse {
        const directory = st.kind == .directory or st.kind == .attrdir;
        return if (directory or st.mode & 0o111 != 0) 7 else 6;
    };
    if (st.uid == ids.uid) return (st.mode >> 6) & 7;
    if (st.gid == ids.gid) return (st.mode >> 3) & 7;
    return st.mode & 7;
}

/// A data operation on a regular file: READ, READ_PLUS, SEEK and the COPY
/// and CLONE source (`want` 4), ALLOCATE, DEALLOCATE and the CLONE target
/// (2). nfsd asks these with NFSD_MAY_OWNER_OVERRIDE (nfs4_check_file,
/// nfsd_file_acquire), whatever the stateid: the owner passes whatever the
/// mode, so a file created with mode 0, or chmod'ed to 0 after its OPEN,
/// still reads and writes, and anyone else may read on the execute bit
/// (nfsd_permission's MAY_EXEC retry). Directories get no override
/// (nfsd_open), so LOOKUP and READDIR ask `rights` alone.
pub fn mayData(e: *const Export, st: Stat, want: u32) bool {
    return mayDataFor(e.squash, st, want);
}

pub fn mayDataFor(squash_ids: ?Ids, st: Stat, want: u32) bool {
    if (squash_ids) |ids| if (st.uid == ids.uid) return true;
    const may = rightsFor(squash_ids, st);
    return may & want == want or (want == 4 and may & 1 != 0);
}

pub const StatFs = struct {
    id: u64 = 0,
    clone_blksize: u32 = 4096,
    space_avail: u64 = 0,
    space_free: u64 = 0,
    space_total: u64 = 0,
    files_free: u64 = 0,
    files_total: u64 = 0,
};

/// The ARM EABI `struct statfs64`, packed to 84 bytes, from fstatfs64 for
/// the same reason `stat` uses fstatat64.
const RawStatFs = if (@sizeOf(usize) == 8) extern struct {
    type: u64,
    bsize: u64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    namelen: u64,
    frsize: u64,
    flags: u64,
    spare: [4]u64,
} else extern struct {
    type: u32,
    bsize: u32,
    blocks: u64 align(4),
    bfree: u64 align(4),
    bavail: u64 align(4),
    files: u64 align(4),
    ffree: u64 align(4),
    fsid: [2]i32,
    namelen: u32,
    frsize: u32, // the unit of blocks; bsize is the preferred I/O size
    flags: u32,
    spare: [4]u32,
};

/// The export's filesystem: space and inodes, for df.
pub fn statfs(e: *const Export) !StatFs {
    if (builtin.os.tag == .linux) {
        var raw: RawStatFs = undefined;
        const rc = if (@hasField(std.os.linux.SYS, "fstatfs64"))
            std.os.linux.syscall3(.fstatfs64, @as(usize, @bitCast(@as(isize, e.dir.handle))), @sizeOf(RawStatFs), @intFromPtr(&raw))
        else
            std.os.linux.syscall2(.fstatfs, @as(usize, @bitCast(@as(isize, e.dir.handle))), @intFromPtr(&raw));
        try rcCheck(rc);
        return .{
            .id = @as(u64, e.index) + 1,
            .clone_blksize = @intCast(raw.bsize),
            .space_avail = raw.bavail * raw.frsize,
            .space_free = raw.bfree * raw.frsize,
            .space_total = raw.blocks * raw.frsize,
            .files_free = raw.ffree,
            .files_total = raw.files,
        };
    }
    var fs: Statfs = undefined;
    if (fstatfs(e.dir.handle, &fs) != 0) return error.NoFsid;
    return .{
        .id = @as(u64, e.index) + 1,
        .clone_blksize = fs.bsize,
        .space_avail = fs.bavail * fs.bsize,
        .space_free = fs.bfree * fs.bsize,
        .space_total = fs.blocks * fs.bsize,
        .files_free = fs.ffree,
        .files_total = fs.files,
    };
}

pub fn open(e: *const Export, io: Io, fh: Fh) !Io.Dir {
    _ = io;
    return .{ .handle = try e.resolve(&fh, .list) };
}

// ---------------------------------------------------------------------------
// Named attributes as the file's extended attributes: "user.<name>" on
// Linux, the name itself on macOS. Each call goes through the file's
// /proc/self/fd entry (or its path on macOS) as the squashed client, so
// reading needs read permission and changing needs write permission.

/// The largest value Linux keeps (XATTR_SIZE_MAX).
pub const xattr_max = 65536;

const XattrPath = struct {
    fd: i32,
    path: [1025]u8 = undefined,
    name: [300]u8 = undefined,

    fn open(e: *const Export, base: Fh, attr: []const u8) !XattrPath {
        // the calls below take the name as a C string, which a NUL would cut to another attribute's
        if (std.mem.indexOfScalar(u8, attr, 0) != null) return error.BadName;
        var x: XattrPath = .{ .fd = try e.resolve(&base, .look) };
        errdefer close(x.fd);
        if (builtin.os.tag == .linux) {
            _ = std.fmt.bufPrintSentinel(&x.path, "/proc/self/fd/{d}", .{x.fd}, 0) catch return error.NameTooLong;
            _ = std.fmt.bufPrintSentinel(&x.name, "user.{s}", .{attr}, 0) catch return error.NameTooLong;
        } else {
            var buf: [1024]u8 = undefined;
            const where = pathOf(x.fd, &buf) orelse return error.Stale;
            @memcpy(x.path[0..where.len], where);
            x.path[where.len] = 0;
            _ = std.fmt.bufPrintSentinel(&x.name, "{s}", .{attr}, 0) catch return error.NameTooLong;
        }
        return x;
    }

    fn deinit(x: *XattrPath) void {
        close(x.fd);
    }

    fn p(x: *const XattrPath) [*:0]const u8 {
        return @ptrCast(&x.path);
    }

    fn n(x: *const XattrPath) [*:0]const u8 {
        return @ptrCast(&x.name);
    }
};

extern "c" fn getxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?[*]u8, size: usize, position: u32, options: c_int) isize;
extern "c" fn setxattr(path: [*:0]const u8, name: [*:0]const u8, value: [*]const u8, size: usize, position: u32, options: c_int) c_int;
extern "c" fn removexattr(path: [*:0]const u8, name: [*:0]const u8, options: c_int) c_int;
extern "c" fn listxattr(path: [*:0]const u8, names: ?[*]u8, size: usize, options: c_int) isize;
const darwin_nofollow: c_int = 1;

fn sizeResult(rc: anytype) !usize {
    try rcCheck(rc);
    return @intCast(rc);
}

/// The length of attribute `attr`'s value; error.NoAttr when it has none.
pub fn xattrSize(e: *const Export, base: Fh, attr: []const u8) !usize {
    return e.xattrSizeAs(e.squash, base, attr);
}

pub fn xattrSizeAs(e: *const Export, ids: ?Ids, base: Fh, attr: []const u8) !usize {
    var x = try XattrPath.open(e, base, attr);
    defer x.deinit();
    const as = e.enterIds(ids);
    defer e.leave(as);
    if (builtin.os.tag == .linux) return sizeResult(std.os.linux.getxattr(x.p(), x.n(), undefined, 0));
    return sizeResult(getxattr(x.p(), x.n(), null, 0, 0, darwin_nofollow));
}

/// The value of attribute `attr` of `base`, into `buf` (xattr_max bytes).
pub fn xattrGet(e: *const Export, base: Fh, attr: []const u8, buf: []u8) !usize {
    return e.xattrGetAs(e.squash, base, attr, buf);
}

pub fn xattrGetAs(e: *const Export, ids: ?Ids, base: Fh, attr: []const u8, buf: []u8) !usize {
    var x = try XattrPath.open(e, base, attr);
    defer x.deinit();
    const as = e.enterIds(ids);
    defer e.leave(as);
    if (builtin.os.tag == .linux) return sizeResult(std.os.linux.getxattr(x.p(), x.n(), buf.ptr, buf.len));
    return sizeResult(getxattr(x.p(), x.n(), buf.ptr, buf.len, 0, darwin_nofollow));
}

pub const SetHow = enum { any, create, replace };

pub fn xattrSet(e: *const Export, base: Fh, attr: []const u8, value: []const u8, how: SetHow) !void {
    return e.xattrSetAs(e.squash, base, attr, value, how);
}

pub fn xattrSetAs(e: *const Export, ids: ?Ids, base: Fh, attr: []const u8, value: []const u8, how: SetHow) !void {
    var x = try XattrPath.open(e, base, attr);
    defer x.deinit();
    const as = e.enterIds(ids);
    defer e.leave(as);
    if (builtin.os.tag == .linux) {
        const flags: usize = switch (how) {
            .any => 0,
            .create => 1, // XATTR_CREATE
            .replace => 2, // XATTR_REPLACE
        };
        return rcCheck(std.os.linux.setxattr(x.p(), x.n(), value.ptr, value.len, flags));
    }
    const flags: c_int = darwin_nofollow | @as(c_int, switch (how) {
        .any => 0,
        .create => 2,
        .replace => 4,
    });
    return rcCheck(setxattr(x.p(), x.n(), value.ptr, value.len, 0, flags));
}

pub fn xattrRemove(e: *const Export, base: Fh, attr: []const u8) !void {
    return e.xattrRemoveAs(e.squash, base, attr);
}

pub fn xattrRemoveAs(e: *const Export, ids: ?Ids, base: Fh, attr: []const u8) !void {
    var x = try XattrPath.open(e, base, attr);
    defer x.deinit();
    const as = e.enterIds(ids);
    defer e.leave(as);
    if (builtin.os.tag == .linux) return rcCheck(std.os.linux.removexattr(x.p(), x.n()));
    return rcCheck(removexattr(x.p(), x.n(), darwin_nofollow));
}

/// The names of `base`'s attributes, NUL after each, the "user." prefix
/// already taken off (Linux) and every other namespace left out.
pub fn xattrList(e: *const Export, base: Fh, buf: []u8) ![]const u8 {
    var x = try XattrPath.open(e, base, "");
    defer x.deinit();
    var raw: [xattr_max]u8 = undefined;
    const len = if (builtin.os.tag == .linux)
        try sizeResult(std.os.linux.listxattr(x.p(), &raw, raw.len))
    else
        try sizeResult(listxattr(x.p(), &raw, raw.len, darwin_nofollow));
    var out: usize = 0;
    var it = std.mem.splitScalar(u8, raw[0..len], 0);
    while (it.next()) |name| {
        if (name.len == 0) continue;
        const shown = if (builtin.os.tag == .linux) (if (std.mem.startsWith(u8, name, "user.")) name[5..] else continue) else name;
        if (shown.len == 0 or out + shown.len + 1 > buf.len) continue;
        @memcpy(buf[out..][0..shown.len], shown);
        buf[out + shown.len] = 0;
        out += shown.len + 1;
    }
    return buf[0..out];
}

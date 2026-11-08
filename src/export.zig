//! Filesystem handles, export confinement and file access.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");

/// One directory, served read-only. A filehandle is the filesystem's own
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

pub const Fh = struct {
    buf: [max_len]u8 = undefined,
    len: u8 = 0,
    /// The path below the export the handle had when barge last
    /// resolved it, for the log only.
    text: [max_label]u8 = undefined,
    text_len: u8 = 0,

    pub const max_len = 128; // NFS4_FHSIZE
    pub const tag_len = 8;
    pub const max_label = 96;

    /// The handle as sent on the wire: the kernel's handle type in one
    /// byte, the kernel's handle, and the tag.
    pub fn wire(fh: *const Fh) []const u8 {
        return fh.buf[0..fh.len];
    }

    pub fn label(fh: *const Fh) []const u8 {
        return fh.text[0..fh.text_len];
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

pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

const Tag = std.crypto.auth.siphash.SipHash64(2, 4);

/// struct file_handle from name_to_handle_at(2), with room for the
/// largest kernel handle that fits once the type byte and the tag are
/// added.
const KernelHandle = extern struct {
    bytes: u32,
    kind: i32,
    fid: [Fh.max_len - 1 - Fh.tag_len]u8,
};

/// The filehandle for a kernel handle: its type, its bytes, and a
/// SipHash-2-4 of the two under barge's key.
pub fn sign(e: *const Export, kind: u8, fid: []const u8) Fh {
    var fh: Fh = .{ .len = @intCast(1 + fid.len + Fh.tag_len) };
    fh.buf[0] = kind;
    @memcpy(fh.buf[1..][0..fid.len], fid);
    Tag.create(fh.buf[1 + fid.len ..][0..Fh.tag_len], fh.buf[0 .. 1 + fid.len], &e.key);
    return fh;
}

/// A filehandle from the wire. One of the wrong size is malformed; one
/// whose tag is not the one barge would write is not barge's.
pub fn decode(e: *const Export, raw: []const u8) error{ BadHandle, Forged }!Fh {
    if (raw.len < 1 + 4 + Fh.tag_len or raw.len > Fh.max_len) return error.BadHandle;
    const body = raw[0 .. raw.len - Fh.tag_len];
    var tag: [Fh.tag_len]u8 = undefined;
    Tag.create(&tag, body, &e.key);
    if (!std.crypto.timing_safe.eql([Fh.tag_len]u8, tag, raw[body.len..][0..Fh.tag_len].*)) return error.Forged;
    var fh: Fh = .{ .len = @intCast(raw.len) };
    @memcpy(fh.buf[0..raw.len], raw);
    return fh;
}

pub fn check(errno: std.posix.E) !void {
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
        else => |other| std.posix.unexpectedErrno(other),
    };
}

/// The handle for `name` in the directory `dirfd`, or for `dirfd`
/// itself when `name` is "". A symlink gets a handle of its own.
pub fn handleAt(e: *const Export, dirfd: i32, name: [*:0]const u8) !Fh {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var h: KernelHandle = .{ .bytes = @sizeOf(@FieldType(KernelHandle, "fid")), .kind = 0, .fid = undefined };
        var mount_id: i32 = 0;
        const flags: u32 = if (name[0] == 0) linux.AT.EMPTY_PATH else 0;
        try check(linux.errno(linux.name_to_handle_at(dirfd, name, @ptrCast(&h), &mount_id, flags)));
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

/// A descriptor on the file `fh` names, found by its handle and not by
/// a path. On Linux that is open_by_handle_at against the export's
/// filesystem, with O_PATH to look, which needs no permission on the file
/// and works on a symlink. On macOS it is the path fsgetpath gives for
/// the inode, which has to be inside the export.
pub fn resolve(e: *const Export, fh: *const Fh, how: How) !i32 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var h: KernelHandle = .{ .bytes = fh.len - 1 - Fh.tag_len, .kind = fh.buf[0], .fid = undefined };
        @memcpy(h.fid[0..h.bytes], fh.buf[1..][0..h.bytes]);
        const flags: linux.O = switch (how) {
            .look => .{ .PATH = true, .CLOEXEC = true },
            .read => .{ .CLOEXEC = true },
            .write => .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true },
            .list => .{ .DIRECTORY = true, .CLOEXEC = true },
        };
        const rc = linux.syscall3(.open_by_handle_at, @as(usize, @bitCast(@as(isize, e.dir.handle))), @intFromPtr(&h), @as(u32, @bitCast(flags)));
        try check(linux.errno(rc));
        return @intCast(rc);
    }
    if (fh.len != 1 + 8 + Fh.tag_len or fh.buf[0] != 0) return error.Stale;
    var path: [1024]u8 = undefined;
    const n = fsgetpath(&path, path.len, &e.fsid, std.mem.readInt(u64, fh.buf[1..9], .little));
    if (n <= 0) return error.Stale;
    if (e.below(std.mem.sliceTo(&path, 0)) == null) return error.Stale;
    const flags: std.c.O = switch (how) {
        .look => .{ .SYMLINK = true, .CLOEXEC = true },
        .read => .{ .NOFOLLOW = true, .CLOEXEC = true },
        .write => .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true },
        .list => .{ .DIRECTORY = true, .CLOEXEC = true },
    };
    const fd = std.c.open(@ptrCast(&path), flags);
    if (fd < 0) try check(std.posix.errno(fd));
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
    const prefix = e.prefix[0..e.prefix_len];
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    if (path.len == prefix.len) return "/";
    if (path[prefix.len] != '/') return null;
    return path[prefix.len..];
}

/// The label for `fh`, from the descriptor `fd` on it. A file the kernel
/// found by handle with nothing in the dentry cache has no parent, and
/// /proc/self/fd names it "/"; the label is then its inode number.
pub fn describe(e: *const Export, fh: *Fh, fd: i32, ino: u64) void {
    var buf: [1024]u8 = undefined;
    if (pathOf(fd, &buf)) |path| if (e.below(path)) |rest| return fh.setLabel(rest, "");
    var num: [24]u8 = undefined;
    fh.setLabel(std.fmt.bufPrint(&num, "inode {d}", .{ino}) catch "?", "");
}

/// The export: its handle and the path every other must start with.
pub fn init(dir: Io.Dir, name: []const u8, key: [16]u8) !Export {
    var e: Export = .{ .dir = dir, .name = name, .key = key };
    var buf: [1024]u8 = undefined;
    const path = pathOf(dir.handle, &buf) orelse return error.NoPath;
    @memcpy(e.prefix[0..path.len], path);
    e.prefix_len = path.len;
    if (builtin.os.tag != .linux) {
        var fs: Statfs = undefined;
        if (fstatfs(dir.handle, &fs) != 0) return error.NoFsid;
        e.fsid = fs.fsid;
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
    var buf: [1024]u8 = undefined;
    const rest = e.below(pathOf(up, &buf) orelse return error.Stale) orelse return error.Outside;
    var p = try e.handleAt(up, "");
    p.setLabel(rest, "");
    return p;
}

/// PUTFH's check: the inode the handle names, if it still has a name.
/// An inode that is still open somewhere, as a delegated file is in
/// barge, outlives its last name, and open_by_handle_at still finds it;
/// a link count of 0 is NFS4ERR_STALE as surely as ESTALE is.
pub fn find(e: *const Export, fh: *Fh) !Stat {
    const fd = try e.resolve(fh, .look);
    defer close(fd);
    const st = try statAt(fd, "");
    if (st.nlink == 0) return error.Unlinked;
    e.describe(fh, fd, st.ino);
    return st;
}

pub const Stat = struct {
    kind: enum { file, directory, symlink, other },
    ino: u64,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    size: u64,
    atime: Time,
    mtime: Time,
    ctime: Time,

    pub const Time = struct { sec: i64, nsec: u32 };

    /// The change attribute: the inode's change time in nanoseconds, which
    /// is time_metadata (§5.8.1.4), as Part 2 chose.
    pub fn change(st: Stat) u64 {
        return @as(u64, @intCast(st.ctime.sec)) * std.time.ns_per_s + st.ctime.nsec;
    }
};

/// The kernel's own stat record. std's File.Stat has no uid or gid, and
/// the Linux build links no libc, so on Linux this is the ARM EABI
/// `struct stat64` and the fstatat64 syscall; elsewhere it is libc's
/// fstatat.
pub const Raw = switch (builtin.os.tag) {
    .linux => extern struct {
        dev: u64,
        pad0: [4]u8,
        ino_truncated: u32,
        mode: u32,
        nlink: u32,
        uid: u32,
        gid: u32,
        rdev: u64,
        pad3: [4]u8,
        size: i64,
        blksize: u32,
        blocks: u64,
        atime: u32,
        atime_nsec: u32,
        mtime: u32,
        mtime_nsec: u32,
        ctime: u32,
        ctime_nsec: u32,
        ino: u64,
    },
    else => std.c.Stat,
};

pub fn stat(e: *const Export, io: Io, fh: Fh) !Stat {
    _ = io;
    const fd = try e.resolve(&fh, .look);
    defer close(fd);
    return statAt(fd, "");
}

/// `name` in the directory `dirfd`, not following a symlink, or `dirfd`
/// itself when `name` is "": fstatat64 with AT_EMPTY_PATH, which works
/// on an O_PATH descriptor.
pub fn statAt(dirfd: i32, name: [*:0]const u8) !Stat {
    var st: Raw = undefined;
    const rc = if (builtin.os.tag == .linux)
        std.os.linux.syscall4(.fstatat64, @as(usize, @bitCast(@as(isize, dirfd))), @intFromPtr(name), @intFromPtr(&st), if (name[0] == 0) 0x1100 else 0x100) // AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW
    else if (name[0] == 0)
        std.c.fstat(dirfd, &st)
    else
        std.c.fstatat(dirfd, name, &st, std.c.AT.SYMLINK_NOFOLLOW);
    try check(std.posix.errno(rc));
    const mode: u32 = @intCast(st.mode);
    return .{
        .kind = switch (mode & std.posix.S.IFMT) {
            std.posix.S.IFREG => .file,
            std.posix.S.IFDIR => .directory,
            std.posix.S.IFLNK => .symlink,
            else => .other,
        },
        .ino = @intCast(st.ino),
        .mode = mode & 0o7777,
        .nlink = @intCast(st.nlink),
        .uid = @intCast(st.uid),
        .gid = @intCast(st.gid),
        .size = @intCast(st.size),
        .atime = if (builtin.os.tag == .linux) .{ .sec = st.atime, .nsec = st.atime_nsec } else time(st.atime()),
        .mtime = if (builtin.os.tag == .linux) .{ .sec = st.mtime, .nsec = st.mtime_nsec } else time(st.mtime()),
        .ctime = if (builtin.os.tag == .linux) .{ .sec = st.ctime, .nsec = st.ctime_nsec } else time(st.ctime()),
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

/// Create `name` in directory `dir` (O_CREAT, 0644) and return its handle,
/// openat from the directory's descriptor. `exclusive` adds O_EXCL, so a
/// name already there is EEXIST (error.Exist -> NFS4ERR_EXIST), which the
/// GUARDED and EXCLUSIVE create modes want; UNCHECKED (exclusive false)
/// opens an existing name instead.
pub fn createChild(e: *const Export, dir: Fh, name: []const u8, exclusive: bool) !Fh {
    if (!validName(name)) return error.BadName;
    var z: [256]u8 = undefined;
    if (name.len >= z.len) return error.NameTooLong;
    @memcpy(z[0..name.len], name);
    z[name.len] = 0;
    const dirfd = try e.resolve(&dir, .list);
    defer close(dirfd);
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.openat(dirfd, @ptrCast(&z), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = exclusive, .CLOEXEC = true }, 0o644);
        try check(std.os.linux.errno(rc));
        close(@intCast(rc));
    } else {
        const rc = std.c.openat(dirfd, @ptrCast(&z), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = exclusive, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
        if (rc < 0) try check(std.posix.errno(rc));
        close(rc);
    }
    var fh = try e.handleAt(dirfd, @ptrCast(&z));
    fh.setLabel(dir.label(), name);
    return fh;
}

pub fn open(e: *const Export, io: Io, fh: Fh) !Io.Dir {
    _ = io;
    return .{ .handle = try e.resolve(&fh, .list) };
}

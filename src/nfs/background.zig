//! Lease sweeping and Linux kernel delegation notifications.
const std = @import("std");
const Io = std.Io;
const Nfs4 = @import("protocol.zig");
const logging = @import("../log.zig");
const log = logging.log;

/// nfsd calls its sweeper the laundromat. Every third of a lease, release
/// what clients that fell silent for a whole lease were holding.
pub fn laundromat(io: Io, server: *Nfs4.Server) void {
    while (true) {
        // a third of a lease, and at most 10 s, so that a lease break whose
        // signal was lost waits at most that long for sweepDelegs
        io.sleep(.fromSeconds(@min(10, @max(1, server.limits.lease / 3))), .awake) catch return;
        server.hold();
        _ = server.expire();
        if (Nfs4.delegations) server.sweepDelegs();
        server.sweepDeny();
        server.purgeRecords();
        server.release();
    }
}

/// The kernel says a lease is broken with lease_signal, which main blocks in
/// every thread so that it waits in a signalfd (SIGUSR1 too: it toggles the
/// per-operation log), and that an inode changed
/// with an inotify event. This thread waits on both and starts the recalls,
/// and sends the ones put off for a while when their time comes.
pub fn recaller(server: *Nfs4.Server, signals: i32) void {
    const linux = std.os.linux;
    var fds = [_]linux.pollfd{
        .{ .fd = signals, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = server.notify, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = server.wake, .events = linux.POLL.IN, .revents = 0 },
    };
    while (true) {
        // recalls put off by NFS4ERR_DELAY or a fresh BIND_CONN_TO_SESSION
        server.hold();
        const due = server.recallsDue();
        const wait: i32 = if (due == 0) -1 else @intCast(std.math.clamp(due - server.millis(), 0, 60_000));
        server.release();
        const ready = linux.poll(&fds, fds.len, wait);
        if (linux.errno(ready) == .INTR) continue;
        if (linux.errno(ready) != .SUCCESS) return log("recaller: {t}", .{linux.errno(ready)});
        if (fds[2].revents != 0) {
            var count: u64 = 0;
            _ = linux.read(server.wake, @ptrCast(&count), 8);
        }
        if (fds[0].revents != 0) {
            var info: linux.signalfd_siginfo = undefined;
            const n = linux.read(signals, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo));
            if (linux.errno(n) == .SUCCESS and info.signo == @backingInt(linux.SIG.USR1)) {
                const on = !@atomicLoad(bool, &logging.verbose, .monotonic);
                @atomicStore(bool, &logging.verbose, on, .monotonic);
                log("SIGUSR1: per-operation logging {s}", .{if (on) "on" else "off"});
            } else if (linux.errno(n) == .SUCCESS) {
                server.hold();
                server.leaseBroken(info.fd);
                server.release();
            }
        }
        if (fds[1].revents != 0) {
            server.hold();
            drainNotifications(server);
            server.release();
        }
    }
}

/// Read and dispatch under the same lock so a holder's RENAME can drain
/// its own MOVE_SELF before ending the change. The fd is nonblocking.
/// Limit the work per turn even if other files keep changing.
pub fn drainNotifications(server: *Nfs4.Server) void {
    const linux = std.os.linux;
    for (0..64) |_| {
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        const n = linux.read(server.notify, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return,
        }
        var at: usize = 0;
        while (at < n) {
            const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[at]));
            at += @sizeOf(linux.inotify_event) + ev.len;
            if (ev.mask & linux.IN.Q_OVERFLOW != 0) {
                log("inotify: the event queue overflowed; checking every delegation", .{});
                server.sweepDelegs();
            } else if (ev.mask & linux.IN.MOVE_SELF != 0) {
                server.fileMoved(ev.wd);
            } else if (ev.mask & linux.IN.ATTRIB != 0) {
                server.fileChanged(ev.wd, "had its links, mode or times changed");
            }
            // IN_IGNORED: a watch freeDeleg removed; nothing to do
        }
        if (n < buf.len) return;
    }
}

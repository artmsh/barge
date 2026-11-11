//! What the pure-vs-generated comparisons share: an allocator that counts,
//! and a loop that times a parse and reports one line.
//!
//! Each project builds its benchmark with exactly one parser linked in
//! (`pure`, `kaitai`, or `none` as the baseline), so the size of the binary
//! says what the parser costs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Counting = struct {
    child: Allocator,
    allocations: usize = 0,
    bytes: usize = 0,
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *Counting, old: usize, new: usize) void {
        if (new > old) self.bytes += new - old;
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.allocations += 1;
        self.grow(0, len);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.grow(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.grow(memory.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
        self.live -= memory.len;
    }
};

/// Runs `parse(gpa, input)` `iterations` times and prints the cost of one
/// call. `parse` returns a checksum of what it parsed, so the work cannot be
/// optimised away and two parsers can be seen to agree.
pub fn run(
    io: std.Io,
    label: []const u8,
    input: []const u8,
    iterations: usize,
    comptime parse: fn (Allocator, []const u8) anyerror!u64,
) !void {
    var counting: Counting = .{ .child = std.heap.smp_allocator };
    const gpa = counting.allocator();

    // one counted call for the allocation figures
    var checksum = try parse(gpa, input);
    const allocations = counting.allocations;
    const bytes = counting.bytes;
    const peak = counting.peak;

    var best: i96 = std.math.maxInt(i96);
    for (0..5) |_| {
        const start = std.Io.Timestamp.now(io, .awake);
        for (0..iterations) |_| {
            // a decode that allocates nothing is a pure function of its input,
            // and would otherwise be computed once, outside the loop
            var opaque_input = input;
            std.mem.doNotOptimizeAway(&opaque_input);
            checksum +%= try parse(std.heap.smp_allocator, opaque_input);
        }
        const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
        best = @min(best, elapsed);
    }

    var buf: [256]u8 = undefined;
    var fw: std.Io.File.Writer = .initStreaming(.stdout(), io, &buf);
    try fw.interface.print("{s} ns_per_parse={d} allocations={d} bytes_allocated={d} peak_bytes={d} checksum={x}\n", .{
        label, @divTrunc(best, @as(i96, @intCast(iterations))), allocations, bytes, peak, checksum,
    });
    try fw.interface.flush();
}

pub fn fold(sum: u64, value: anytype) u64 {
    return (sum ^ @as(u64, @intCast(value))) *% 0x100000001b3;
}

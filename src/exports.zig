//! Multi-export table (/etc/exports format), per-host rules and NFSv4 pseudo-filesystem.
const std = @import("std");
const Io = std.Io;
const Allow = @import("allow.zig");
const Export = @import("export.zig");
const log = @import("log.zig").log;

const Exports = @This();

pub const max_exports = 64;
pub const max_rules = 128;
pub const max_nodes = 256;
pub const max_children = 256;
/// No export has this table slot, or this number (it is Fh.pseudo_export).
const none: u8 = 0xff;
pub const default_anon: Export.Ids = .{ .uid = 65534, .gid = 65534 };

key: [16]u8 = @splat(0),
count: u8 = 0,
entries: [max_exports]Entry = undefined,
/// The table slot of each export number (Export.index), or `none`.
slots: [256]u8 = @splat(none),
rules: [max_rules]Rule = undefined,
rules_len: u16 = 0,
nodes: [max_nodes]PseudoNode = undefined,
nodes_len: u16 = 0,
children: [max_children]PseudoChild = undefined,
children_len: u16 = 0,
buf: [16384]u8 = undefined,
buf_len: u16 = 0,
/// Where the names buildTree interns begin in `buf`.
tree_start: u16 = 0,
root_is_pseudo: bool = false,
root_export: u8 = 0,
has_nested: bool = false,
groups: [32]u32 = undefined,
groups_len: u32 = 0,

pub const Rule = struct {
    allow: Allow = .{},
    writable: bool = false,
    squash: ?Export.Ids = null,

    /// Most specific matching prefix length (0 for wildcard `*`, 1..32 for CIDR/host),
    /// or null when `peer` is outside this rule's allowlist.
    fn matchSpecificity(r: *const Rule, peer: Io.net.IpAddress) ?u8 {
        if (r.allow.len == 0) return 0;
        if (peer != .ip4) return null;
        const addr = std.mem.readInt(u32, &peer.ip4.bytes, .big);
        var best: ?u8 = null;
        for (r.allow.nets[0..r.allow.len]) |net| {
            if ((addr & net.mask) != net.addr) continue;
            const bits: u8 = @intCast(@popCount(net.mask));
            if (best == null or bits > best.?) best = bits;
        }
        return best;
    }
};

pub const ParentLink = union(enum) {
    none,
    pseudo: u16,
    @"export": struct { index: u8, rel_start: u16, rel_len: u16 },
};

pub const Entry = struct {
    exp: Export,
    nfs_start: u16 = 0,
    nfs_len: u16 = 0,
    disk_start: u16 = 0,
    disk_len: u16 = 0,
    rule_start: u16 = 0,
    rule_len: u16 = 0,
    parent: ParentLink = .none,
    /// A nested export's pseudo-directory above, for a host that the export
    /// around it does not admit.
    above: u16 = 0,
    /// The pseudo-directory in this export's place, for a host that only
    /// the exports nested in it admit.
    node: ?u16 = null,

    pub fn ruleFor(e: *const Entry, all_rules: []const Rule, peer: ?Io.net.IpAddress) ?Rule {
        const slice = all_rules[e.rule_start..][0..e.rule_len];
        if (slice.len == 0) return null;
        const ip = peer orelse return slice[0];
        var best_idx: ?usize = null;
        var best_spec: u8 = 0;
        for (slice, 0..) |*r, i| {
            const spec = r.matchSpecificity(ip) orelse continue;
            if (best_idx == null or spec > best_spec) {
                best_idx = i;
                best_spec = spec;
            }
        }
        return if (best_idx) |i| slice[i] else null;
    }
};

pub const PseudoChild = struct {
    name_start: u16,
    name_len: u16,
    target: union(enum) {
        node: u16,
        exp: u8,
    },
    next: ?u16 = null,
};

pub const PseudoNode = struct {
    id: u16,
    parent: ?u16 = null,
    path_start: u16 = 0,
    path_len: u16 = 1,
    first_child: ?u16 = null,
    last_child: ?u16 = null,
    /// The table slot of the export at this very path: a host it admits
    /// sees that and not this directory.
    exp: ?u8 = null,
};

/// Resolved export (or pseudo-directory) and effective per-client permissions for one request.
pub const View = struct {
    exp: ?*const Export = null,
    pseudo_node: ?u16 = null,
    writable: bool = false,
    squash: ?Export.Ids = null,

    pub fn isPseudo(v: View) bool {
        return v.pseudo_node != null;
    }

    pub fn fsId(v: View) u64 {
        const e = v.exp orelse return 0;
        return @as(u64, e.index) + 1;
    }

    pub fn rights(v: View, st: Export.Stat) u32 {
        return Export.rightsFor(v.squash, st);
    }

    pub fn mayData(v: View, st: Export.Stat, want: u32) bool {
        return Export.mayDataFor(v.squash, st, want);
    }

    pub fn enter(v: View) bool {
        const e = v.exp orelse return false;
        return e.enterIds(v.squash);
    }

    pub fn leave(v: View, entered: bool) void {
        if (v.exp) |e| e.leave(entered);
    }

    /// Before writing to `fd`, open for writing on the file `fh` names:
    /// when it has a set-uid or set-gid bit, `enter`, so that the kernel
    /// clears them as it does for a local write by the squashed client.
    /// Barge's own ids would keep them. PUTFH has looked at the mode, so
    /// other files cost nothing.
    pub fn enterWrite(v: View, fh: Export.Fh, fd: i32) bool {
        if (v.squash == null or !fh.set_id) return false;
        const st = Export.statAt(fd, "") catch return v.enter();
        return st.mode & 0o6000 != 0 and v.enter();
    }

    pub fn setter(v: View, fh: Export.Fh) !Export.Setter {
        return Export.Setter.initAs(v.exp.?, v.squash, fh);
    }

    pub fn createChild(v: View, dir: Export.Fh, name: []const u8, exclusive: bool, verifier: ?[8]u8, mode: u32, truncate: bool) !Export.Created {
        return v.exp.?.createChildAs(v.squash, dir, name, exclusive, verifier, mode, truncate);
    }

    pub fn mkdirChild(v: View, dir: Export.Fh, name: []const u8, mode: u32) !Export.Fh {
        return v.exp.?.mkdirChildAs(v.squash, dir, name, mode);
    }

    pub fn symlinkChild(v: View, dir: Export.Fh, name: []const u8, target: []const u8) !Export.Fh {
        return v.exp.?.symlinkChildAs(v.squash, dir, name, target);
    }

    pub fn removeChild(v: View, dir: Export.Fh, name: []const u8) !void {
        return v.exp.?.removeChildAs(v.squash, dir, name);
    }

    pub fn renameChild(v: View, src: Export.Fh, old: []const u8, dst: Export.Fh, new: []const u8) !void {
        return v.exp.?.renameChildAs(v.squash, src, old, dst, new);
    }

    pub fn linkChild(v: View, fh: Export.Fh, dir: Export.Fh, name: []const u8) !Export.Fh {
        return v.exp.?.linkChildAs(v.squash, fh, dir, name);
    }

    pub fn xattrSize(v: View, base: Export.Fh, attr: []const u8) !usize {
        return v.exp.?.xattrSizeAs(v.squash, base, attr);
    }

    pub fn xattrGet(v: View, base: Export.Fh, attr: []const u8, out: []u8) !usize {
        return v.exp.?.xattrGetAs(v.squash, base, attr, out);
    }

    pub fn xattrSet(v: View, base: Export.Fh, attr: []const u8, val: []const u8, how: Export.SetHow) !void {
        return v.exp.?.xattrSetAs(v.squash, base, attr, val, how);
    }

    pub fn xattrRemove(v: View, base: Export.Fh, attr: []const u8) !void {
        return v.exp.?.xattrRemoveAs(v.squash, base, attr);
    }
};

/// Build a single-export table matching legacy CLI arguments and existing unit tests.
pub fn single(exp: Export, writable: bool) Exports {
    return singleWithAllow(exp, writable, .{});
}

pub fn singleWithAllow(exp: Export, writable: bool, allow: Allow) Exports {
    var table: Exports = .{
        .key = exp.key,
        .count = 1,
        .rules_len = 1,
        .root_is_pseudo = false,
        .root_export = 0,
        .groups = exp.groups,
        .groups_len = exp.groups_len,
    };
    var e = exp;
    e.index = 0;
    table.slots[0] = 0;
    // The descriptor supplies an absolute path even for a relative CLI argument.
    const disk = table.intern(exp.prefix[0..exp.prefix_len]) catch unreachable;
    table.tree_start = table.buf_len;
    table.entries[0] = .{
        .exp = e,
        .disk_start = disk.start,
        .disk_len = disk.len,
        .rule_start = 0,
        .rule_len = 1,
        .parent = .none,
    };
    table.rules[0] = .{
        .allow = allow,
        .writable = writable,
        .squash = exp.squash,
    };
    return table;
}

/// Update single-export writable flag (tests only).
pub fn setSingleWritable(exports: *Exports, writable: bool) void {
    std.debug.assert(exports.count == 1 and exports.rules_len == 1);
    exports.rules[0].writable = writable;
}

/// Update single-export squash identity (tests only).
pub fn setSingleSquash(exports: *Exports, squash: ?Export.Ids) void {
    std.debug.assert(exports.count == 1 and exports.rules_len == 1);
    exports.entries[0].exp.squash = squash;
    exports.rules[0].squash = squash;
}

pub const default_path = "/etc/barge.exports";

pub const StartupSource = union(enum) {
    file: []const u8,
    default_if_present: []const u8,
    single_dir,
};

/// Resolve startup exports source: unset or empty falls back to `default_file` if present, `"0"` forces single-dir mode.
pub fn resolveStartupSource(setting: ?[]const u8, default_file: []const u8) StartupSource {
    const s = setting orelse return .{ .default_if_present = default_file };
    if (s.len == 0) return .{ .default_if_present = default_file };
    if (std.mem.eql(u8, s, "0")) return .single_dir;
    return .{ .file = s };
}

pub const StartupLoaded = struct {
    table: Exports,
    file: []const u8,
};

/// Load multi-export table from an explicit path or optional default file; returns null when single-dir fallback applies.
pub fn loadStartup(
    io: Io,
    setting: ?[]const u8,
    default_file: []const u8,
    served_tree: []const u8,
    key: [16]u8,
    groups: []const u32,
) !?StartupLoaded {
    return switch (resolveStartupSource(setting, default_file)) {
        .single_dir => null,
        .file => |p| .{ .table = try load(io, p, served_tree, key, groups), .file = p },
        .default_if_present => |p| if (load(io, p, served_tree, key, groups)) |t|
            .{ .table = t, .file = p }
        else |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        },
    };
}

/// Load and parse `/etc/exports`-syntax configuration from `path` under `served_tree`.
pub fn load(io: Io, path: []const u8, served_tree: []const u8, key: [16]u8, groups: []const u32) !Exports {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var file_buf: [65536]u8 = undefined;
    const n = try f.readPositionalAll(io, &file_buf, 0);
    if (n >= file_buf.len) return error.ExportsTooBig;
    return fromText(io, file_buf[0..n], served_tree, key, groups);
}

pub const ParsedSpec = struct {
    exports: [max_exports]struct {
        path_start: u16,
        path_len: u16,
        rule_start: u16,
        rule_len: u16,
    } = undefined,
    count: u8 = 0,
    rules: [max_rules]Rule = undefined,
    rules_len: u16 = 0,
    buf: [8192]u8 = undefined,
    buf_len: u16 = 0,

    fn intern(p: *ParsedSpec, s: []const u8) !struct { start: u16, len: u16 } {
        if (p.buf_len + s.len > p.buf.len) return error.ExportsTooBig;
        const start = p.buf_len;
        @memcpy(p.buf[start..][0..s.len], s);
        p.buf_len += @intCast(s.len);
        return .{ .start = start, .len = @intCast(s.len) };
    }

    pub fn pathOf(p: *const ParsedSpec, idx: u8) []const u8 {
        const e = p.exports[idx];
        return p.buf[e.path_start..][0..e.path_len];
    }

    pub fn rulesOf(p: *const ParsedSpec, idx: u8) []const Rule {
        const e = p.exports[idx];
        return p.rules[e.rule_start..][0..e.rule_len];
    }
};

/// Parse `/etc/exports` text into normalized export paths and per-host rules without touching the filesystem.
pub fn parseText(content: []const u8) !ParsedSpec {
    var spec: ParsedSpec = .{};
    var line_buf: [4096]u8 = undefined;
    var pos: usize = 0;

    while (pos < content.len) {
        var line_len: usize = 0;
        while (pos < content.len) {
            const nl = std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
            var seg = content[pos..nl];
            if (seg.len > 0 and seg[seg.len - 1] == '\r') seg = seg[0 .. seg.len - 1];
            pos = if (nl < content.len) nl + 1 else content.len;

            const cont = hasLineContinuation(seg);
            if (cont) seg = seg[0 .. seg.len - 1];
            if (line_len > 0) {
                if (line_len + 1 > line_buf.len) return error.LineTooLong;
                line_buf[line_len] = ' ';
                line_len += 1;
            }
            if (line_len + seg.len > line_buf.len) return error.LineTooLong;
            @memcpy(line_buf[line_len..][0..seg.len], seg);
            line_len += seg.len;
            if (!cont) break;
        }
        try parseLogicalLine(&spec, line_buf[0..line_len]);
    }
    if (spec.count == 0) return error.NoExports;
    return spec;
}

fn hasLineContinuation(seg: []const u8) bool {
    if (seg.len == 0 or seg[seg.len - 1] != '\\') return false;
    var in_quotes = false;
    var esc = false;
    for (seg[0 .. seg.len - 1]) |c| {
        if (esc) {
            esc = false;
            continue;
        }
        if (c == '\\') {
            esc = true;
        } else if (c == '"') {
            in_quotes = !in_quotes;
        } else if (c == '#' and !in_quotes) {
            return false;
        }
    }
    return !esc;
}

fn parseLogicalLine(spec: *ParsedSpec, raw_line: []const u8) !void {
    var i: usize = 0;
    while (i < raw_line.len and (raw_line[i] == ' ' or raw_line[i] == '\t')) : (i += 1) {}
    if (i == raw_line.len or raw_line[i] == '#') return;

    var raw_path_buf: [1024]u8 = undefined;
    const raw_path = try readPathToken(raw_line, &i, &raw_path_buf);
    var norm_buf: [1024]u8 = undefined;
    const disk_path = normalizePath(raw_path, &norm_buf);
    if (disk_path.len == 0 or disk_path[0] != '/') {
        log("exports: \"{s}\" is not an absolute path", .{disk_path});
        return error.BadPath;
    }

    var line_rules: [32]Rule = undefined;
    var line_rules_len: usize = 0;

    while (true) {
        while (i < raw_line.len and (raw_line[i] == ' ' or raw_line[i] == '\t')) : (i += 1) {}
        if (i == raw_line.len or raw_line[i] == '#') break;
        const start = i;
        while (i < raw_line.len and raw_line[i] != ' ' and raw_line[i] != '\t' and raw_line[i] != '#') : (i += 1) {}
        const tok = raw_line[start..i];
        if (line_rules_len == line_rules.len) return error.TooManyRules;
        line_rules[line_rules_len] = try parseRuleToken(tok);
        line_rules_len += 1;
    }

    if (line_rules_len == 0) {
        line_rules[0] = .{ .allow = .{}, .writable = false, .squash = null };
        line_rules_len = 1;
    }

    // Merge into an existing export entry if the same normalized path repeats.
    for (0..spec.count) |ei| {
        if (std.mem.eql(u8, spec.pathOf(@intCast(ei)), disk_path)) {
            const e = &spec.exports[ei];
            if (spec.rules_len + line_rules_len > spec.rules.len) return error.TooManyRules;
            const insert_at = e.rule_start + e.rule_len;
            const tail = spec.rules_len - insert_at;
            if (tail > 0) {
                std.mem.copyBackwards(Rule, spec.rules[insert_at + line_rules_len ..][0..tail], spec.rules[insert_at..spec.rules_len]);
                for (0..spec.count) |ej| {
                    if (spec.exports[ej].rule_start >= insert_at) spec.exports[ej].rule_start += @intCast(line_rules_len);
                }
            }
            @memcpy(spec.rules[insert_at..][0..line_rules_len], line_rules[0..line_rules_len]);
            spec.rules_len += @intCast(line_rules_len);
            e.rule_len += @intCast(line_rules_len);
            return;
        }
    }

    if (spec.count == max_exports) return error.TooManyExports;
    if (spec.rules_len + line_rules_len > spec.rules.len) return error.TooManyRules;
    const interned = try spec.intern(disk_path);
    const rule_start = spec.rules_len;
    @memcpy(spec.rules[rule_start..][0..line_rules_len], line_rules[0..line_rules_len]);
    spec.rules_len += @intCast(line_rules_len);
    spec.exports[spec.count] = .{
        .path_start = interned.start,
        .path_len = interned.len,
        .rule_start = rule_start,
        .rule_len = @intCast(line_rules_len),
    };
    spec.count += 1;
}

fn readPathToken(line: []const u8, idx: *usize, out: *[1024]u8) ![]const u8 {
    var len: usize = 0;
    if (line[idx.*] == '"') {
        idx.* += 1;
        while (idx.* < line.len) {
            const c = line[idx.*];
            idx.* += 1;
            if (c == '"') return out[0..len];
            if (c == '\\') {
                if (idx.* >= line.len) return error.BadPath;
                const esc = line[idx.*];
                idx.* += 1;
                if (len >= out.len) return error.NameTooLong;
                out[len] = switch (esc) {
                    'n' => '\n',
                    't' => '\t',
                    else => esc,
                };
                len += 1;
            } else {
                if (len >= out.len) return error.NameTooLong;
                out[len] = c;
                len += 1;
            }
        }
        return error.UnterminatedQuote;
    }
    while (idx.* < line.len and line[idx.*] != ' ' and line[idx.*] != '\t' and line[idx.*] != '#') {
        var c = line[idx.*];
        if (c == '\\' and idx.* + 1 < line.len) {
            idx.* += 1;
            c = line[idx.*];
        }
        idx.* += 1;
        if (len >= out.len) return error.NameTooLong;
        out[len] = c;
        len += 1;
    }
    return out[0..len];
}

pub fn normalizePath(raw: []const u8, out: *[1024]u8) []const u8 {
    var len: usize = 0;
    var prev_slash = false;
    for (raw) |c| {
        if (c == '/') {
            if (prev_slash) continue;
            prev_slash = true;
        } else {
            prev_slash = false;
        }
        if (len >= out.len) break;
        out[len] = c;
        len += 1;
    }
    while (len > 1 and out[len - 1] == '/') : (len -= 1) {}
    return out[0..len];
}

fn parseRuleToken(tok: []const u8) !Rule {
    var host_part = tok;
    var opts_part: []const u8 = "";
    if (std.mem.indexOfScalar(u8, tok, '(')) |open| {
        if (tok[tok.len - 1] != ')') return error.BadRule;
        host_part = tok[0..open];
        opts_part = tok[open + 1 .. tok.len - 1];
        if (std.mem.indexOfScalar(u8, opts_part, '(') != null) return error.BadRule;
    } else if (std.mem.indexOfScalar(u8, tok, ')') != null) {
        return error.BadRule;
    }
    if (host_part.len == 0) return error.BadHost;

    var rule: Rule = .{};
    if (std.mem.eql(u8, host_part, "*")) {
        rule.allow = .{};
    } else {
        if (std.mem.eql(u8, host_part, "0")) return error.BadHost;
        rule.allow = Allow.parse(host_part) catch return error.BadHost;
        if (rule.allow.len == 0) return error.BadHost;
    }

    var all_squash = false;
    var anonuid: u32 = default_anon.uid;
    var anongid: u32 = default_anon.gid;
    if (opts_part.len > 0) {
        var it = std.mem.splitScalar(u8, opts_part, ',');
        while (it.next()) |opt| {
            if (opt.len == 0) return error.BadOption;
            if (std.mem.eql(u8, opt, "rw")) {
                rule.writable = true;
            } else if (std.mem.eql(u8, opt, "ro")) {
                rule.writable = false;
            } else if (std.mem.eql(u8, opt, "all_squash")) {
                all_squash = true;
            } else if (std.mem.eql(u8, opt, "no_all_squash")) {
                all_squash = false;
            } else if (std.mem.startsWith(u8, opt, "anonuid=")) {
                anonuid = std.fmt.parseInt(u32, opt["anonuid=".len..], 10) catch return error.BadOption;
            } else if (std.mem.startsWith(u8, opt, "anongid=")) {
                anongid = std.fmt.parseInt(u32, opt["anongid=".len..], 10) catch return error.BadOption;
            } else if (isIgnorableExportOption(opt)) {
                // Benign /etc/exports options barge already satisfies or does not restrict.
            } else {
                return error.UnknownOption;
            }
        }
    }
    if (all_squash) rule.squash = .{ .uid = anonuid, .gid = anongid };
    return rule;
}

fn isIgnorableExportOption(opt: []const u8) bool {
    const names = [_][]const u8{
        "sync",             "async",
        "no_subtree_check", "subtree_check",
        "insecure",         "secure",
        "no_root_squash",   "wdelay",
        "no_wdelay",        "nohide",
        "hide",             "crossmnt",
    };
    for (names) |name| {
        if (std.mem.eql(u8, opt, name)) return true;
    }
    return false;
}

/// Build an initialized multi-export table from `/etc/exports` text by opening each exported directory.
pub fn fromText(io: Io, content: []const u8, served_tree: []const u8, key: [16]u8, groups: []const u32) !Exports {
    const spec = try parseText(content);
    var table: Exports = .{ .key = key };
    const n_groups = @min(groups.len, table.groups.len);
    @memcpy(table.groups[0..n_groups], groups[0..n_groups]);
    table.groups_len = @intCast(n_groups);

    errdefer table.deinit(io);

    var tree_buf: [1024]u8 = undefined;
    const norm_tree = normalizePath(served_tree, &tree_buf);
    var all_under_tree = norm_tree.len > 0;
    if (all_under_tree) {
        for (0..spec.count) |i| {
            const p = spec.pathOf(@intCast(i));
            if (!isEqualOrChild(p, norm_tree)) {
                all_under_tree = false;
                break;
            }
        }
    }

    @memcpy(table.rules[0..spec.rules_len], spec.rules[0..spec.rules_len]);
    table.rules_len = spec.rules_len;

    for (0..spec.count) |i| {
        const idx: u8 = @intCast(i);
        const disk_path = spec.pathOf(idx);
        const dir = Io.Dir.cwd().openDir(io, disk_path, .{ .iterate = true }) catch |err| {
            log("exports: cannot open \"{s}\": {t}", .{ disk_path, err });
            return err;
        };
        errdefer dir.close(io);

        const disk_slice = try table.intern(disk_path);
        const rel_raw = if (all_under_tree) stripTreePrefix(disk_path, norm_tree) else std.mem.trimStart(u8, disk_path, "/");
        const nfs_slice = try table.intern(rel_raw);

        var exp = try Export.initAt(dir, table.buf[disk_slice.start..][0..disk_slice.len], key, idx);
        exp.root.setLabel("/", table.buf[nfs_slice.start..][0..nfs_slice.len]);
        @memcpy(exp.groups[0..n_groups], groups[0..n_groups]);
        exp.groups_len = @intCast(n_groups);
        // Set default squash from rule 0 so helper tools / logs see representative ids.
        const r0 = spec.rules[spec.exports[i].rule_start];
        exp.squash = r0.squash;

        table.slots[idx] = idx;
        table.entries[i] = .{
            .exp = exp,
            .nfs_start = nfs_slice.start,
            .nfs_len = nfs_slice.len,
            .disk_start = disk_slice.start,
            .disk_len = disk_slice.len,
            .rule_start = spec.exports[i].rule_start,
            .rule_len = spec.exports[i].rule_len,
        };
        table.count += 1;
    }

    table.tree_start = table.buf_len;
    try table.buildTree();
    return table;
}

/// The export paths by number, a JSON array, beside barge.key.
pub const numbers_file = "barge.numbers";

/// Give every export the number its path has had since barge first saw it,
/// so that a handle never comes under another export when the table is
/// reordered or loses a line. The file starts as the table's order, which
/// is what handles carried before there was one (dk 2088).
pub fn keepNumbers(exports: *Exports, io: Io, state: Io.Dir) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    if (state.readFileAlloc(io, numbers_file, a, .limited(1 << 20))) |text| {
        // Guessing would give clients' handles to the wrong exports.
        const kept = std.json.parseFromSliceLeaky([]const []const u8, a, text, .{}) catch |err| {
            log("{s} is not a JSON array of export paths: {t}", .{ numbers_file, err });
            return error.BadNumbersFile;
        };
        try paths.appendSlice(a, kept);
    } else |err| if (err != error.FileNotFound) return err;

    const known = paths.items.len;
    exports.slots = @splat(none);
    for (exports.entries[0..exports.count], 0..) |*entry, slot| {
        const path = exports.diskPath(@intCast(slot));
        const number = for (paths.items, 0..) |p, n| {
            if (std.mem.eql(u8, p, path)) break n;
        } else new: {
            try paths.append(a, path);
            break :new paths.items.len - 1;
        };
        if (number >= none) {
            log("{s} has {d} paths, and a handle has room for no more: remove it and barge.key, which makes clients' handles stale", .{ numbers_file, none });
            return error.TooManyExports;
        }
        exports.slots[number] = @intCast(slot);
        entry.exp.renumber(@intCast(number));
    }
    if (paths.items.len > known) {
        const staging = numbers_file ++ ".tmp";
        const file = try state.createFile(io, staging, .{});
        defer file.close(io);
        try file.writePositionalAll(io, try std.json.Stringify.valueAlloc(a, paths.items, .{}), 0);
        try file.sync(io);
        try state.rename(staging, state, numbers_file, io);
        const dir = try state.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        try (Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).sync(io);
    }
    try exports.buildTree(); // it goes by the numbers
}

pub fn deinit(exports: *Exports, io: Io) void {
    for (0..exports.count) |i| exports.entries[i].exp.dir.close(io);
    exports.count = 0;
}

fn isEqualOrChild(path: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, parent, "/")) return std.mem.startsWith(u8, path, "/");
    if (std.mem.eql(u8, path, parent)) return true;
    return std.mem.startsWith(u8, path, parent) and path[parent.len] == '/';
}

fn stripTreePrefix(path: []const u8, tree: []const u8) []const u8 {
    if (std.mem.eql(u8, tree, "/")) return std.mem.trimStart(u8, path, "/");
    if (std.mem.eql(u8, path, tree)) return "";
    return path[tree.len + 1 ..];
}

fn intern(exports: *Exports, s: []const u8) !struct { start: u16, len: u16 } {
    if (exports.buf_len + s.len > exports.buf.len) return error.ExportsTooBig;
    const start = exports.buf_len;
    @memcpy(exports.buf[start..][0..s.len], s);
    exports.buf_len += @intCast(s.len);
    return .{ .start = start, .len = @intCast(s.len) };
}

pub fn nfsPath(exports: *const Exports, idx: u8) []const u8 {
    const e = exports.entries[idx];
    return exports.buf[e.nfs_start..][0..e.nfs_len];
}

pub fn diskPath(exports: *const Exports, idx: u8) []const u8 {
    const e = exports.entries[idx];
    return exports.buf[e.disk_start..][0..e.disk_len];
}

pub fn nodePath(exports: *const Exports, node_id: u16) []const u8 {
    const n = exports.nodes[node_id];
    return exports.buf[n.path_start..][0..n.path_len];
}

pub fn childName(exports: *const Exports, child_idx: u16) []const u8 {
    const c = exports.children[child_idx];
    return exports.buf[c.name_start..][0..c.name_len];
}

fn buildTree(exports: *Exports) !void {
    exports.buf_len = exports.tree_start;
    exports.nodes_len = 0;
    exports.children_len = 0;
    exports.has_nested = false;
    for (exports.entries[0..exports.count]) |*entry| entry.node = null;

    var found_root: ?u8 = null;
    for (0..exports.count) |i| {
        if (exports.entries[i].nfs_len == 0) {
            found_root = @intCast(i);
            break;
        }
    }
    if (found_root) |ri| {
        exports.root_is_pseudo = false;
        exports.root_export = ri;
    } else {
        exports.root_is_pseudo = true;
        exports.root_export = 0;
    }
    const top = try exports.intern("/");
    exports.nodes[0] = .{ .id = 0, .parent = null, .path_start = top.start, .path_len = top.len, .exp = found_root };
    exports.nodes_len = 1;
    if (found_root) |ri| exports.entries[ri].node = 0;

    // Build shortest NFS paths first so parent exports exist before nested sub-exports.
    var order: [max_exports]u8 = undefined;
    var ordered: usize = 0;
    for (exports.slots) |slot| if (slot != none) { // by number: pseudo-directories keep their ids when the table is reordered
        order[ordered] = slot;
        ordered += 1;
    };
    for (0..exports.count) |i| {
        var j = i + 1;
        while (j < exports.count) : (j += 1) {
            if (exports.entries[order[j]].nfs_len < exports.entries[order[i]].nfs_len) {
                std.mem.swap(u8, &order[i], &order[j]);
            }
        }
    }

    for (order[0..exports.count], 0..) |idx, pos| {
        const nfs = exports.nfsPath(idx);
        if (nfs.len == 0) {
            exports.entries[idx].parent = .none;
            continue;
        }
        var ancestor: ?u8 = null;
        for (order[0..pos]) |cand| {
            const p = exports.nfsPath(cand);
            if (p.len == 0 or (nfs.len > p.len and std.mem.startsWith(u8, nfs, p) and nfs[p.len] == '/')) {
                ancestor = cand; // order is ascending by length, so later matches are longer
            }
        }
        if (ancestor) |p_idx| {
            exports.has_nested = true;
            const p_len = exports.entries[p_idx].nfs_len;
            const after = if (p_len == 0) nfs else nfs[p_len + 1 ..];
            const slash = std.mem.lastIndexOfScalar(u8, after, '/');
            const rel = if (slash) |s| after[0..s] else "";
            const stored = try exports.intern(rel);
            exports.entries[idx].parent = .{ .@"export" = .{ .index = p_idx, .rel_start = stored.start, .rel_len = stored.len } };
            continue;
        }

        var cur_node: u16 = 0;
        var it = std.mem.splitScalar(u8, nfs, '/');
        while (it.next()) |comp| {
            const is_last = it.peek() == null;
            if (is_last) {
                try exports.appendChild(cur_node, comp, .{ .exp = idx });
                exports.entries[idx].parent = .{ .pseudo = cur_node };
            } else {
                cur_node = try exports.ensurePseudoChild(cur_node, comp);
            }
        }
    }
    // The same for the nested exports, for the hosts that see only pseudo-
    // directories on the way to them. Last, so that every other directory
    // keeps the id its handles carry.
    for (order[0..exports.count]) |idx| {
        if (exports.entries[idx].parent != .@"export") continue;
        var node: u16 = 0;
        var it = std.mem.splitScalar(u8, exports.nfsPath(idx), '/');
        while (it.next()) |comp| {
            if (it.peek() != null) {
                node = try exports.ensurePseudoChild(node, comp);
            } else try exports.appendChild(node, comp, .{ .exp = idx });
        }
        exports.entries[idx].above = node;
    }
}

fn ensurePseudoChild(exports: *Exports, parent_id: u16, name: []const u8) !u16 {
    var cid = exports.nodes[parent_id].first_child;
    while (cid) |i| {
        const ch = exports.children[i];
        if (std.mem.eql(u8, exports.childName(i), name)) switch (ch.target) {
            .node => |nid| return nid,
            .exp => {}, // the directory in its place comes beside it
        };
        cid = ch.next;
    }
    if (exports.nodes_len == max_nodes) return error.TooManyNodes;
    const nid = exports.nodes_len;
    const parent_path = exports.nodePath(parent_id);
    const need_slash = !std.mem.eql(u8, parent_path, "/");
    if (exports.buf_len + parent_path.len + @as(usize, @intFromBool(need_slash)) + name.len > exports.buf.len) return error.ExportsTooBig;
    const pstart = exports.buf_len;
    @memcpy(exports.buf[exports.buf_len..][0..parent_path.len], parent_path);
    exports.buf_len += @intCast(parent_path.len);
    if (need_slash) {
        exports.buf[exports.buf_len] = '/';
        exports.buf_len += 1;
    }
    @memcpy(exports.buf[exports.buf_len..][0..name.len], name);
    exports.buf_len += @intCast(name.len);
    exports.nodes[nid] = .{
        .id = nid,
        .parent = parent_id,
        .path_start = pstart,
        .path_len = exports.buf_len - pstart,
    };
    exports.nodes_len += 1;
    for (exports.entries[0..exports.count], 0..) |*entry, slot| {
        if (!std.mem.eql(u8, exports.nfsPath(@intCast(slot)), exports.nodePath(nid)[1..])) continue;
        exports.nodes[nid].exp = @intCast(slot);
        entry.node = nid;
    }
    try exports.appendChild(parent_id, name, .{ .node = nid });
    return nid;
}

fn appendChild(exports: *Exports, parent_id: u16, name: []const u8, target: @FieldType(PseudoChild, "target")) !void {
    if (exports.children_len == max_children) return error.TooManyNodes;
    const stored = try exports.intern(name);
    const cidx = exports.children_len;
    exports.children[cidx] = .{
        .name_start = stored.start,
        .name_len = stored.len,
        .target = target,
    };
    exports.children_len += 1;
    const p = &exports.nodes[parent_id];
    if (p.last_child) |last| {
        exports.children[last].next = cidx;
    } else {
        p.first_child = cidx;
    }
    p.last_child = cidx;
}

/// Accept-time host check: true if any rule in any export permits `addr`.
pub fn permitsTcp(exports: *const Exports, addr: Io.net.IpAddress) bool {
    for (0..exports.count) |i| {
        if (exports.entries[i].ruleFor(exports.rules[0..exports.rules_len], addr) != null) return true;
    }
    return false;
}

/// Look up the root `Export` if one exists (mainly single-export convenience).
pub fn rootExport(exports: *Exports) *Export {
    return &exports.entries[exports.root_export].exp;
}

/// The root filehandle returned by `PUTROOTFH`.
pub fn rootFh(exports: *const Exports, peer: ?Io.net.IpAddress) Export.Fh {
    const root = exports.entries[exports.root_export].exp.root;
    if (exports.root_is_pseudo) return exports.pseudoFh(0);
    if (exports.nodes_len == 0) return root; // single-tree mode has no tree
    return exports.nestedFh(&exports.entries[exports.root_export], peer) orelse root;
}

/// The handle this host gets for pseudo-directory `node_id`: the root of
/// the export in its place, when that admits the host.
pub fn nodeFh(exports: *const Exports, node_id: u16, peer: ?Io.net.IpAddress) Export.Fh {
    if (exports.nodes[node_id].exp) |slot| if (exports.admits(slot, peer)) return exports.entries[slot].exp.root;
    return exports.pseudoFh(node_id);
}

/// The handle this host gets where it meets the export `entry`: the
/// export's root, or the pseudo-directory in its place when only an export
/// nested in it admits the host; null when none does.
pub fn nestedFh(exports: *const Exports, entry: *const Entry, peer: ?Io.net.IpAddress) ?Export.Fh {
    if (entry.ruleFor(exports.rules[0..exports.rules_len], peer) != null) return entry.exp.root;
    const node = entry.node orelse return null;
    return if (exports.hasAllowedDescendant(node, peer)) exports.pseudoFh(node) else null;
}

fn admits(exports: *const Exports, slot: u8, peer: ?Io.net.IpAddress) bool {
    return exports.entries[slot].ruleFor(exports.rules[0..exports.rules_len], peer) != null;
}

/// The table slot of the export a handle names; null when its number has
/// no export in the table any more.
fn slotOf(exports: *const Exports, number: u8) ?u8 {
    const slot = exports.slots[number];
    return if (slot == none) null else slot;
}

pub fn pseudoFh(exports: *const Exports, node_id: u16) Export.Fh {
    var fh: Export.Fh = .{ .len = 2 + 4 + Export.Fh.tag_len };
    fh.buf[0] = Export.Fh.pseudo_kind;
    fh.buf[1] = Export.Fh.pseudo_export;
    std.mem.writeInt(u32, fh.buf[2..6], node_id, .big);
    std.crypto.auth.siphash.SipHash64(2, 4).create(fh.buf[6..][0..Export.Fh.tag_len], fh.buf[0..6], &exports.key);
    fh.setLabel(exports.nodePath(node_id), "");
    return fh;
}

pub fn pseudoNode(exports: *const Exports, fh: Export.Fh) ?u16 {
    if (!fh.isPseudo() or fh.len != 2 + 4 + Export.Fh.tag_len) return null;
    const id = std.mem.readInt(u32, fh.buf[2..6], .big);
    if (id >= exports.nodes_len) return null;
    return @intCast(id);
}

pub fn byHandle(exports: *const Exports, fh: Export.Fh) ?*const Export {
    if (fh.isPseudo()) return null;
    return &exports.entries[exports.slotOf(fh.exportIndex()) orelse return null].exp;
}

/// Whether two handles name one file, or one named attribute of it, also
/// through two exports of its filesystem: a hard link in a nested export
/// has the same kernel handle under another export index.
pub fn sameFile(exports: *const Exports, a: *const Export.Fh, b: *const Export.Fh) bool {
    if (a.eql(b)) return true;
    if (a.len != b.len or a.named() != b.named() or a.isPseudo() or b.isPseudo()) return false;
    const at: usize = if (a.named() == .plain) 1 else 3; // where the export index is
    const end = a.len -| Export.Fh.tag_len;
    if (end <= at or !std.mem.eql(u8, a.buf[0..at], b.buf[0..at]) or !std.mem.eql(u8, a.buf[at + 1 .. end], b.buf[at + 1 .. end])) return false;
    const one = exports.byHandle(a.*) orelse return false;
    const other = exports.byHandle(b.*) orelse return false;
    return one.root_dev == other.root_dev;
}

/// Resolve the export (or pseudo-node) and check whether `peer` is allowed access.
pub fn viewFor(exports: *const Exports, fh: Export.Fh, peer: ?Io.net.IpAddress) error{ Stale, Access }!View {
    if (fh.isPseudo()) {
        const nid = exports.pseudoNode(fh) orelse return error.Stale;
        if (!exports.isNodeVisible(nid, peer)) return error.Access;
        return .{ .pseudo_node = nid, .writable = false, .squash = null };
    }
    const entry = &exports.entries[exports.slotOf(fh.exportIndex()) orelse return error.Stale];
    const rule = entry.ruleFor(exports.rules[0..exports.rules_len], peer) orelse return error.Access;
    return .{
        .exp = &entry.exp,
        .writable = rule.writable,
        .squash = rule.squash,
    };
}

/// Deterministic unique fileid for pseudo-nodes so they never collide with real filesystem inodes.
pub fn pseudoFileId(node_id: u16) u64 {
    return (@as(u64, 1) << 62) | (@as(u64, node_id) + 1);
}

pub fn pseudoChildMountedId(node_id: u16, pos: u64) u64 {
    return (@as(u64, 1) << 62) | ((@as(u64, node_id) + 1) << 24) | pos;
}

/// The same for the root of export `number` nested in another, which has
/// the inode number of the directory it is.
pub fn nestedMountedId(number: u8) u64 {
    return (@as(u64, 1) << 62) | (@as(u64, 1) << 48) | number;
}

pub fn pseudoStat(exports: *const Exports, node_id: u16, peer: ?Io.net.IpAddress, boot: u64) Export.Stat {
    const t: Export.Stat.Time = .{ .sec = @intCast(boot), .nsec = 0 };
    const vis = exports.countVisible(node_id, peer);
    return .{
        .kind = .directory,
        .ino = pseudoFileId(node_id),
        .mode = 0o555,
        .nlink = 2 + vis,
        .uid = 0,
        .gid = 0,
        .size = 4096,
        .atime = t,
        .mtime = t,
        .ctime = t,
    };
}

/// True if `node_id` or any descendant export is permitted for `peer`.
pub fn isNodeVisible(exports: *const Exports, node_id: u16, peer: ?Io.net.IpAddress) bool {
    // Pseudo-root "/" itself stays accessible even with 0 visible shares so READDIR / returns empty cleanly.
    if (node_id == 0 and exports.root_is_pseudo) return true;
    return exports.hasAllowedDescendant(node_id, peer);
}

fn hasAllowedDescendant(exports: *const Exports, node_id: u16, peer: ?Io.net.IpAddress) bool {
    var stack: [max_nodes]u16 = undefined;
    var sp: usize = 1;
    stack[0] = node_id;
    while (sp > 0) {
        sp -= 1;
        const nid = stack[sp];
        var cid = exports.nodes[nid].first_child;
        while (cid) |i| {
            const ch = exports.children[i];
            switch (ch.target) {
                .exp => |ei| if (exports.admits(ei, peer)) return true,
                .node => |sub| {
                    if (sp < stack.len) {
                        stack[sp] = sub;
                        sp += 1;
                    }
                },
            }
            cid = ch.next;
        }
    }
    return false;
}

/// Whether `peer` sees this entry of a pseudo-directory: an export that
/// admits it, or a directory that leads to one and does not stand in the
/// place of such an export.
pub fn childVisible(exports: *const Exports, child_idx: u16, peer: ?Io.net.IpAddress) bool {
    switch (exports.children[child_idx].target) {
        .exp => |slot| return exports.admits(slot, peer),
        .node => |sub| {
            if (exports.nodes[sub].exp) |slot| if (exports.admits(slot, peer)) return false;
            return exports.hasAllowedDescendant(sub, peer);
        },
    }
}

pub fn countVisible(exports: *const Exports, node_id: u16, peer: ?Io.net.IpAddress) u32 {
    var total: u32 = 0;
    var cid = exports.nodes[node_id].first_child;
    while (cid) |i| {
        if (exports.childVisible(i, peer)) total += 1;
        cid = exports.children[i].next;
    }
    return total;
}

pub const LookupResult = union(enum) {
    fh: Export.Fh,
    noent,
    access,
    nametoolong,
};

pub fn pseudoLookup(exports: *const Exports, node_id: u16, name: []const u8, peer: ?Io.net.IpAddress) LookupResult {
    if (name.len > 255) return .nametoolong; // as inside an export (Export.child)
    var hidden = false;
    var cid = exports.nodes[node_id].first_child;
    while (cid) |i| {
        const ch = exports.children[i];
        if (std.mem.eql(u8, exports.childName(i), name)) {
            if (exports.childVisible(i, peer)) return .{ .fh = switch (ch.target) {
                .exp => |ei| exports.entries[ei].exp.root,
                .node => |sub| exports.pseudoFh(sub),
            } };
            hidden = true;
        }
        cid = ch.next;
    }
    return if (hidden) .access else .noent;
}

/// Check if `(dev, ino)` in a parent export crosses into a nested sub-export.
pub fn nestedAt(exports: *const Exports, parent_number: u8, st: Export.Stat) ?*const Entry {
    if (!exports.has_nested or st.kind != .directory) return null;
    for (0..exports.count) |i| {
        const entry = &exports.entries[i];
        if (entry.exp.index == parent_number) continue;
        if (entry.exp.root_dev == st.dev and entry.exp.root_ino == st.ino) return entry;
    }
    return null;
}

/// Look up a single name inside `dir` of `exp` and return the crossed nested sub-export, if any.
pub fn nestedChild(exports: *const Exports, exp: *const Export, dir: Export.Fh, name: []const u8) !?*const Entry {
    if (!exports.has_nested) return null;
    if (name.len == 0 or name.len >= 256) return null;
    if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.indexOfScalar(u8, name, 0) != null) return null;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    var z: [256]u8 = undefined;
    @memcpy(z[0..name.len], name);
    z[name.len] = 0;
    const dfd = try exp.resolve(&dir, .look);
    defer Export.close(dfd);
    const cst = Export.statAt(dfd, @ptrCast(&z)) catch return null;
    return exports.nestedAt(exp.index, cst);
}

/// Resolve `..` at a pseudo-directory. One in the place of an export this
/// host may not use has the parent that export's root would have: inside an
/// export that admits the host that is a real directory, the one it came by.
pub fn parentOfNode(exports: *const Exports, node_id: u16, peer: ?Io.net.IpAddress) error{ NoEnt, Stale }!?Export.Fh {
    const node = exports.nodes[node_id];
    if (node.exp) |slot| return exports.parentOfExportRoot(exports.entries[slot].exp.index, peer);
    return exports.nodeFh(node.parent orelse return null, peer);
}

/// Resolve `..` when `fh` is the root handle of export `number`. Returns `null` at server root `/`.
pub fn parentOfExportRoot(exports: *const Exports, number: u8, peer: ?Io.net.IpAddress) error{ NoEnt, Stale }!?Export.Fh {
    const entry = &exports.entries[exports.slotOf(number) orelse return error.Stale];
    switch (entry.parent) {
        .none => return null,
        .pseudo => |nid| return exports.pseudoFh(nid),
        .@"export" => |pinfo| {
            const p = &exports.entries[pinfo.index];
            if (!exports.admits(pinfo.index, peer)) return exports.pseudoFh(entry.above);
            var cur = p.exp.root;
            const rel = exports.buf[pinfo.rel_start..][0..pinfo.rel_len];
            if (rel.len == 0) return cur;
            var it = std.mem.splitScalar(u8, rel, '/');
            while (it.next()) |comp| {
                if (comp.len == 0) continue;
                cur = p.exp.child(cur, comp) catch |err| return switch (err) {
                    error.Stale => error.Stale,
                    else => error.NoEnt,
                };
            }
            return cur;
        },
    }
}

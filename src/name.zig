//! Names: a path inside the tree, and how a message shows one.

const std = @import("std");
const parallax = @import("parallax");
const Io = std.Io;

pub const limits = struct {
    /// The longest path, the most components in it, and the longest component: the last is
    /// the most any file system of the systems Zig builds on gives a name.
    pub const path_bytes: usize = 4096;
    pub const path_depth: usize = 256;
    pub const step_bytes: usize = 255;
    /// The longest target of a link: std's own buffer for one on Windows holds no more.
    pub const target_bytes: usize = 4091;
};

/// A path let through by `inside`: relative, inside the tree, within `limits`. Only `inside`
/// makes one, so the tree is handed no path its rules refuse.
pub const Path = struct {
    bytes: []const u8,
};

/// `raw` as a path when it stays inside the tree on every system: relative, no `.` or `..` or
/// empty component, no backslash, colon or NUL, within `limits`.
pub fn inside(raw: []const u8) error{PathOutsideTree}!Path {
    if (raw.len == 0 or raw.len > limits.path_bytes) return error.PathOutsideTree;
    var depth: usize = 0;
    var steps = std.mem.splitScalar(u8, raw, '/');
    while (steps.next()) |step| {
        depth += 1;
        if (depth > limits.path_depth or step.len == 0 or step.len > limits.step_bytes) return error.PathOutsideTree;
        if (std.mem.eql(u8, step, ".") or std.mem.eql(u8, step, "..") or std.mem.findAny(u8, step, "\\:\x00") != null) return error.PathOutsideTree;
    }
    return .{ .bytes = raw };
}

/// Whether the target of the link at `path` is inside the tree on every system: relative, and
/// climbing at most to the tree's root before it goes down. One that climbs after it has gone
/// down is refused, as a directory it goes through may itself be a link.
pub fn leadsInside(path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target.len > limits.target_bytes) return false;
    if (target[0] == '/' or std.mem.findAny(u8, target, "\\\x00") != null) return false;
    // A drive's letter, on Windows.
    if (target.len > 1 and target[1] == ':') return false;
    const depth = std.mem.countScalar(u8, path, '/');
    var climbed: usize = 0;
    var descended = false;
    var steps = std.mem.tokenizeScalar(u8, target, '/');
    while (steps.next()) |step| {
        if (std.mem.eql(u8, step, ".")) continue;
        if (!std.mem.eql(u8, step, "..")) {
            descended = true;
            continue;
        }
        climbed += 1;
        if (descended or climbed > depth) return false;
    }
    return true;
}

/// The directory of the tree that holds `path`, or "" for the tree's root.
pub fn parent(path: []const u8) []const u8 {
    return path[0 .. std.mem.findScalarLast(u8, path, '/') orelse 0];
}

/// `name` for a message: in quotes where git quotes one, with bytes past ASCII left as they
/// are, for a person to read.
pub const Shown = struct {
    name: []const u8,

    pub fn format(s: Shown, w: *Io.Writer) Io.Writer.Error!void {
        return parallax.patch.writeName(w, s.name, .{ .quote_high = false });
    }
};

pub fn shown(name: []const u8) Shown {
    return .{ .name = name };
}

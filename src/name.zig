//! Names as git writes them in a patch: a path inside the tree, and the double quotes git
//! puts around a name it cannot write plainly (git-config's `core.quotePath`).

const std = @import("std");
const Allocator = std.mem.Allocator;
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

/// A name read from its quotes, and what follows them.
pub const Unquoted = struct { name: []const u8, rest: []const u8 };

/// Reads the quoted name `text` begins with: C's escapes for one character, or a byte as three
/// octal digits.
pub fn unquote(arena: Allocator, text: []const u8) error{ OutOfMemory, BadQuote }!Unquoted {
    if (text.len == 0 or text[0] != '"') return error.BadQuote;
    var name: std.ArrayList(u8) = .empty;
    var at: usize = 1;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '"' => return .{ .name = name.items, .rest = text[at + 1 ..] },
        '\\' => {
            at += 1;
            if (at == text.len) return error.BadQuote;
            try name.append(arena, switch (text[at]) {
                'a' => 0x07,
                'b' => 0x08,
                't' => '\t',
                'n' => '\n',
                'v' => 0x0b,
                'f' => 0x0c,
                'r' => '\r',
                '"', '\\' => |c| c,
                '0'...'3' => byte: {
                    if (text.len - at < 3) return error.BadQuote;
                    const value = std.fmt.parseInt(u8, text[at..][0..3], 8) catch |err| switch (err) {
                        error.Overflow, error.InvalidCharacter => return error.BadQuote,
                    };
                    // `parseInt` takes an underscore between digits.
                    if (text[at + 1] == '_') return error.BadQuote;
                    at += 2;
                    break :byte value;
                },
                else => return error.BadQuote,
            });
        },
        else => |c| try name.append(arena, c),
    };
    return error.BadQuote;
}

/// `prefix` and `name` as git writes them in a patch: in quotes when a byte of the name is a
/// control character, a quote, a backslash or, as git's default has it, past ASCII.
pub const Quoted = struct {
    prefix: []const u8 = "",
    name: []const u8,
    /// Leave bytes past ASCII as they are: for a person to read.
    plain: bool = false,

    pub fn format(q: Quoted, w: *Io.Writer) Io.Writer.Error!void {
        if (!q.needsQuotes()) {
            try w.writeAll(q.prefix);
            return w.writeAll(q.name);
        }
        try w.writeByte('"');
        try w.writeAll(q.prefix);
        for (q.name) |c| switch (c) {
            0x07 => try w.writeAll("\\a"),
            0x08 => try w.writeAll("\\b"),
            '\t' => try w.writeAll("\\t"),
            '\n' => try w.writeAll("\\n"),
            0x0b => try w.writeAll("\\v"),
            0x0c => try w.writeAll("\\f"),
            '\r' => try w.writeAll("\\r"),
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            else => if (q.escapes(c)) try w.print("\\{o:0>3}", .{c}) else try w.writeByte(c),
        };
        try w.writeByte('"');
    }

    fn needsQuotes(q: Quoted) bool {
        for (q.name) |c| if (c == '"' or c == '\\' or q.escapes(c)) return true;
        return false;
    }

    fn escapes(q: Quoted, c: u8) bool {
        return c < 0x20 or c == 0x7f or (c >= 0x80 and !q.plain);
    }
};

/// `name` for a message.
pub fn shown(name: []const u8) Quoted {
    return .{ .name = name, .plain = true };
}

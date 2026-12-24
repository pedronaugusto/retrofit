//! One patch of a series, read as the changes it makes to a tree. A patch is a
//! mail as `git format-patch` writes one (its message, then the diff), or a bare
//! `git diff`. A mail's message is prose, whatever it quotes. parallax reads the
//! unified diff and keeps each file's git header lines verbatim; this reads those
//! headers: a created, deleted, renamed or copied file. A mode change and a binary
//! change are refused by name, as is a path that leaves the tree.

const std = @import("std");
const aegis = @import("aegis");
const parallax = @import("parallax");
const Allocator = std.mem.Allocator;

/// What a series reader refuses past.
pub const limits = struct {
    /// The largest patch read: a patch over an upstream is source, never this large.
    pub const patch_bytes: aegis.units.Bytes(u64) = .fromRaw(64 << 20);
    /// The most files one patch changes.
    pub const files: usize = 1 << 16;
    /// The longest path a patch names, and the most components in it.
    pub const path_bytes: usize = 4096;
    pub const path_depth: usize = 256;
};

pub const Error = error{
    OutOfMemory,
    /// The patch is larger than `limits.patch_bytes`, or changes more than `limits.files` files.
    PatchTooLarge,
    /// No file is changed: the text holds no diff.
    NoChange,
    /// A hunk's lines do not add up to its `@@` counts, a line in it is no hunk line, it
    /// changes nothing, `---` and `+++` name a file and no hunk follows them, or the patch
    /// ends inside a line of a hunk or of a file's header.
    MalformedHunk,
    /// A `GIT binary patch` or `Binary files … differ`: only text hunks are applied.
    BinaryChange,
    /// `old mode`/`new mode`, or a mode line on a created file other than a regular file's.
    ModeChange,
    /// A path that is absolute, climbs with `..`, holds a backslash, a colon, a NUL or an
    /// empty component, or is longer or deeper than `limits` allow.
    PathOutsideTree,
    /// A quoted path (`"a/x\tb"`): git quotes a name it cannot write plainly.
    QuotedPath,
    /// The names of a change disagree: `---` and `+++` name different files with no rename,
    /// or a section or a hunk names no file at all.
    InconsistentNames,
    /// Two changes modify, rename or delete one file: a patch is one commit's, which changes a
    /// file once.
    ChangedTwice,
};

/// Why a patch was refused, for the build to print: the message names what was read.
pub const Diagnostic = struct {
    /// The patch's 1-based line, when known.
    line: u32 = 0,
    message: []const u8 = "",
};

/// A path a patch names, let through by `inside`: relative, inside the tree, within
/// `limits`. Only `inside` makes one, so the tree is handed no path its rules refuse.
pub const Path = struct {
    bytes: []const u8,
};

/// One file's change.
pub const Change = struct {
    kind: Kind,
    /// The path read, in the tree as it was before the patch: null for a created file.
    from: ?Path,
    /// The path written: null for a deleted file.
    to: ?Path,
    /// Whether a created file is executable. A file written from another keeps that one's
    /// permissions.
    executable: bool = false,
    /// The hunks, as parallax read them; none for a rename or copy with no change of text,
    /// or an empty created file.
    file: parallax.patch.File,

    pub const Kind = enum { modify, create, delete, rename, copy };

    /// The path a refusal names.
    pub fn path(change: Change) []const u8 {
        return (change.to orelse change.from.?).bytes; // safe: `read` gives every change a name
    }
};

/// A patch's changes. It borrows the patch's bytes.
pub const Patch = struct {
    changes: []const Change,
    /// Private: where the changes and what parallax read live.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(patch: *Patch) void {
        patch.arena.deinit();
        patch.* = undefined;
    }
};

pub const Untrusted = aegis.input.Untrusted([]const u8);

const Reading = struct { gpa: Allocator, diagnostic: *Diagnostic };

/// Reads one patch's changes. The result borrows `bytes`'s text.
pub fn read(gpa: Allocator, bytes: Untrusted, diagnostic: *Diagnostic) Error!Patch {
    return bytes.parse(Reading{ .gpa = gpa, .diagnostic = diagnostic }, readChanges);
}

fn refuse(r: Reading, err: Error, comptime format: []const u8, args: anytype) Error {
    r.diagnostic.message = r.gpa.print(format, args) catch "";
    return err;
}

fn readChanges(r: Reading, text: []const u8) Error!Patch {
    if (aegis.units.Bytes(u64).fromRaw(text.len).compare(limits.patch_bytes) == .gt) return refuse(r, error.PatchTooLarge, "{d} bytes, above the {d} a patch is read to", .{ text.len, limits.patch_bytes.raw() });
    var arena_state: std.heap.ArenaAllocator = .init(r.gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var changes: std.ArrayList(Change) = .empty;
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    var files: usize = 0;
    var diffs: Diffs = .{ .rest = text };
    while (diffs.next()) |diff| {
        var parse_diagnostics: parallax.patch.Diagnostics = .{};
        // The arena's, as the changes that borrow it are.
        const parsed = parallax.patch.parse(arena, diff.text, .{ .diagnostics = &parse_diagnostics }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidHunkHeader, error.HunkLengthMismatch, error.UnexpectedLine => return malformed(r, diff.line + parse_diagnostics.line - 1, "{s}", .{parse_diagnostics.message}),
        };
        try checkAsGit(r, diff);
        files += parsed.files.len;
        if (files > limits.files) return refuse(r, error.PatchTooLarge, "{d} files, above the {d} a patch may change", .{ files, limits.files });
        for (parsed.files) |file| {
            const change = (try changeOf(r, file)) orelse continue;
            switch (change.kind) {
                .modify, .delete, .rename => {
                    const from = change.from.?.bytes; // safe: only a created file has no name to read
                    if ((try changed.getOrPut(arena, from)).found_existing) return refuse(r, error.ChangedTwice, "{s} is changed twice: a patch holds one commit, as git format-patch writes it", .{from});
                },
                .create, .copy => {},
            }
            try changes.append(arena, change);
        }
    }
    if (changes.items.len == 0) return refuse(r, error.NoChange, "no file is changed: a patch is a diff, as git diff or git format-patch writes one", .{});
    return .{ .changes = changes.items, .arena = arena_state };
}

/// Refuses a hunk, naming the patch's `line`.
fn malformed(r: Reading, line: u64, comptime format: []const u8, args: anytype) Error {
    r.diagnostic.line = std.math.lossyCast(u32, line);
    return refuse(r, error.MalformedHunk, "line {d}: " ++ format, .{line} ++ args);
}

/// The text of one diff, and the number of its first line in the patch.
const Diff = struct { text: []const u8, line: u64 };

/// The diffs of a patch: each mail's, without the message before it, or the whole of a text
/// that is no mail. No line of a hunk begins a mail, so none is cut.
const Diffs = struct {
    rest: []const u8,
    line: u64 = 1,

    fn next(d: *Diffs) ?Diff {
        if (d.rest.len == 0) return null;
        if (beginsMail(d.peek())) {
            d.skip();
            while (d.rest.len != 0 and !beginsMail(d.peek()) and !endsMessage(d.peek())) d.skip();
        }
        const text = d.rest;
        const line = d.line;
        while (d.rest.len != 0 and !beginsMail(d.peek())) d.skip();
        return .{ .text = text[0 .. text.len - d.rest.len], .line = line };
    }

    fn peek(d: *const Diffs) []const u8 {
        return cutLine(d.rest)[0];
    }

    fn skip(d: *Diffs) void {
        d.rest = cutLine(d.rest)[1];
        d.line += 1;
    }
};

/// Whether `line` is the first of a mail `git format-patch` writes: `From <commit> <date>`.
fn beginsMail(line: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, line, "From ") orelse return false;
    const commit = (std.mem.cutScalar(u8, rest, ' ') orelse return false)[0];
    if (commit.len != 40 and commit.len != 64) return false;
    for (commit) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Whether a mail's message ends before `line`, by the rule `git am` ends it: at `---` alone,
/// or at the first line of a diff.
fn endsMessage(line: []const u8) bool {
    if (startsWith(line, "diff -") or startsWith(line, "Index: ")) return true;
    const rest = std.mem.cutPrefix(u8, line, "---") orelse return false;
    if (rest.len > 1 and rest[0] == ' ' and !std.ascii.isWhitespace(rest[1])) return true;
    return std.mem.trim(u8, rest, &std.ascii.whitespace).len == 0;
}

/// Refuses what `git apply` does and parallax's reading lets by. parallax reads as GNU patch
/// does, which takes hunks git never writes, so each is read again as git reads it. A hunk ends
/// where its counts are met, and what follows is kept as text before the next file: between a
/// hunk and the next file or the mail's signature, a line that begins as a hunk's does is one
/// the counts left out. A line with no newline at the patch's end was cut short, in a file's
/// header as in a hunk: a name there would be another file's.
fn checkAsGit(r: Reading, diff: Diff) Error!void {
    var rest = diff.text;
    var number = diff.line;
    var after: enum { text, header, hunk } = .text;
    while (rest.len != 0) {
        if (startsWith(rest, "@@ -")) {
            var scan_diagnostics: parallax.patch.Diagnostics = .{};
            const hunk = parallax.patch.scanHunk(rest, .{ .dialect = .git, .diagnostics = &scan_diagnostics }) catch |err| switch (err) {
                error.InvalidHunkHeader, error.HunkLengthMismatch, error.UnexpectedLine, error.HunkWithoutChange => return malformed(r, number + scan_diagnostics.line - 1, "{s}", .{scan_diagnostics.message}),
            };
            rest = rest[hunk.consumed..];
            number += hunk.lines;
            after = .hunk;
            continue;
        }
        const line, const next = cutLine(rest);
        if (startsWith(line, "--- ") and startsWith(next, "+++ ")) {
            rest = cutLine(next)[1];
            number += 2;
            after = .text;
            continue;
        }
        if (startsWith(line, "diff ")) {
            after = .header;
        } else if (startsWith(line, "From ") or std.mem.eql(u8, std.mem.trimEnd(u8, line, " \r"), "--")) {
            after = .text;
        } else if (after == .hunk and line.len != 0 and std.mem.findScalar(u8, " \t+-\\", line[0]) != null) {
            return malformed(r, number, "`{s}` is past the lines its hunk's `@@` counts", .{line});
        }
        // A line of the whole of what is left has no newline.
        if (after == .header and line.len == rest.len) return malformed(r, number, "the patch ends inside a line of a file's header", .{});
        rest = next;
        number += 1;
    }
}

/// The first line of `text`, without its newline, and what follows it.
fn cutLine(text: []const u8) struct { []const u8, []const u8 } {
    return std.mem.cutScalar(u8, text, '\n') orelse .{ text, "" };
}

/// The change one of parallax's sections makes, or null for text that is no file's change
/// (a mail's signature after the last hunk).
fn changeOf(r: Reading, file: parallax.patch.File) Error!?Change {
    var git: ?[]const u8 = null;
    var created = false;
    var executable = false;
    var deleted = false;
    var renamed: [2]?Path = .{ null, null };
    var copied: [2]?Path = .{ null, null };
    for (file.header) |line| {
        if (startsWith(line, "diff --git ")) {
            git = line;
        } else if (git == null) {
            // Before a `diff --git`, a mail's diffstat or a message with no mail's first line:
            // binary or mode words there are prose.
            continue;
        } else if (startsWith(line, "GIT binary patch") or (startsWith(line, "Binary files ") and std.mem.endsWith(u8, line, " differ"))) {
            return refuse(r, error.BinaryChange, "{s}: a binary change; only text hunks are applied", .{line});
        } else if (startsWith(line, "old mode ") or startsWith(line, "new mode ")) {
            return refuse(r, error.ModeChange, "{s}: `{s}`: a mode change is not applied", .{ git.?, line });
        } else if (startsWith(line, "new file mode ")) {
            executable = try regular(r, git.?, line["new file mode ".len..]);
            created = true;
        } else if (startsWith(line, "deleted file mode ")) {
            deleted = true;
        } else if (startsWith(line, "rename from ")) {
            renamed[0] = try inside(r, line["rename from ".len..]);
        } else if (startsWith(line, "rename to ")) {
            renamed[1] = try inside(r, line["rename to ".len..]);
        } else if (startsWith(line, "copy from ")) {
            copied[0] = try inside(r, line["copy from ".len..]);
        } else if (startsWith(line, "copy to ")) {
            copied[1] = try inside(r, line["copy to ".len..]);
        }
    }
    // git writes a file's names and its hunks together, or neither.
    if (file.old_name) |name| {
        if (file.hunks.len == 0) return refuse(r, error.MalformedHunk, "`--- {s}` with no hunk after its names", .{name});
    } else if (file.hunks.len != 0) {
        const hunk = file.hunks[0];
        return refuse(r, error.InconsistentNames, "hunk `@@ -{d},{d} +{d},{d} @@` with no `---` and `+++` before it: it names no file", .{ hunk.old_start, hunk.old_len, hunk.new_start, hunk.new_len });
    }
    const old = if (file.old_name) |name| try named(r, name, "a/") else null;
    const new = if (file.new_name) |name| try named(r, name, "b/") else null;
    if (renamed[0] != null or renamed[1] != null or copied[0] != null or copied[1] != null) {
        const rename = renamed[0] != null or renamed[1] != null;
        const pair = if (rename) renamed else copied;
        const from = pair[0] orelse return refuse(r, error.InconsistentNames, "{s}: a rename or copy with no `from` line", .{git.?});
        const to = pair[1] orelse return refuse(r, error.InconsistentNames, "{s}: a rename or copy with no `to` line", .{git.?});
        if (file.old_name != null and !same(old, from)) return refuse(r, error.InconsistentNames, "{s}: `---` names {s}, not {s}", .{ git.?, if (old) |o| o.bytes else "/dev/null", from.bytes });
        if (file.new_name != null and !same(new, to)) return refuse(r, error.InconsistentNames, "{s}: `+++` names {s}, not {s}", .{ git.?, if (new) |n| n.bytes else "/dev/null", to.bytes });
        return .{ .kind = if (rename) .rename else .copy, .from = from, .to = to, .file = file };
    }
    if (file.old_name == null and file.new_name == null) {
        // No `---`: a git header alone (an empty file created or deleted), or text that is no change.
        const line = git orelse return null;
        const name = try gitName(r, line);
        if (created and !deleted) return .{ .kind = .create, .from = null, .to = name, .executable = executable, .file = file };
        if (deleted and !created) return .{ .kind = .delete, .from = name, .to = null, .file = file };
        return refuse(r, error.InconsistentNames, "{s}: a header that changes nothing a hunk carries", .{line});
    }
    if (old == null and new == null) return refuse(r, error.InconsistentNames, "/dev/null becomes /dev/null", .{});
    if (old == null) return .{ .kind = .create, .from = null, .to = new, .executable = executable, .file = file };
    if (new == null) return .{ .kind = .delete, .from = old, .to = null, .file = file };
    if (!same(old, new.?)) return refuse(r, error.InconsistentNames, "`---` names {s} and `+++` {s}, with no rename", .{ old.?.bytes, new.?.bytes });
    if (created or deleted) return refuse(r, error.InconsistentNames, "{s}: created or deleted, yet both names are files", .{git.?});
    return .{ .kind = .modify, .from = old, .to = new, .file = file };
}

/// Whether a created file's mode is an executable's. It is a regular file's; a link or a
/// submodule is refused.
fn regular(r: Reading, git: []const u8, mode: []const u8) Error!bool {
    if (std.mem.eql(u8, mode, "100644")) return false;
    if (std.mem.eql(u8, mode, "100755")) return true;
    return refuse(r, error.ModeChange, "{s}: mode {s} is no regular file's", .{ git, mode });
}

/// The path of a `---` or `+++` name: `/dev/null` is null, any other starts with `prefix`.
fn named(r: Reading, name: []const u8, prefix: []const u8) Error!?Path {
    if (std.mem.eql(u8, name, "/dev/null")) return null;
    if (name.len != 0 and name[0] == '"') return refuse(r, error.QuotedPath, "{s}: a quoted name; write the patch with `git -c core.quotePath=false format-patch`, or rename the file", .{name});
    if (!startsWith(name, prefix)) return refuse(r, error.InconsistentNames, "`{s}` is not `{s}…`: paths are read as git writes them", .{ name, prefix });
    return try inside(r, name[prefix.len..]);
}

/// The name a `diff --git a/<p> b/<p>` line gives a file whose two names are the same.
fn gitName(r: Reading, line: []const u8) Error!Path {
    const rest = line["diff --git ".len..];
    if (rest.len != 0 and rest[0] == '"') return refuse(r, error.QuotedPath, "{s}: a quoted name", .{line});
    // `a/<p> b/<p>`: both halves the same length.
    if (rest.len < "a/ b/".len or (rest.len - " ".len) % 2 != 0) return refuse(r, error.InconsistentNames, "{s}: no one name", .{line});
    const half = (rest.len - " ".len) / 2;
    const a = rest[0..half];
    const b = rest[half + 1 ..];
    if (rest[half] != ' ' or !startsWith(a, "a/") or !startsWith(b, "b/") or !std.mem.eql(u8, a[2..], b[2..]))
        return refuse(r, error.InconsistentNames, "{s}: no one name", .{line});
    return inside(r, a[2..]);
}

/// `raw` let through as a path inside the tree: the parser an untrusted path goes through.
fn inside(r: Reading, raw: []const u8) Error!Path {
    return aegis.input.Untrusted([]const u8).init(raw).parse(r, checkPath);
}

/// A path when it stays inside the tree: relative, no `.` or `..` or empty component, no
/// backslash, colon or NUL, within `limits`.
fn checkPath(r: Reading, path: []const u8) Error!Path {
    if (path.len == 0 or path.len > limits.path_bytes) return refuse(r, error.PathOutsideTree, "`{s}` is no path inside the tree", .{path});
    if (path[0] == '"') return refuse(r, error.QuotedPath, "`{s}`: a quoted name", .{path});
    var depth: usize = 0;
    var steps = std.mem.splitScalar(u8, path, '/');
    while (steps.next()) |step| {
        depth += 1;
        if (depth > limits.path_depth or step.len == 0 or std.mem.eql(u8, step, ".") or std.mem.eql(u8, step, "..") or std.mem.findAny(u8, step, "\\:\x00") != null)
            return refuse(r, error.PathOutsideTree, "`{s}` is no path inside the tree", .{path});
    }
    return .{ .bytes = path };
}

fn startsWith(text: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, text, prefix);
}

fn same(x: ?Path, y: Path) bool {
    return if (x) |v| std.mem.eql(u8, v.bytes, y.bytes) else false;
}

//! One patch of a series, read as the changes it makes to a tree. A patch is a
//! mail as `git format-patch` writes one (its message, then the diff), or a bare
//! `git diff`. A mail's message is prose, whatever it quotes. parallax reads the
//! unified diff and keeps each file's git header lines verbatim; this reads those
//! headers: a created, deleted, renamed or copied file, its mode, its quoted name,
//! and a binary change's hunks. A path that leaves the tree is refused by name.

const std = @import("std");
const aegis = @import("aegis");
const parallax = @import("parallax");
const binary = @import("binary.zig");
const naming = @import("name.zig");
const Allocator = std.mem.Allocator;

/// What a series reader refuses past; `name.zig` has a path's own.
pub const limits = struct {
    /// The largest patch read: a patch over an upstream is source, never this large.
    pub const patch_bytes: aegis.units.Bytes(u64) = .fromRaw(64 << 20);
    /// The most files one patch changes.
    pub const files: usize = 1 << 16;
    /// The largest file a patch reads or makes, and the most its binary changes make together.
    pub const file_bytes: aegis.units.Bytes(u64) = .fromRaw(1 << 30);
};

pub const Error = error{
    OutOfMemory,
    /// The patch is larger than `limits.patch_bytes`, or changes more than `limits.files` files.
    PatchTooLarge,
    /// No file is changed: the text holds no diff.
    NoChange,
    /// A hunk's lines do not add up to its `@@` counts, a line in it is no hunk line, it
    /// changes nothing, `---` and `+++` name a file and no hunk follows them, a binary hunk's
    /// lines are not git's base 85, or the patch ends inside a line of a hunk or of a file's
    /// header.
    MalformedHunk,
    /// A binary change without its data (`Binary files … differ`), or without the full object
    /// ids that hold it.
    BinaryChange,
    /// A mode that is no file's or link's, or a file that becomes a link in one change.
    ModeChange,
    /// A path that is absolute, climbs with `..`, holds a backslash, a colon, a NUL or an
    /// empty component, or is longer or deeper than `name.zig`'s limits allow.
    PathOutsideTree,
    /// A quoted path (`"a/x\tb"`) that git's quoting does not read.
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

/// A path a patch names, let through by `name.inside`.
pub const Path = naming.Path;

/// What stands at a path of a tree, as git tells it: a link, or a file its owner may run or not.
pub const Mode = enum {
    file,
    executable,
    link,

    /// The digits git writes it with.
    pub fn digits(mode: Mode) []const u8 {
        return switch (mode) {
            .file => "100644",
            .executable => "100755",
            .link => "120000",
        };
    }
};

/// One file's change.
pub const Change = struct {
    kind: Kind,
    /// The path read, in the tree as it was before the patch: null for a created file.
    from: ?Path,
    /// The path written: null for a deleted file.
    to: ?Path,
    /// What the patch says stands at `from`, when it does.
    old_mode: ?Mode = null,
    /// What stands at `to` after it: what stood at `from` when the patch does not say.
    new_mode: ?Mode = null,
    /// The hunks, as parallax read them; none for a rename or copy with no change of text, a
    /// change of mode, a binary change, or an empty created file.
    file: parallax.patch.File,
    /// A binary change's hunks. Such a change has none of text.
    binary: ?binary.Change = null,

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
            const change = (try changeOf(r, arena, file)) orelse continue;
            switch (change.kind) {
                .modify, .delete, .rename => {
                    const from = change.from.?.bytes; // safe: only a created file has no name to read
                    if ((try changed.getOrPut(arena, from)).found_existing) return refuse(r, error.ChangedTwice, "{f} is changed twice: a patch holds one commit, as git format-patch writes it", .{naming.shown(from)});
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

/// How a patch's text is laid out.
pub const Layout = struct {
    /// Where the first file's change begins: what is before it is the message.
    diff: usize,
    /// How many mails the text is of; one that is no mail counts for one.
    mails: usize,
};

/// Where the parts of a patch's `text` are, whether or not `read` takes it.
pub fn layoutOf(text: []const u8) Layout {
    var diffs: Diffs = .{ .rest = text };
    var layout: Layout = .{ .diff = text.len, .mails = 0 };
    while (diffs.next()) |diff| {
        layout.mails += 1;
        if (layout.diff != text.len) continue;
        const end = text.len - diffs.rest.len;
        var rest = diff.text;
        while (rest.len != 0) {
            const line, const next = cutLine(rest);
            if (startsWith(line, "diff ") or (startsWith(line, "--- ") and startsWith(next, "+++ "))) {
                layout.diff = end - rest.len;
                break;
            }
            rest = next;
        }
    }
    return layout;
}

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
pub fn cutLine(text: []const u8) struct { []const u8, []const u8 } {
    return std.mem.cutScalar(u8, text, '\n') orelse .{ text, "" };
}

/// What git's header lines say of a file's change.
const Header = struct {
    /// The `diff --git` line.
    git: ?[]const u8 = null,
    created: bool = false,
    deleted: bool = false,
    old_mode: ?Mode = null,
    new_mode: ?Mode = null,
    renamed: [2]?Path = .{ null, null },
    copied: [2]?Path = .{ null, null },
    /// The object ids of an `index` line.
    ids: ?[2][]const u8 = null,
    binary: ?binary.Change = null,

    fn read(r: Reading, arena: Allocator, lines: []const []const u8) Error!Header {
        var h: Header = .{};
        for (lines, 1..) |line, after| {
            if (startsWith(line, "diff --git ")) {
                h.git = line;
                continue;
            }
            // Before a `diff --git`, a mail's diffstat or a message with no mail's first line:
            // binary or mode words there are prose.
            const git = h.git orelse continue;
            if (startsWith(line, "GIT binary patch")) {
                h.binary = try binaryOf(r, arena, h, lines[after..]);
                // What follows its hunks is text before the next file.
                break;
            }
            if ((startsWith(line, "Binary files ") or startsWith(line, "Files ")) and std.mem.endsWith(u8, line, " differ"))
                return refuse(r, error.BinaryChange, "{s}: a binary change without its data: `git format-patch` and `git diff --binary` write it", .{line});
            try h.field(r, arena, git, line);
        }
        return h;
    }

    fn field(h: *Header, r: Reading, arena: Allocator, git: []const u8, line: []const u8) Error!void {
        const cut = std.mem.cutPrefix;
        if (cut(u8, line, "old mode ")) |mode| {
            h.old_mode = try modeOf(r, git, mode);
        } else if (cut(u8, line, "new mode ")) |mode| {
            h.new_mode = try modeOf(r, git, mode);
        } else if (cut(u8, line, "new file mode ")) |mode| {
            h.new_mode = try modeOf(r, git, mode);
            h.created = true;
        } else if (cut(u8, line, "deleted file mode ")) |mode| {
            h.old_mode = try modeOf(r, git, mode);
            h.deleted = true;
        } else if (cut(u8, line, "index ")) |rest| {
            const ids, const mode = std.mem.cutScalar(u8, rest, ' ') orelse .{ rest, "" };
            const old, const new = std.mem.cut(u8, ids, "..") orelse return;
            h.ids = .{ old, new };
            // Written when the mode stays, and there alone.
            if (mode.len != 0) h.old_mode = try modeOf(r, git, mode);
        } else if (cut(u8, line, "rename from ")) |name| {
            h.renamed[0] = try bare(r, arena, name);
        } else if (cut(u8, line, "rename to ")) |name| {
            h.renamed[1] = try bare(r, arena, name);
        } else if (cut(u8, line, "copy from ")) |name| {
            h.copied[0] = try bare(r, arena, name);
        } else if (cut(u8, line, "copy to ")) |name| {
            h.copied[1] = try bare(r, arena, name);
        }
    }
};

/// The binary change whose hunks `lines` begin with.
fn binaryOf(r: Reading, arena: Allocator, header: Header, lines: []const []const u8) Error!binary.Change {
    const git = header.git.?; // safe: read past a `diff --git` line alone
    const ids = header.ids orelse return refuse(r, error.BinaryChange, "{s}: a binary change with no `index` line to hold it", .{git});
    if (!binary.isFull(ids[0]) or !binary.isFull(ids[1]) or ids[0].len != ids[1].len)
        return refuse(r, error.BinaryChange, "{s}: a binary change is held by the full object ids of its `index` line, and `{s}..{s}` are none: `git diff --binary` writes them", .{ git, ids[0], ids[1] });
    var reading: binary.Reading = .{ .arena = arena, .lines = lines, .limit = limits.file_bytes };
    const forward = try nextHunk(r, git, &reading);
    const back = try nextHunk(r, git, &reading);
    return .{
        .old = ids[0],
        .new = ids[1],
        .forward = forward orelse return refuse(r, error.MalformedHunk, "{s}: `GIT binary patch` with no hunk after it", .{git}),
        .back = back,
    };
}

fn nextHunk(r: Reading, git: []const u8, reading: *binary.Reading) Error!?binary.Hunk {
    return reading.next() catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed => refuse(r, error.MalformedHunk, "{s}: its binary patch: {s}", .{ git, reading.why }),
    };
}

/// The change one of parallax's sections makes, or null for text that is no file's change
/// (a mail's signature after the last hunk).
fn changeOf(r: Reading, arena: Allocator, file: parallax.patch.File) Error!?Change {
    const header: Header = try .read(r, arena, file.header);
    // git writes a file's names and its hunks together, or neither.
    if (file.old_name) |name| {
        if (file.hunks.len == 0) return refuse(r, error.MalformedHunk, "`--- {s}` with no hunk after its names", .{name});
        if (header.binary != null) return refuse(r, error.InconsistentNames, "{s}: a binary change and hunks of text", .{header.git.?}); // safe: a binary change is read after it
    } else if (file.hunks.len != 0) {
        const hunk = file.hunks[0];
        return refuse(r, error.InconsistentNames, "hunk `@@ -{d},{d} +{d},{d} @@` with no `---` and `+++` before it: it names no file", .{ hunk.old_start, hunk.old_len, hunk.new_start, hunk.new_len });
    }
    if (header.old_mode) |old| if (header.new_mode) |new| {
        if ((old == .link) != (new == .link)) return refuse(r, error.ModeChange, "{s}: a file that becomes a link, or a link a file, is a deletion and a creation", .{header.git.?}); // safe: modes are read after it
    };
    var change = (try kindOf(r, arena, file, header)) orelse return null;
    change.old_mode = header.old_mode;
    change.new_mode = header.new_mode;
    change.binary = header.binary;
    return change;
}

/// A change's kind and names, by git's header and the `---` and `+++` lines.
fn kindOf(r: Reading, arena: Allocator, file: parallax.patch.File, header: Header) Error!?Change {
    const old = if (file.old_name) |name| try named(r, arena, name, "a/") else null;
    const new = if (file.new_name) |name| try named(r, arena, name, "b/") else null;
    const rename = header.renamed[0] != null or header.renamed[1] != null;
    if (rename or header.copied[0] != null or header.copied[1] != null) {
        const git = header.git.?; // safe: read past a `diff --git` line alone
        const pair = if (rename) header.renamed else header.copied;
        const from = pair[0] orelse return refuse(r, error.InconsistentNames, "{s}: a rename or copy with no `from` line", .{git});
        const to = pair[1] orelse return refuse(r, error.InconsistentNames, "{s}: a rename or copy with no `to` line", .{git});
        if (file.old_name != null and !same(old, from)) return refuse(r, error.InconsistentNames, "{s}: `---` names {f}, not {f}", .{ git, naming.shown(if (old) |o| o.bytes else "/dev/null"), naming.shown(from.bytes) });
        if (file.new_name != null and !same(new, to)) return refuse(r, error.InconsistentNames, "{s}: `+++` names {f}, not {f}", .{ git, naming.shown(if (new) |n| n.bytes else "/dev/null"), naming.shown(to.bytes) });
        return .{ .kind = if (rename) .rename else .copy, .from = from, .to = to, .file = file };
    }
    if (file.old_name == null and file.new_name == null) {
        // No `---`: a git header alone (an empty file created or deleted, a mode or a binary
        // change), or text that is no change.
        const line = header.git orelse return null;
        const name = try gitName(r, arena, line);
        if (header.created and !header.deleted) return .{ .kind = .create, .from = null, .to = name, .file = file };
        if (header.deleted and !header.created) return .{ .kind = .delete, .from = name, .to = null, .file = file };
        if (header.created or (header.binary == null and header.new_mode == null)) return refuse(r, error.InconsistentNames, "{s}: a header that changes nothing a hunk carries", .{line});
        return .{ .kind = .modify, .from = name, .to = name, .file = file };
    }
    if (old == null and new == null) return refuse(r, error.InconsistentNames, "/dev/null becomes /dev/null", .{});
    if (old == null) return .{ .kind = .create, .from = null, .to = new, .file = file };
    if (new == null) return .{ .kind = .delete, .from = old, .to = null, .file = file };
    if (!same(old, new.?)) return refuse(r, error.InconsistentNames, "`---` names {f} and `+++` {f}, with no rename", .{ naming.shown(old.?.bytes), naming.shown(new.?.bytes) });
    if (header.created or header.deleted) return refuse(r, error.InconsistentNames, "{s}: created or deleted, yet both names are files", .{header.git.?}); // safe: both are read after it
    return .{ .kind = .modify, .from = old, .to = new, .file = file };
}

/// A file's or a link's mode. A submodule is a commit of another repository, and refused.
fn modeOf(r: Reading, git: []const u8, digits: []const u8) Error!Mode {
    for (std.enums.values(Mode)) |mode| if (std.mem.eql(u8, digits, mode.digits())) return mode;
    return refuse(r, error.ModeChange, "{s}: mode {s} is no file's or link's", .{ git, digits });
}

/// The path of a `---` or `+++` name: `/dev/null` is null, any other starts with `prefix`,
/// within its quotes when it has them.
fn named(r: Reading, arena: Allocator, name: []const u8, prefix: []const u8) Error!?Path {
    if (std.mem.eql(u8, name, "/dev/null")) return null;
    const plain = try unquoted(r, arena, name);
    if (!startsWith(plain, prefix)) return refuse(r, error.InconsistentNames, "`{s}` is not `{s}…`: paths are read as git writes them", .{ name, prefix });
    return try inside(r, plain[prefix.len..]);
}

/// The path of a rename's or copy's line, which has no prefix.
fn bare(r: Reading, arena: Allocator, name: []const u8) Error!Path {
    return inside(r, try unquoted(r, arena, name));
}

/// The whole of `name`, out of its quotes when it has them.
fn unquoted(r: Reading, arena: Allocator, name: []const u8) Error![]const u8 {
    if (name.len == 0 or name[0] != '"') return name;
    const read_name = try unquote(r, arena, name);
    if (read_name.rest.len != 0) return refuse(r, error.QuotedPath, "{s}: a quoted name ends before the line does", .{name});
    return read_name.name;
}

fn unquote(r: Reading, arena: Allocator, text: []const u8) Error!naming.Unquoted {
    return naming.unquote(arena, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadQuote => refuse(r, error.QuotedPath, "{s}: no name as git quotes one", .{text}),
    };
}

/// The name a `diff --git a/<p> b/<p>` line gives a file whose two names are the same, either
/// of them in quotes. git tells two names without quotes apart by their being the same.
fn gitName(r: Reading, arena: Allocator, line: []const u8) Error!Path {
    const rest = line["diff --git ".len..];
    const no_name = "{s}: no one name";
    const names: [2][]const u8 = if (rest.len != 0 and rest[0] == '"') names: {
        const first = try unquote(r, arena, rest);
        if (!startsWith(first.rest, " ")) return refuse(r, error.InconsistentNames, no_name, .{line});
        break :names .{ first.name, try unquoted(r, arena, first.rest[1..]) };
    } else if (std.mem.cut(u8, rest, " \"")) |halves|
        .{ halves[0], try unquoted(r, arena, rest[halves[0].len + 1 ..]) }
    else names: {
        // `a/<p> b/<p>`: both halves the same length.
        if (rest.len == 0 or (rest.len - 1) % 2 != 0) return refuse(r, error.InconsistentNames, no_name, .{line});
        const half = (rest.len - 1) / 2;
        if (rest[half] != ' ') return refuse(r, error.InconsistentNames, no_name, .{line});
        break :names .{ rest[0..half], rest[half + 1 ..] };
    };
    if (!startsWith(names[0], "a/") or !startsWith(names[1], "b/") or !std.mem.eql(u8, names[0][2..], names[1][2..]))
        return refuse(r, error.InconsistentNames, no_name, .{line});
    return inside(r, names[0][2..]);
}

/// `raw` let through as a path inside the tree: the parser an untrusted path goes through.
fn inside(r: Reading, raw: []const u8) Error!Path {
    return aegis.input.Untrusted([]const u8).init(raw).parse(r, checkPath);
}

fn checkPath(r: Reading, path: []const u8) Error!Path {
    return naming.inside(path) catch |err| switch (err) {
        error.PathOutsideTree => refuse(r, error.PathOutsideTree, "`{f}` is no path inside the tree", .{naming.shown(path)}),
    };
}

fn startsWith(text: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, text, prefix);
}

fn same(x: ?Path, y: Path) bool {
    return if (x) |v| std.mem.eql(u8, v.bytes, y.bytes) else false;
}

//! The patched tree: the upstream's tree copied whole, then each patch of the
//! series applied to the copy in order, each hunk exactly where it says, with no fuzz and
//! no offset. Bytes are copied and compared as they are: no line ending is translated.

const std = @import("std");
const aegis = @import("aegis");
const parallax = @import("parallax");
const series = @import("series.zig");
const input = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The largest file of the upstream a patch changes.
pub const file_bytes: aegis.units.Bytes(u64) = .fromRaw(1 << 30);

pub const Error = series.Error || error{
    /// An entry of the upstream that is no file, directory or link inside the tree (a device,
    /// a link out of it), or one a patch changes that is no file.
    UnsupportedEntry,
    /// A change reads a file the tree does not hold.
    MissingFile,
    /// A change creates a file, or renames or copies one onto a path, the tree holds already, or
    /// in a directory that is a file or a link in the tree.
    FileExists,
    /// A hunk does not apply exactly where it says.
    HunkFailed,
    /// A deletion leaves lines of the file.
    DeletionLeavesContent,
} || Io.Dir.OpenError || Io.Dir.CreateDirPathError || Io.Dir.CopyFileError || Io.Dir.ReadLinkError || Io.Dir.SymLinkError || Io.Dir.StatFileError || Io.Dir.DeleteFileError || Io.Dir.DeleteDirError || Io.Dir.DeleteTreeError || Io.Dir.WriteFileError || aegis.own.ReadFileError;

/// Why the tree could not be made: the message names the patch, the file and the hunk.
pub const Diagnostic = struct { message: []const u8 = "" };

/// Copies `upstream`'s tree into `out`, which is empty, and applies `patches`, each a
/// path to a patch, in the order given.
pub fn make(io: Io, gpa: Allocator, upstream: Io.Dir, out: Io.Dir, patches: []const []const u8, diagnostic: *Diagnostic) Error!void {
    try copy(io, gpa, upstream, out, diagnostic);
    for (patches) |path| {
        const name = std.Io.Dir.path.basename(path);
        const bytes = input.patch(io, gpa, path, series.limits.patch_bytes) catch |err| return refuse(gpa, diagnostic, err, "{s} cannot be read", .{name});
        defer gpa.free(bytes);
        var read_diagnostic: series.Diagnostic = .{};
        var patch = series.read(gpa, .init(bytes), &read_diagnostic) catch |err| {
            diagnostic.message = gpa.print("{s}: {s}", .{ name, read_diagnostic.message }) catch "";
            return err;
        };
        defer patch.deinit();
        try applyPatch(io, gpa, out, name, patch.changes, diagnostic);
    }
}

/// Copies every file, directory and link of `from` into `to`, which is empty. A link is
/// copied as one.
pub fn copy(io: Io, gpa: Allocator, from: Io.Dir, to: Io.Dir, diagnostic: *Diagnostic) Error!void {
    var walker = try from.walkSelectively(gpa);
    defer walker.deinit();
    while (walker.next(io) catch |err| return refuse(gpa, diagnostic, err, "the upstream's files cannot be listed", .{})) |found| {
        var entry = found;
        errdefer explain(gpa, diagnostic, "{s} in the upstream cannot be copied", .{entry.path});
        // Some file systems list an entry without its kind.
        if (entry.kind == .unknown) entry.kind = (try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false })).kind;
        switch (entry.kind) {
            .directory => {
                try to.createDirPath(io, entry.path);
                try walker.enter(io, entry);
            },
            .file => try from.copyFile(entry.path, to, entry.path, io, .{}),
            .sym_link => try copyLink(io, gpa, to, entry, diagnostic),
            else => return refuse(gpa, diagnostic, error.UnsupportedEntry, "{s} in the upstream is a {t}: only files, directories and links are copied", .{ entry.path, entry.kind }),
        }
    }
}

/// Makes the link `entry` again in `to`, its target as it is written, when that is inside the
/// tree.
fn copyLink(io: Io, gpa: Allocator, to: Io.Dir, entry: Io.Dir.Walker.Entry, diagnostic: *Diagnostic) Error!void {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const target = try input.link(io, entry.dir, entry.basename, &buffer);
    if (!staysInside(entry.depth() - 1, target)) return refuse(gpa, diagnostic, error.UnsupportedEntry, "{s} in the upstream links to {s}: a link is copied when its target is inside the tree", .{ entry.path, target });
    // Windows tells a link to a directory from one to a file. A link to nothing is a file's.
    const is_directory = if (entry.dir.statFile(io, entry.basename, .{})) |stat| stat.kind == .directory else |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => false,
        else => |e| return e,
    };
    try to.symLink(io, target, entry.path, .{ .is_directory = is_directory });
}

/// Whether the target of a link `depth` directories down is inside the tree: relative, and
/// climbing at most to the tree's root before it goes down. One that climbs after it has gone
/// down is refused, as a directory it goes through may itself be a link.
fn staysInside(depth: usize, target: []const u8) bool {
    if (target.len == 0 or std.Io.Dir.path.isAbsolute(target)) return false;
    var climbed: usize = 0;
    var descended = false;
    var steps = std.mem.tokenizeAny(u8, target, "/" ++ std.Io.Dir.path.sep_str);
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

/// Says why, and returns `err`.
pub fn refuse(gpa: Allocator, diagnostic: *Diagnostic, err: anytype, comptime format: []const u8, args: anytype) @TypeOf(err) {
    diagnostic.message = gpa.print(format, args) catch "";
    return err;
}

/// Says what a failure that has said nothing yet was about: one of the file system's, which
/// names no file.
pub fn explain(gpa: Allocator, diagnostic: *Diagnostic, comptime format: []const u8, args: anytype) void {
    if (diagnostic.message.len == 0) diagnostic.message = gpa.print(format, args) catch "";
}

/// What one change writes: its file's text and permissions; no text for a deletion.
const Result = struct { text: []const u8, permissions: Io.File.Permissions };

/// Applies the changes of the patch `name` to the tree in `dir`. Every change reads the tree
/// as it was before the patch, as git writes them: a copy is of its source's text before the
/// patch, whichever of the two comes first. The files changed, moved and deleted then go, with
/// the directories that moving and deleting leaves empty, and each result is written as a new
/// file, so neither the permissions of an old one nor a directory it was in ever stops it.
fn applyPatch(io: Io, gpa: Allocator, dir: Io.Dir, name: []const u8, changes: []const series.Change, diagnostic: *Diagnostic) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const results = try arena.alloc(Result, changes.len);
    for (changes, results) |change, *result| result.* = try resultOf(io, gpa, arena, dir, name, change, diagnostic);
    for (changes) |change| switch (change.kind) {
        .modify, .delete, .rename => {
            const from = change.from.?; // safe: `read` gives these a name to read
            errdefer explain(gpa, diagnostic, "{s}: {s} cannot be taken out of the tree", .{ name, from.bytes });
            const path = try native(arena, from);
            try dir.deleteFile(io, path);
            if (change.kind != .modify) try deleteEmptyParents(io, dir, path);
        },
        .create, .copy => {},
    };
    for (changes, results) |change, result| {
        const to = change.to orelse continue;
        errdefer explain(gpa, diagnostic, "{s}: {s} cannot be written", .{ name, to.bytes });
        const path = try native(arena, to);
        if (std.Io.Dir.path.dirname(path)) |parent| dir.createDirPath(io, parent) catch |err| switch (err) {
            // A link to a directory is none here, as it is none to git.
            error.NotDir => return refuse(gpa, diagnostic, error.FileExists, "{s}: a directory of {s} is a file or a link in the tree", .{ name, to.bytes }),
            else => |e| return e,
        };
        dir.writeFile(io, .{ .sub_path = path, .data = result.text, .flags = .{ .exclusive = true, .permissions = result.permissions } }) catch |err| switch (err) {
            // Windows says of a directory by that name that it is one.
            error.PathAlreadyExists, error.IsDir => return refuse(gpa, diagnostic, error.FileExists, "{s}: {s} is in the tree already, and the patch makes it", .{ name, to.bytes }),
            else => |e| return e,
        };
    }
}

/// Deletes the directories `path` is in that hold nothing more, the innermost first, as git
/// does: a tree of its is of files. A link to a directory is an entry of its own, and stays.
fn deleteEmptyParents(io: Io, dir: Io.Dir, path: []const u8) (Io.Dir.StatFileError || Io.Dir.DeleteDirError)!void {
    var inner = path;
    while (std.Io.Dir.path.dirname(inner)) |parent| : (inner = parent) {
        if ((try dir.statFile(io, parent, .{ .follow_symlinks = false })).kind != .directory) return;
        dir.deleteDir(io, parent) catch |err| switch (err) {
            error.DirNotEmpty => return,
            else => |e| return e,
        };
    }
}

/// What `change` writes, from the tree in `dir`, which it leaves as it is. The result is
/// `arena`'s.
fn resultOf(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, name: []const u8, change: series.Change, diagnostic: *Diagnostic) Error!Result {
    var permissions: Io.File.Permissions = if (change.executable) .executable_file else .default_file;
    var base: []const u8 = "";
    defer gpa.free(base);
    if (change.from) |from| {
        errdefer explain(gpa, diagnostic, "{s}: {s} cannot be read in the tree", .{ name, from.bytes });
        const path = try native(arena, from);
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            // Some systems say so of a path through a file.
            error.FileNotFound, error.NotDir => return refuse(gpa, diagnostic, error.MissingFile, "{s}: {s} is not in the tree", .{ name, from.bytes }),
            else => |e| return e,
        };
        if (stat.kind != .file) return refuse(gpa, diagnostic, error.UnsupportedEntry, "{s}: {s} is a {t} in the tree: only files are changed", .{ name, from.bytes, stat.kind });
        base = try input.file(io, gpa, dir, path, file_bytes);
        permissions = stat.permissions;
    }
    var applying: Applying = .{ .arena = arena, .base = .{ .text = base } };
    try applying.out.ensureTotalCapacity(arena, base.len);
    for (change.file.hunks, 1..) |hunk, number| {
        const why = try applying.place(hunk, change.file.hunks.len == 1) orelse continue;
        return refuse(gpa, diagnostic, error.HunkFailed, "{s}: {s}: hunk {d} `@@ -{d},{d} +{d},{d} @@` does not apply at line {d}: {s}", .{ name, change.path(), number, hunk.old_start, hunk.old_len, hunk.new_start, hunk.new_len, hunk.old_start, why });
    }
    try applying.out.appendSlice(arena, applying.base.text);
    const text = applying.out.items;
    if (change.kind == .delete and text.len != 0) return refuse(gpa, diagnostic, error.DeletionLeavesContent, "{s}: deletes {s} but leaves {d} bytes of it", .{ name, change.path(), text.len });
    return .{ .text = text, .permissions = permissions };
}

/// What is left of a text, read a line at a time.
const Lines = struct {
    text: []const u8,
    /// The next line's number, from 1.
    number: u64 = 1,

    /// The next line, its newline with it, or null at the text's end.
    fn next(lines: *Lines) ?[]const u8 {
        if (lines.text.len == 0) return null;
        const end = if (std.mem.findScalar(u8, lines.text, '\n')) |newline| newline + 1 else lines.text.len;
        const line = lines.text[0..end];
        lines.text = lines.text[end..];
        lines.number += 1;
        return line;
    }
};

/// One file's hunks being applied: what is left of the base, and what is written of the result.
const Applying = struct {
    arena: Allocator,
    base: Lines,
    out: std.ArrayList(u8) = .empty,

    /// Writes the base up to `hunk` and the hunk's own lines, or says why it does not apply
    /// at the line it names. `only` says the file has no other hunk.
    fn place(a: *Applying, hunk: parallax.patch.Hunk, only: bool) Allocator.Error!?[]const u8 {
        if (hunk.old_start == 0) {
            if (hunk.old_len != 0) return "a file's lines count from 1";
            if (a.base.number != 1 or a.base.text.len != 0) return "the patch expects the file to be empty";
        }
        // An empty range names the line before it.
        const first = @as(u64, hunk.old_start) + @intFromBool(hunk.old_len == 0);
        if (first < a.base.number) return "a hunk before it goes past that line";
        while (a.base.number < first) {
            const line = a.base.next() orelse return try a.arena.print("the file ends after line {d}", .{a.base.number - 1});
            try a.out.appendSlice(a.arena, line);
        }
        var leading: usize = 0;
        var trailing: usize = 0;
        var changed = false;
        for (hunk.lines) |line| {
            if (line.kind != .added) {
                const number = a.base.number;
                const found = a.base.next() orelse return try a.arena.print("the file ends before line {d}, which the patch expects as `{f}`", .{ number, std.zig.fmtString(chomp(line.text)) });
                if (!std.mem.eql(u8, found, line.text)) return try differs(a.arena, number, found, line.text);
            }
            if (line.kind == .context) {
                trailing += 1;
                if (!changed) leading += 1;
            } else {
                trailing = 0;
                changed = true;
            }
            if (line.kind == .removed) continue;
            if (a.unfinished()) return "it writes a line after one with no newline at its end";
            try a.out.appendSlice(a.arena, line.text);
        }
        if (a.base.text.len == 0) return null;
        // git ends a hunk with fewer lines of context than it began with only at a file's end,
        // or at a function's, where some are left; with none left, it is the file's. One with no
        // context at either end that begins with the file's first line and is its only one
        // replaces the file. Anywhere else such a hunk was written with no context to give
        // (`-U0`), and says nothing of where the file ends.
        const replaces = only and hunk.old_start == 1 and hunk.old_len != 0;
        if (trailing == 0 and (leading != 0 or replaces)) return try a.arena.print("the patch expects the file to end after line {d}", .{a.base.number - 1});
        if (a.unfinished()) return "it writes a line with no newline at its end, and the file goes on";
        return null;
    }

    fn unfinished(a: *const Applying) bool {
        const written = a.out.items;
        return written.len != 0 and written[written.len - 1] != '\n';
    }
};

/// How the file's line `found` differs from the context or removed line `expected`.
fn differs(arena: Allocator, number: u64, found: []const u8, expected: []const u8) Allocator.Error![]const u8 {
    const holds = chomp(found);
    const wants = chomp(expected);
    if (std.mem.eql(u8, holds, wants)) {
        const with: [2][]const u8 = if (holds.len != found.len) .{ "a", "none" } else .{ "no", "one" };
        return arena.print("line {d} is `{f}` with {s} newline at its end, the patch expects {s}", .{ number, std.zig.fmtString(holds), with[0], with[1] });
    }
    const endings = std.mem.eql(u8, std.mem.trimEnd(u8, holds, "\r"), std.mem.trimEnd(u8, wants, "\r"));
    return arena.print("line {d} is `{f}`, the patch expects `{f}`{s}", .{ number, std.zig.fmtString(holds), std.zig.fmtString(wants), if (endings) " (their line endings differ: keep the patch as git wrote it, `*.patch -text` in .gitattributes)" else "" });
}

/// `line` without its newline.
fn chomp(line: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, line, "\n") orelse line;
}

/// A patch's `/`-separated path as this host spells it.
fn native(gpa: Allocator, path: series.Path) Allocator.Error![]const u8 {
    return std.mem.replaceOwned(u8, gpa, path.bytes, "/", std.Io.Dir.path.sep_str);
}

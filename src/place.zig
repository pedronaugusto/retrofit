//! The output folder, brought to the patched tree while others may read it or write it.
//!
//! Zig's cache locks the folder a step writes, and a step equal to it waits and runs no more.
//! Under `--fuzz` it does neither: a package that is a dependency more than once, with other
//! options, has its patches applied by several programs into one folder at the same time,
//! beside the compiles that read it, and an earlier build may have left another tree there. So
//! the folder is never emptied: the tree is made whole in a folder of the program's own, and
//! each file that differs is put in place by a rename. A reader finds every file whole, and one
//! that is right already is not touched.

const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const tree = @import("tree.zig");
const input = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = tree.Error || input.SameError || Io.Dir.CreateDirPathOpenError || Io.Dir.RenamePreserveError;

/// Makes the folder at `out_path` in `dir` the tree of `upstream` with `patches` applied, each
/// a path to a patch, in the order given. A tree that cannot be made leaves the folder as it was.
pub fn at(io: Io, gpa: Allocator, dir: Io.Dir, upstream: Io.Dir, out_path: []const u8, patches: []const []const u8, diagnostic: *tree.Diagnostic) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: [8]u8 = undefined;
    io.random(&random);
    // Beside the output, so a rename reaches it. A program that is killed leaves it there, in
    // the folder Zig's cache keeps for this step's output, where nothing reads it.
    const own_path = try arena.print("{s}.{s}", .{ std.mem.trimEnd(u8, out_path, "/" ++ Io.Dir.path.sep_str), &std.fmt.bytesToHex(random, .lower) });
    defer dir.deleteTree(io, own_path) catch |err| std.log.warn("{s} is left behind, where nothing reads it: {t}", .{ own_path, err });
    var own = try folder(io, gpa, dir, own_path, out_path, diagnostic);
    defer own.close(io);
    try tree.make(io, gpa, upstream, own, patches, diagnostic);

    var out = try folder(io, gpa, dir, out_path, out_path, diagnostic);
    defer out.close(io);
    try clear(io, gpa, arena, own, out, diagnostic);
    const made = list(io, arena, own) catch |err| return tree.refuse(gpa, diagnostic, err, "the patched tree {s} cannot be listed", .{out_path});
    for (made) |entry| {
        errdefer tree.explain(gpa, diagnostic, "{s} cannot be put in the patched tree", .{entry.path});
        if (entry.kind == .directory) {
            try out.createDirPath(io, entry.path);
            try tree.permit(io, out, entry.path, true);
        } else try put(io, own, out, entry);
    }
}

/// The folder at `path`, made if it is not there; `named` is what a failure calls it.
fn folder(io: Io, gpa: Allocator, dir: Io.Dir, path: []const u8, named: []const u8, diagnostic: *tree.Diagnostic) Error!Io.Dir {
    return dir.createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } }) catch |err|
        tree.refuse(gpa, diagnostic, err, "the patched tree {s} cannot be made", .{named});
}

const Entry = struct { path: []const u8, kind: Io.File.Kind };

/// Every entry of `dir`, a directory right before all it holds. What another program takes away
/// meanwhile is left out.
fn list(io: Io, arena: Allocator, dir: Io.Dir) Error![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var ahead: std.ArrayList(Entry) = .empty;
    try ahead.append(arena, .{ .path = "", .kind = .directory });
    while (ahead.pop()) |entry| {
        const top = entry.path.len == 0;
        if (!top) try entries.append(arena, entry);
        if (entry.kind != .directory) continue;
        var held = try Held.open(io, arena, dir, if (top) "." else entry.path) orelse continue;
        held.dir.deinit(io);
        for (held.entries) |found| try ahead.append(arena, .{
            .path = if (top) found.path else try Io.Dir.path.join(arena, &.{ entry.path, found.path }),
            .kind = found.kind,
        });
    }
    return entries.items;
}

/// A directory, open, and its entries, each named as it is there.
const Held = struct {
    dir: aegis.own.Dir,
    entries: []const Entry,

    /// The directory at `path` in `dir`, or null where none stands by now.
    fn open(io: Io, arena: Allocator, dir: Io.Dir, path: []const u8) Error!?Held {
        var patience: Patience = .{};
        while (true) return now(io, arena, dir, path) catch |err| {
            if (!unnamed(err) or !try patience.lasts(io)) return err;
            _ = try look(io, dir, path);
            continue;
        };
    }

    fn now(io: Io, arena: Allocator, dir: Io.Dir, path: []const u8) Error!?Held {
        const opened = dir.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (noFollow(io, dir, path, err)) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
            else => |e| return e,
        };
        errdefer opened.close(io);
        var entries: std.ArrayList(Entry) = .empty;
        var names = opened.iterateAssumeFirstIteration();
        while (try names.next(io)) |found| {
            // Some file systems list an entry without its kind.
            const kind = if (found.kind == .unknown) try kindOf(io, opened, found.name) orelse continue else found.kind;
            try entries.append(arena, .{ .path = try arena.dupe(u8, found.name), .kind = kind });
        }
        return .{ .dir = .init(opened), .entries = entries.items };
    }
};

/// Whether `err` may be the system refusing what another program is deleting, or has just
/// deleted. Windows refuses by DELETE_PENDING where it is opened, and by FILE_DELETED where it
/// was open already. macOS now and then refuses to read an open directory that was deleted, by
/// ENOENT, and else says that it is empty. std leaves all three `error.Unexpected`; ENOENT from
/// Linux or a BSD is the end of the directory to it.
fn unnamed(err: Error) bool {
    return (builtin.target.os.tag == .windows or builtin.target.os.tag.isDarwin()) and err == error.Unexpected;
}

/// For how long a name is asked for again, from its first refusal on: as long as std itself
/// waits for one that is being deleted. How often it was refused says nothing: each refusal may
/// be of another deletion, of what stood there first or of what was put there since. What is
/// refused for all that time is so for another reason.
const Patience = struct {
    const Instant = aegis.units.Instant(.awake, .nanosecond, i96);
    const Duration = aegis.units.Duration(.nanosecond, i96);
    const long: Duration = .literal("4s");

    ends: ?Instant = null,
    pause: Duration = .literal("1ms"),

    /// Whether to ask again, after a pause for the other program: each twice the one before.
    fn lasts(patience: *Patience, io: Io) Io.Cancelable!bool {
        const now: Instant = .fromTimestamp(Io.Clock.awake.now(io), .exact);
        const ends = patience.ends orelse now.saturatingAdd(long);
        patience.ends = ends;
        if (now.compare(ends) != .lt) return false;
        try io.sleep(patience.pause.toIoDuration(), .awake);
        patience.pause = patience.pause.saturatingAdd(patience.pause);
        return true;
    }
};

/// The kind of what stands at `path` in `dir`, or null for nothing.
fn kindOf(io: Io, dir: Io.Dir, path: []const u8) Io.Dir.StatFileError!?Io.File.Kind {
    return if (try look(io, dir, path)) |there| there.kind else null;
}

/// What stands at `path` in `dir`, or null for nothing. On Windows a name that is being deleted
/// is there until that is done. std asks for it again and again, for four seconds in all, and
/// then returns `error.FileBusy`; a program that deletes a name is done long before. Where this
/// one holds a directory on the way to the name open, that may be what the deleting waits for:
/// a look that may have to wait begins at the output folder, with nothing in it open.
fn look(io: Io, dir: Io.Dir, path: []const u8) Io.Dir.StatFileError!?Io.File.Stat {
    var patience: Patience = .{};
    while (true) return standing(io, dir, path) catch |err| {
        // Opened, and deleted before it was asked about: the name is asked for anew.
        if (!unnamed(err) or !try patience.lasts(io)) return err;
        continue;
    };
}

fn standing(io: Io, dir: Io.Dir, path: []const u8) Io.Dir.StatFileError!?Io.File.Stat {
    return dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    };
}

/// Takes away what `out` holds of another tree: each entry the tree in `own` has not, and each
/// directory where the tree has a file, or file where it has a directory. Another program that
/// makes the same tree may have been here first, so each is taken away only as the kind it was
/// seen as: what stands there by now may be the tree's.
fn clear(io: Io, gpa: Allocator, arena: Allocator, own: Io.Dir, out: Io.Dir, diagnostic: *tree.Diagnostic) Error!void {
    const held = list(io, arena, out) catch |err| return tree.refuse(gpa, diagnostic, err, "what the patched tree holds from another build cannot be listed", .{});
    // The directory taken away last, with all it held.
    var gone: ?[]const u8 = null;
    for (held) |entry| {
        if (gone) |above| if (isIn(entry.path, above)) continue;
        errdefer tree.explain(gpa, diagnostic, "{s}, from another build, cannot be taken out of the patched tree", .{entry.path});
        // Asked of the file system, which may hold two spellings of a name for one.
        const wanted = try kindOf(io, own, entry.path);
        if (wanted) |kind| if ((kind == .directory) == (entry.kind == .directory)) {
            // Windows puts nothing in the place of a link that leads to a directory.
            if (builtin.target.os.tag != .windows or entry.kind != .sym_link) continue;
            if (try compare(io, own, out, .{ .path = entry.path, .kind = kind }) != .other) continue;
        };
        try delete(io, arena, out, entry);
        if (entry.kind == .directory) gone = entry.path;
        // The tree's own goes there next. On Windows the name may still be another program's to
        // delete, and nothing can be put there until it has: `look` waits.
        if (builtin.target.os.tag == .windows and wanted != null) _ = try look(io, out, entry.path);
    }
}

/// Whether `path` is of an entry in the directory at `above`.
fn isIn(path: []const u8, above: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, path, above) orelse return false;
    return rest.len != 0 and Io.Dir.path.isSep(rest[0]);
}

/// What a deletion was refused at: an entry of `out`, and the names in it, which on Windows
/// count as long as another program is deleting them.
const Refused = struct {
    path: []const u8 = "",
    below: []const Entry = &.{},
};

/// Deletes `entry` of `out`, a directory with all it holds, and nothing that is of the other
/// kind by now. Where the system refused what another program is deleting, it is asked again; on
/// Windows that is waited for first. There a directory that is not empty is waited for by every
/// name it held, so nothing that was being deleted is left to refuse it. An entry has the time
/// `Patience` gives from its own first refusal on.
pub fn delete(io: Io, arena: Allocator, out: Io.Dir, entry: Entry) Error!void {
    var patience: Patience = .{};
    var last: []const u8 = "";
    while (true) {
        var refused: Refused = .{};
        deleteIn(io, arena, out, out, entry, entry.path, &refused) catch |err| {
            if (!unnamed(err) and (builtin.target.os.tag != .windows or err != error.DirNotEmpty)) return err;
            if (!std.mem.eql(u8, last, refused.path)) patience = .{};
            last = refused.path;
            if (!try patience.lasts(io)) return err;
            for (refused.below) |below| _ = try look(io, out, try Io.Dir.path.join(arena, &.{ refused.path, below.path }));
            _ = try look(io, out, refused.path);
            continue;
        };
        return;
    }
}

/// Deletes `entry` of `dir`, which is at `path` in `out`. What a directory holds goes through
/// its own handle, so none of it is ever deleted by a path that may lead elsewhere by now.
fn deleteIn(io: Io, arena: Allocator, out: Io.Dir, dir: Io.Dir, entry: Entry, path: []const u8, refused: *Refused) Error!void {
    var below: []const Entry = &.{};
    // The innermost is the one that was refused.
    errdefer if (refused.path.len == 0) {
        refused.* = .{ .path = path, .below = below };
    };
    if (entry.kind != .directory) return dir.deleteFile(io, entry.path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        // Windows deletes a link that leads to a directory as one. A file system with links frees
        // a deleted name at once, so this look does not wait for the directories open here.
        error.IsDir => if (builtin.target.os.tag == .windows and try kindOf(io, out, path) == .sym_link) try deleteDir(io, dir, entry.path),
        else => |e| return e,
    };
    {
        var held = try Held.now(io, arena, dir, entry.path) orelse return;
        defer held.dir.deinit(io);
        for (held.entries) |found| try deleteIn(io, arena, out, held.dir.borrow().*, found, try Io.Dir.path.join(arena, &.{ path, found.path }), refused);
        below = held.entries;
    }
    try deleteDir(io, dir, entry.path);
}

/// Deletes the directory at `path` in `dir`, which holds nothing, if one stands there.
fn deleteDir(io: Io, dir: Io.Dir, path: []const u8) Io.Dir.DeleteDirError!void {
    return dir.deleteDir(io, path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => |e| return e,
    };
}

/// `err`, from an open of `path` in `dir` that follows no link, as `error.SymLinkLoop` where it
/// is the open refusing one. Linux and macOS refuse with ELOOP, which std names so; FreeBSD
/// refuses with EMLINK and NetBSD with EFTYPE, which std leaves `error.Unexpected`: there the
/// name is looked at, and a link alone turns the error.
fn noFollow(io: Io, dir: Io.Dir, path: []const u8, err: Io.Dir.OpenError) Io.Dir.OpenError {
    switch (builtin.target.os.tag) {
        .freebsd, .netbsd => {},
        else => return err,
    }
    return if (err == error.Unexpected) ofLink(dir.statFile(io, path, .{ .follow_symlinks = false }), err) else err;
}

/// `err`, an open's, by what a look at the name it was asked for said. A cancel that lands on
/// the look is told as one, as a task is told of it once.
fn ofLink(looked: Io.Dir.StatFileError!Io.File.Stat, err: Io.Dir.OpenError) Io.Dir.OpenError {
    const stat = looked catch |failed| return if (failed == error.Canceled) error.Canceled else err;
    return if (stat.kind == .sym_link) error.SymLinkLoop else err;
}

test ofLink {
    const dir = try Io.Dir.cwd().statFile(std.testing.io, ".", .{});
    var link = dir;
    link.kind = .sym_link;
    try std.testing.expectEqual(error.SymLinkLoop, ofLink(link, error.Unexpected));
    try std.testing.expectEqual(error.Unexpected, ofLink(dir, error.Unexpected));
    try std.testing.expectEqual(error.Unexpected, ofLink(error.FileNotFound, error.Unexpected));
    try std.testing.expectEqual(error.Canceled, ofLink(error.Canceled, error.Unexpected));
}

/// Moves the file or link `entry` from `own` to its place in `out`, unless its equal is there.
fn put(io: Io, own: Io.Dir, out: Io.Dir, entry: Entry) Error!void {
    switch (try compare(io, own, out, entry)) {
        .equal => return,
        .other => {},
        .none => {
            // Another program may put its equal there first, and a compile may have begun to
            // read that one: it stays.
            if (own.renamePreserve(entry.path, out, entry.path, io)) |_| return else |err| switch (err) {
                error.PathAlreadyExists => if (try compare(io, own, out, entry) == .equal) return,
                error.OperationUnsupported => {}, // the file system has no such rename
                else => |e| return e,
            }
        },
    }
    try own.rename(entry.path, out, entry.path, io);
}

/// What stands in `out` for the file or link `entry` of `own`.
fn compare(io: Io, own: Io.Dir, out: Io.Dir, entry: Entry) Error!enum { none, equal, other } {
    const there = try look(io, out, entry.path) orelse return .none;
    if (there.kind != entry.kind) return .other;
    if (entry.kind == .sym_link) {
        var buffers: [2][Io.Dir.max_path_bytes]u8 = undefined;
        const target = try input.link(io, own, entry.path, &buffers[0]);
        return if (std.mem.eql(u8, target, try input.link(io, out, entry.path, &buffers[1]))) .equal else .other;
    }
    const here = try own.statFile(io, entry.path, .{ .follow_symlinks = false });
    if (here.size != there.size or !samePermissions(here.permissions, there.permissions)) return .other;
    return if (try input.same(io, own, out, entry.path)) .equal else .other;
}

/// Windows keeps more than permissions in them, some of it set by whoever reads the file.
fn samePermissions(a: Io.File.Permissions, b: Io.File.Permissions) bool {
    if (builtin.target.os.tag != .windows) return a == b;
    return a.toAttributes().READONLY == b.toAttributes().READONLY;
}

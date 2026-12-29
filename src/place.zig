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

/// Every entry of `dir`, a directory before what it holds. What another program takes away
/// meanwhile is left out.
fn list(io: Io, arena: Allocator, dir: Io.Dir) Error![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |found| {
        var entry = found;
        // Some file systems list an entry without its kind.
        if (entry.kind == .unknown) entry.kind = try kindOf(io, entry.dir, entry.basename) orelse continue;
        try entries.append(arena, .{ .path = try arena.dupe(u8, entry.path), .kind = entry.kind });
        walker.enter(io, entry) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => |e| return e,
        };
    }
    return entries.items;
}

/// What stands at `path` in `dir`, or null for nothing.
fn kindOf(io: Io, dir: Io.Dir, path: []const u8) Io.Dir.StatFileError!?Io.File.Kind {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    };
    return stat.kind;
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
        const wanted = try kindOf(io, own, entry.path) orelse {
            try out.deleteTree(io, entry.path);
            gone = entry.path;
            continue;
        };
        if ((wanted == .directory) == (entry.kind == .directory)) continue;
        if (entry.kind == .directory) {
            try deleteDirectory(io, arena, out, entry.path);
            gone = entry.path;
        } else out.deleteFile(io, entry.path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => {},
            else => |e| return e,
        };
    }
}

/// Whether `path` is of an entry in the directory at `above`.
fn isIn(path: []const u8, above: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, path, above) orelse return false;
    return rest.len != 0 and Io.Dir.path.isSep(rest[0]);
}

/// Deletes the directory at `path` with all it holds, and nothing that is no directory. What it
/// holds goes through the directory's own handle, so none of it is ever looked for by a path
/// that may lead elsewhere by now.
fn deleteDirectory(io: Io, arena: Allocator, out: Io.Dir, path: []const u8) Error!void {
    var names: std.ArrayList([]const u8) = .empty;
    {
        var old = out.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (noFollow(io, out, path, err)) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
            else => |e| return e,
        };
        defer old.close(io);
        var entries = old.iterate();
        while (try entries.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
        for (names.items) |name| try old.deleteTree(io, name);
    }
    out.deleteDir(io, path) catch |err| switch (err) {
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
    const there = out.statFile(io, entry.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => |e| return e,
    };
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

//! `twins <zig> <project> <out>`: the project, which has one package several times over, built
//! under `--fuzz` twice over one cache. Zig then runs every patch step, those with one output
//! folder at the same time. Each part must build and find its own series applied, and the
//! second build must leave every file of the patched trees as the first one put it there: a
//! file written again is one a compile beside it can find gone or cut short.

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    try Io.Dir.cwd().deleteTree(io, args[3]);
    const cache = try Io.Dir.path.join(arena, &.{ args[3], "cache" });
    const argv = [_][]const u8{ args[1], "build", "run", "--fuzz=100", "--cache-dir", cache, "--prefix", try Io.Dir.path.join(arena, &.{ args[3], "prefix" }) };
    var before: []const File = &.{};
    for (0..2) |build| {
        const result = try std.process.run(arena, io, .{ .argv = &argv, .cwd = .{ .path = args[2] } });
        if (!result.term.success()) {
            std.debug.print("build {d} failed:\n{s}\n", .{ build + 1, result.stderr });
            return error.BuildFailed;
        }
        const now = try patched(io, arena, cache);
        // One tree for each series, of the upstream's one file.
        if (now.len != 2) {
            for (now) |file| std.debug.print("{s}\n", .{file.path});
            return error.NotOneTreeForEachSeries;
        }
        if (build != 0) for (before, now) |old, new| {
            if (std.mem.eql(u8, old.path, new.path) and old.inode == new.inode and old.mtime.nanoseconds == new.mtime.nanoseconds) continue;
            std.debug.print("{s} was written again\n", .{new.path});
            return error.WrittenAgain;
        };
        before = now;
    }
}

const File = struct { path: []const u8, inode: Io.File.INode, mtime: Io.Timestamp };

/// The files of every patched tree in `cache`, by their paths' order.
fn patched(io: Io, arena: std.mem.Allocator, cache: []const u8) ![]const File {
    var files: std.ArrayList(File) = .empty;
    const outputs = try Io.Dir.path.join(arena, &.{ cache, "o" });
    var dir = try Io.Dir.cwd().openDir(io, outputs, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        var steps = std.mem.tokenizeScalar(u8, entry.path, Io.Dir.path.sep);
        _ = steps.next();
        // The program's own folder, `patched.<random>`, is gone with it.
        if (!std.mem.startsWith(u8, steps.next() orelse continue, "patched")) continue;
        const stat = try entry.dir.statFile(io, entry.basename, .{});
        try files.append(arena, .{ .path = try arena.dupe(u8, entry.path), .inode = stat.inode, .mtime = stat.mtime });
    }
    std.mem.sort(File, files.items, {}, struct {
        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);
    return files.items;
}

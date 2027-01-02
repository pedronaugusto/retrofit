//! `edit <zig> <greet> <out>`: the README's example copied into `out`, a patch of its series laid
//! out by its `edit` step, changed there, and taken back by its `renew` step, as its maintainer
//! does; then a new patch made over it. The program built after each says what the series does.

const std = @import("std");
const Io = std.Io;

const Greet = struct {
    io: Io,
    arena: std.mem.Allocator,
    zig: []const u8,
    dir: Io.Dir,

    /// Runs `zig build` with `args`, which must succeed and say `text`, or fail and say it.
    fn build(g: Greet, args: []const []const u8, succeeds: bool, text: []const u8) !void {
        const argv = try std.mem.concat(g.arena, []const u8, &.{ &.{ g.zig, "build", "--cache-dir", "cache", "--prefix", "prefix" }, args });
        const result = try std.process.run(g.arena, g.io, .{ .argv = argv, .cwd = .{ .dir = g.dir } });
        const said = if (succeeds) result.stdout else result.stderr;
        if (result.term.success() == succeeds and std.mem.find(u8, said, text) != null) return;
        std.debug.print("`zig build {s}` did not say `{s}`:\n{s}\n{s}\n", .{ args[0], text, result.stdout, result.stderr });
        return error.NotAsPromised;
    }

    /// What `zig build` with `args` says of its steps, whether or not it succeeds.
    fn summary(g: Greet, args: []const []const u8) ![]const u8 {
        const argv = try std.mem.concat(g.arena, []const u8, &.{ &.{ g.zig, "build", "--cache-dir", "cache", "--prefix", "prefix", "--summary", "all" }, args });
        return (try std.process.run(g.arena, g.io, .{ .argv = argv, .cwd = .{ .dir = g.dir } })).stderr;
    }

    fn change(g: Greet, path: []const u8, from: []const u8, to: []const u8) !void {
        const text = try g.dir.readFileAlloc(g.io, path, g.arena, .limited(1 << 16));
        if (std.mem.find(u8, text, from) == null) return error.NotLaidOut;
        try g.dir.writeFile(g.io, .{ .sub_path = path, .data = try std.mem.replaceOwned(u8, g.arena, text, from, to) });
    }
};

/// Whether the step that makes the patched tree was cached, or null where `summary` has none.
fn wasCached(summary: []const u8) ?bool {
    var lines = std.mem.splitScalar(u8, summary, '\n');
    while (lines.next()) |line| if (std.mem.find(u8, line, "run exe retrofit") != null) return std.mem.find(u8, line, "cached") != null;
    return null;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = Io.Dir.cwd();
    var source = try cwd.openDir(io, args[2], .{});
    defer source.close(io);
    try cwd.deleteTree(io, args[3]);
    var dir = try cwd.createDirPathOpen(io, args[3], .{});
    defer dir.close(io);
    for ([_][]const u8{ "build.zig", "upstream/greet.c", "patches/greet/0001-spell-world.patch" }) |path|
        try source.copyFile(path, dir, path, io, .{ .make_path = true });
    // The manifest names retrofit by its path from the example, which has moved.
    const package = try Io.Dir.path.resolveAlloc(arena, &.{ args[2], "../.." });
    const here = try Io.Dir.path.relativeAlloc(arena, try std.process.currentPathAlloc(io, arena), init.environ_map, args[3], package);
    std.mem.replaceScalar(u8, here, '\\', '/');
    const manifest = try source.readFileAlloc(io, "build.zig.zon", arena, .limited(1 << 16));
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.mem.replaceOwned(u8, arena, manifest, "\"../..\"", try arena.print("\"{s}\"", .{here})) });
    const greet: Greet = .{ .io = io, .arena = arena, .zig = args[1], .dir = dir };

    // A build that asks for neither step compiles nothing of theirs, and the tree is made once.
    const first = try greet.summary(&.{"run"});
    const second = try greet.summary(&.{"run"});
    const asked = try greet.summary(&.{"edit"});
    errdefer std.debug.print("{s}\n{s}\n{s}\n", .{ first, second, asked });
    if (std.mem.find(u8, first, "retrofit-edit") != null or std.mem.find(u8, asked, "retrofit-edit") == null) return error.CompiledUnasked;
    if (wasCached(first) orelse true or !(wasCached(second) orelse false)) return error.NotMadeOnce;

    try greet.build(&.{"edit"}, false, "every patch applies: name the one to edit");
    try greet.build(&.{ "edit", "--", "0001-spell-world.patch" }, true, "0001-spell-world.patch is laid out in ");
    try greet.change("edit/greet/tree/greet.c", "hello, world", "hello, whole world");
    try greet.build(&.{ "edit", "--", "0002-more.patch" }, false, "holds changes to 0001-spell-world.patch that no patch has");
    try greet.build(&.{"renew"}, true, "0001-spell-world.patch is written: 1 file changed");
    try greet.build(&.{"run"}, true, "hello, whole world");
    try greet.build(&.{ "edit", "--", "0002-more.patch" }, true, "0002-more.patch is laid out in ");
    try greet.change("edit/greet/tree/greet.c", "hello, whole world", "hello again");
    try greet.build(&.{"renew"}, true, "0002-more.patch is written: 1 file changed");
    try greet.build(&.{"run"}, true, "hello again");
}

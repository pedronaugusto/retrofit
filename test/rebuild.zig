//! `rebuild <zig> <consumer> <out>`: the consumer copied into `out` and built again and
//! again over one cache, a file of it changed between the builds. Each build must see
//! the change: what it reads as it is configured and what its patches apply to are both
//! declared to Zig's cache.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const Consumer = struct {
    io: Io,
    arena: std.mem.Allocator,
    zig: []const u8,
    dir: Io.Dir,

    fn write(c: Consumer, path: []const u8, data: []const u8) !void {
        try c.dir.writeFile(c.io, .{ .sub_path = path, .data = data });
    }

    /// Builds and runs the consumer, which must succeed, or fail saying `refusal`.
    fn build(c: Consumer, refusal: ?[]const u8) !void {
        const result = try std.process.run(c.arena, c.io, .{
            .argv = &.{ c.zig, "build", "run", "--cache-dir", "cache", "--prefix", "prefix" },
            .cwd = .{ .dir = c.dir },
        });
        const text = refusal orelse {
            if (result.term.success()) return;
            std.debug.print("the build failed:\n{s}\n", .{result.stderr});
            return error.BuildFailed;
        };
        if (!result.term.success() and std.mem.find(u8, result.stderr, text) != null) return;
        std.debug.print("the build did not fail with `{s}`:\n{s}\n", .{ text, result.stderr });
        return error.ChangeNotSeen;
    }
};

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
    for ([_][]const u8{ "build.zig", "main.zig", "upstream/lib.c", "patches/0001-return-two.patch", "patches/0002-add-g.patch" }) |path|
        try source.copyFile(path, dir, path, io, .{ .make_path = true });
    // The manifest names retrofit by its path from the consumer, which has moved.
    const package = try Io.Dir.path.resolveAlloc(arena, &.{ args[2], "../.." });
    const here = try Io.Dir.path.relativeAlloc(arena, try std.process.currentPathAlloc(io, arena), init.environ_map, args[3], package);
    std.mem.replaceScalar(u8, here, '\\', '/');
    const manifest = try source.readFileAlloc(io, "build.zig.zon", arena, .limited(1 << 16));
    const consumer: Consumer = .{ .io = io, .arena = arena, .zig = args[1], .dir = dir };
    try consumer.write("build.zig.zon", try std.mem.replaceOwned(u8, arena, manifest, "\"../..\"", try arena.print("\"{s}\"", .{here})));

    try consumer.build(null);
    // A file added to the patches directory, and one removed.
    try consumer.write("patches/notes.txt", "why\n");
    try consumer.build("retrofit: notes.txt in the patches directory is no .patch");
    try dir.deleteFile(io, "patches/notes.txt");
    try consumer.write("patches/0003-add-h.patch", "diff --git a/h.h b/h.h\nnew file mode 100644\n--- /dev/null\n+++ b/h.h\n@@ -0,0 +1 @@\n+int h(void);\n");
    try consumer.build(null);
    // A link of the upstream made again with another target. Windows makes a link only for a
    // privileged user.
    if (builtin.target.os.tag != .windows) {
        try dir.symLink(io, "lib.c", "upstream/link.c", .{});
        try consumer.build(null);
        try dir.deleteFile(io, "upstream/link.c");
        try dir.symLink(io, "../../away.c", "upstream/link.c", .{});
        try consumer.build("retrofit: link.c in the upstream links to ../../away.c");
        try dir.deleteFile(io, "upstream/link.c");
    }
    // A file added to the upstream, and one edited in place.
    try consumer.write("upstream/h.h", "int h(void);\n");
    try consumer.build("retrofit: 0003-add-h.patch: h.h is in the tree already");
    try dir.deleteFile(io, "upstream/h.h");
    try consumer.write("upstream/lib.c", "int f(void) {\n    return 4;\n}\n");
    try consumer.build("line 2 is `    return 4;`, the patch expects `    return 1;`");
}

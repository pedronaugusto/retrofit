//! `retrofit <upstream> <out> <patch>...`: the program `patched` runs on the build's
//! host. It copies the upstream's tree into `out` and applies each patch, in the order
//! given, exactly; a patch that does not apply fails the build, naming the patch, the
//! file and the hunk.

const std = @import("std");
const tree = @import("tree.zig");
const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) {
        try Io.File.stderr().writeStreamingAll(io, "usage: retrofit <upstream> <out> <patch>...\n");
        return 2;
    }
    var diagnostic: tree.Diagnostic = .{};
    run(io, gpa, args[1], args[2], args[3..], &diagnostic) catch |err| {
        const message = if (diagnostic.message.len == 0) try gpa.print("error: retrofit: {t}\n", .{err}) else try gpa.print("error: retrofit: {s} ({t})\n", .{ diagnostic.message, err });
        try Io.File.stderr().writeStreamingAll(io, message);
        return 1;
    };
    return 0;
}

/// Makes the tree at `out_path`, in place of what is there, from the one at `upstream_path`.
fn run(io: Io, gpa: std.mem.Allocator, upstream_path: []const u8, out_path: []const u8, patches: []const []const u8, diagnostic: *tree.Diagnostic) tree.Error!void {
    const cwd = Io.Dir.cwd();
    var upstream = cwd.openDir(io, upstream_path, .{ .iterate = true }) catch |err| {
        diagnostic.message = try gpa.print("the upstream {s} cannot be opened", .{upstream_path});
        return err;
    };
    defer upstream.close(io);
    var out = open(io, cwd, out_path) catch |err| {
        diagnostic.message = try gpa.print("the patched tree {s} cannot be made", .{out_path});
        return err;
    };
    defer out.close(io);
    try tree.make(io, gpa, upstream, out, patches, diagnostic);
}

/// The directory at `path` in `dir`, new and empty.
fn open(io: Io, dir: Io.Dir, path: []const u8) (Io.Dir.DeleteTreeError || Io.Dir.CreateDirPathOpenError)!Io.Dir {
    try dir.deleteTree(io, path);
    return dir.createDirPathOpen(io, path, .{});
}

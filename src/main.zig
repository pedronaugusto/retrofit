//! `retrofit <upstream> <out> <patches> <name>...`: the program `patched` runs on the
//! build's host. It makes `out` the upstream's tree with each patch named, a file of the
//! directory `patches`, applied in the order given, exactly; a patch that does not apply
//! fails the build, naming the patch, the file and the hunk.

const std = @import("std");
const place = @import("place.zig");
const tree = @import("tree.zig");
const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 4) {
        try Io.File.stderr().writeStreamingAll(io, "usage: retrofit <upstream> <out> <patches> <name>...\n");
        return 2;
    }
    var diagnostic: tree.Diagnostic = .{};
    run(io, gpa, args[1], args[2], args[3], args[4..], &diagnostic) catch |err| {
        const message = if (diagnostic.message.len == 0) try gpa.print("error: retrofit: {t}\n", .{err}) else try gpa.print("error: retrofit: {s} ({t})\n", .{ diagnostic.message, err });
        try Io.File.stderr().writeStreamingAll(io, message);
        return 1;
    };
    return 0;
}

/// Makes the folder at `out_path` the tree at `upstream_path` with the patches `names`, in `patches_path`.
fn run(io: Io, gpa: std.mem.Allocator, upstream_path: []const u8, out_path: []const u8, patches_path: []const u8, names: []const []const u8, diagnostic: *tree.Diagnostic) place.Error!void {
    const cwd = Io.Dir.cwd();
    var upstream = cwd.openDir(io, upstream_path, .{ .iterate = true }) catch |err| {
        diagnostic.message = try gpa.print("the upstream {s} cannot be opened", .{upstream_path});
        return err;
    };
    defer upstream.close(io);
    const patches = try gpa.alloc([]const u8, names.len);
    for (names, patches) |name, *patch| patch.* = try Io.Dir.path.join(gpa, &.{ patches_path, name });
    try place.at(io, gpa, cwd, upstream, out_path, patches, diagnostic);
}

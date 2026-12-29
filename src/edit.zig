//! `retrofit-edit edit|renew <upstream> <patches> <folder> [<patch>]`: the program the steps of
//! `editing` run on the build's host. `edit` lays out the tree a series makes up to a patch in
//! `folder`, and `renew` writes that patch, and those after it that it moves, from what was made
//! of the tree there.

const std = @import("std");
const session = @import("edit/session.zig");
const tree = @import("tree.zig");
const Io = std.Io;

const usage = "usage: zig build <edit step> [-- <patch>], then zig build <renew step>\n";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const verb = verbOf(args) orelse {
        try Io.File.stderr().writeStreamingAll(io, usage);
        return 2;
    };
    var diagnostic: tree.Diagnostic = .{};
    defer init.gpa.free(diagnostic.message);
    var says: Io.Writer.Allocating = .init(arena);
    const done = run(io, init.gpa, arena, verb, args[2..], &says.writer, &diagnostic);
    // Said whether or not the rest was done: it is.
    try Io.File.stdout().writeStreamingAll(io, try tree.printable(arena, says.written()));
    done catch |err| {
        try Io.File.stderr().writeStreamingAll(io, try tree.failure(arena, diagnostic, @errorName(err)));
        return 1;
    };
    return 0;
}

const Verb = enum { edit, renew };

/// What the program is asked for, or null when its arguments are not as many as that takes.
fn verbOf(args: []const [:0]const u8) ?Verb {
    if (args.len < 5) return null;
    const verb = std.meta.stringToEnum(Verb, args[1]) orelse return null;
    // Only `edit` takes a patch.
    const most: usize = if (verb == .edit) 6 else 5;
    return if (args.len <= most) verb else null;
}

fn run(io: Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, verb: Verb, args: []const [:0]const u8, says: *Io.Writer, diagnostic: *tree.Diagnostic) session.Error!void {
    const cwd = Io.Dir.cwd();
    var dirs: [3]Io.Dir = undefined;
    var opened: usize = 0;
    defer for (dirs[0..opened]) |*dir| dir.close(io);
    for (&dirs, args[0..3], [_]bool{ false, true, true }) |*dir, path, made| {
        errdefer tree.explain(gpa, diagnostic, "{s} cannot be opened", .{path});
        dir.* = if (made) try cwd.createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } }) else try cwd.openDir(io, path, .{ .iterate = true });
        opened += 1;
    }
    const work: session.Session = .{
        .io = io,
        .gpa = gpa,
        .arena = arena,
        .diagnostic = diagnostic,
        .upstream = .of(dirs[0]),
        .patches = .of(dirs[1]),
        .folder = .of(dirs[2]),
        .folder_name = args[2],
        .says = says,
    };
    switch (verb) {
        .edit => try work.edit(if (args.len > 3) args[3] else null),
        .renew => try work.renew(),
    }
}

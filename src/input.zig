//! retrofit's input seam: the patches of a series and the upstream's files a
//! patch changes, each read whole under its limit, and the targets of the
//! upstream's links; and whether a file of the output is the tree's already.
//! Everything else reads the bytes these hand it.
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = aegis.own.ReadFileError;

/// The patch at `path` (absolute, or from the working directory), at most
/// `max` bytes, owned by the caller.
pub fn patch(io: Io, gpa: Allocator, path: []const u8, max: aegis.units.Bytes(u64)) Error![]u8 {
    return aegis.own.readFile(io, Io.Dir.cwd(), path, gpa, max);
}

/// The file at `path` in the tree `dir`, at most `max` bytes, owned by the
/// caller.
pub fn file(io: Io, gpa: Allocator, dir: Io.Dir, path: []const u8, max: aegis.units.Bytes(u64)) Error![]u8 {
    return aegis.own.readFile(io, dir, path, gpa, max);
}

/// The target of the link at `path` in the tree `dir`, in `buffer`.
pub fn link(io: Io, dir: Io.Dir, path: []const u8, buffer: *[Io.Dir.max_path_bytes]u8) Io.Dir.ReadLinkError![]const u8 {
    return buffer[0..try dir.readLink(io, path, buffer)];
}

pub const SameError = Io.File.OpenError || Io.File.ReadPositionalError;

/// Whether the files at `path` in the trees `a` and `b` hold the same bytes.
pub fn same(io: Io, a: Io.Dir, b: Io.Dir, path: []const u8) SameError!bool {
    const one = try a.openFile(io, path, .{});
    defer one.close(io);
    const other = try b.openFile(io, path, .{});
    defer other.close(io);
    var buffers: [2][16 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const read = try one.readPositionalAll(io, &buffers[0], offset);
        const against = try other.readPositionalAll(io, &buffers[1], offset);
        if (!std.mem.eql(u8, buffers[0][0..read], buffers[1][0..against])) return false;
        if (read < buffers[0].len) return true;
        offset += read;
    }
}

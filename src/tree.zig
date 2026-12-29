//! The patched tree: the upstream's files, directories and links by their names, then each
//! patch of the series applied to them in order, each hunk exactly where it says. The tree is
//! made whole before a file of it is written: a series that does not apply writes nothing,
//! and says of every patch and hunk what is wrong with it. Bytes are copied and compared as
//! they are: no line ending is translated.

const std = @import("std");
const aegis = @import("aegis");
const binary = @import("binary.zig");
const hunks = @import("hunks.zig");
const input = @import("input.zig");
const naming = @import("name.zig");
const series = @import("series.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = series.Error || error{
    /// An entry of the upstream that is no file, directory or link inside the tree (a device,
    /// a link out of it), a link out of it that a patch makes, or a change of one kind to an
    /// entry of another.
    UnsupportedEntry,
    /// A change reads a file the tree does not hold.
    MissingFile,
    /// A change creates a file, or renames or copies one onto a path, the tree holds already, or
    /// in a directory that is a file or a link in the tree.
    FileExists,
    /// A hunk does not apply exactly where it says.
    HunkFailed,
    /// A binary change is not one of the tree's file, or does not make the file it names.
    BinaryMismatch,
    /// A deletion leaves lines of the file.
    DeletionLeavesContent,
} || Io.Dir.OpenError || Io.Dir.CreateDirPathError || Io.Dir.CopyFileError || Io.Dir.ReadLinkError || Io.Dir.SymLinkError || Io.Dir.StatFileError || Io.Dir.DeleteFileError || Io.Dir.DeleteDirError || Io.Dir.DeleteTreeError || Io.Dir.WriteFileError || Io.Dir.SetFilePermissionsError || aegis.own.ReadFileError || input.HeadError;

/// Why the tree could not be made: the message names the patch, the file and the hunk, with a
/// line for each failure when the series has several.
pub const Diagnostic = struct { message: []const u8 = "" };

/// Writes `upstream`'s tree with `patches` applied, each a path to a patch, in the order given,
/// into `out`, which is empty. Nothing is written unless every patch applies.
pub fn make(io: Io, gpa: Allocator, upstream: Io.Dir, out: Io.Dir, patches: []const []const u8, diagnostic: *Diagnostic) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = try readSeries(io, gpa, arena, Io.Dir.cwd(), patches, diagnostic);
    var tree: Tree = try .read(io, gpa, arena, upstream, .{}, diagnostic);
    var findings: Findings = .{ .arena = arena };
    try tree.applySeries(read, &findings);
    try findings.end(gpa, diagnostic);
    try tree.write(out, .{});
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

/// What a program that failed with the error `name` prints: a line for each of its failures.
pub fn failure(arena: Allocator, diagnostic: Diagnostic, name: []const u8) Allocator.Error![]const u8 {
    if (diagnostic.message.len == 0) return arena.print("error: retrofit: {s}\n", .{name});
    const message = try printable(arena, diagnostic.message);
    if (std.mem.findScalar(u8, message, '\n') == null) return arena.print("error: retrofit: {s} ({s})\n", .{ message, name });
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| try out.print(arena, "error: retrofit: {s}\n", .{line});
    return out.items;
}

/// `text` as a program prints it: a message quotes what a patch holds, and a control character
/// of that, which a terminal obeys, is written as its escape. A line ends and a tab stays.
pub fn printable(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f) try out.print(arena, "\\x{x:0>2}", .{c}) else try out.append(arena, c);
    }
    return out.items;
}

/// What a series is found to do wrong, in its order.
pub const Findings = struct {
    arena: Allocator,
    lines: std.ArrayList([]const u8) = .empty,
    first: ?Error = null,
    /// A line for each hunk that is put at the one place its lines stand, not where it says:
    /// for who edits its patch, as `Failed.left_out` has it.
    moved: std.ArrayList([]const u8) = .empty,

    pub fn add(f: *Findings, err: Error, comptime format: []const u8, args: anytype) Allocator.Error!void {
        try f.lines.append(f.arena, try f.arena.print(format, args));
        if (f.first == null) f.first = err;
    }

    /// Whether everything applied exactly where it says.
    pub fn isExact(f: *const Findings) bool {
        return f.first == null and f.moved.items.len == 0;
    }

    /// Fails as the first finding does, with a line for each in the message, or not at all.
    pub fn end(f: *const Findings, gpa: Allocator, diagnostic: *Diagnostic) Error!void {
        const err = f.first orelse return;
        diagnostic.message = try std.mem.join(gpa, "\n", f.lines.items);
        return err;
    }
};

/// One patch of a series: read, or refused for its own text.
pub const Read = struct {
    name: []const u8,
    /// The patch's bytes.
    text: []const u8,
    outcome: Outcome,

    pub const Outcome = union(enum) {
        patch: series.Patch,
        refused: struct { err: Error, message: []const u8 },
    };
};

/// Reads the patches at `paths` in `dir`. The result is `arena`'s.
pub fn readSeries(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, paths: []const []const u8, diagnostic: *Diagnostic) Error![]const Read {
    const read = try arena.alloc(Read, paths.len);
    for (paths, read) |path, *one| {
        const name = Io.Dir.path.basename(path);
        const text = input.file(io, arena, dir, path, series.limits.patch_bytes) catch |err| return refuse(gpa, diagnostic, err, "{s} cannot be read", .{name});
        one.* = .{ .name = name, .text = text, .outcome = try outcomeOf(arena, text) };
    }
    return read;
}

fn outcomeOf(arena: Allocator, text: []const u8) Allocator.Error!Read.Outcome {
    var why: series.Diagnostic = .{};
    return if (series.read(arena, .init(text), &why)) |patch| .{ .patch = patch } else |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .refused = .{ .err = err, .message = why.message } },
    };
}

/// A regular file of a tree.
pub const File = struct {
    content: Content,
    /// Whether its owner may run it; null is by its first bytes, as `isProgram` has it.
    executable: ?bool = null,

    pub const Content = union(enum) {
        /// Unchanged: the file at this path in the tree's folder.
        folder: []const u8,
        bytes: []const u8,
    };
};

/// What stands at a path: a file, or a link by its target.
pub const Entry = union(enum) { file: File, link: []const u8 };

/// Whether a file that begins with `head` is a program: what Zig sets a fetched file's
/// permissions by, so an upstream has the same ones however it came to be there.
fn isProgram(head: []const u8) bool {
    if (std.mem.startsWith(u8, head, "#!")) return true;
    if (head.len < 4) return false;
    if (std.mem.eql(u8, head[0..4], std.elf.MAGIC)) return true;
    const macho = std.macho;
    return switch (std.mem.readInt(u32, head[0..4], .little)) {
        macho.MH_MAGIC, macho.MH_CIGAM, macho.MH_MAGIC_64, macho.MH_CIGAM_64, macho.FAT_MAGIC, macho.FAT_CIGAM, macho.FAT_MAGIC_64, macho.FAT_CIGAM_64 => true,
        else => false,
    };
}

/// A folder's tree by its names, `/` between directories on every system, with changes over
/// it that are nowhere on the disk.
pub const Tree = struct {
    io: Io,
    gpa: Allocator,
    /// Holds the names and the changes.
    arena: Allocator,
    dir: aegis.own.Unowned(Io.Dir),
    diagnostic: *Diagnostic,
    entries: std.array_hash_map.String(Entry) = .empty,
    /// How many entries and directories each directory holds. One that a patch leaves empty
    /// goes, as git has it: a tree of its is of files. One the folder had empty stays.
    directories: std.array_hash_map.String(usize) = .empty,
    /// The paths no text is known for, since a patch could not be applied, and that patch.
    unknown: std.array_hash_map.String([]const u8) = .empty,

    pub const ReadOptions = struct {
        /// What a message calls the folder.
        named: []const u8 = "upstream",
        /// Whether a file's permissions say if it is executable, where the system has any.
        permissions: bool = false,
    };

    /// Lists `dir`, which is read for as long as the tree is used.
    pub fn read(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, options: ReadOptions, diagnostic: *Diagnostic) Error!Tree {
        var t: Tree = .{ .io = io, .gpa = gpa, .arena = arena, .dir = .of(dir), .diagnostic = diagnostic };
        var walker = try dir.walkSelectively(gpa);
        defer walker.deinit();
        while (walker.next(io) catch |err| return refuse(gpa, diagnostic, err, "the {s}'s files cannot be listed", .{options.named})) |found| {
            var entry = found;
            errdefer explain(gpa, diagnostic, "{s} in the {s} cannot be read", .{ entry.path, options.named });
            // Some file systems list an entry without its kind.
            if (entry.kind == .unknown) entry.kind = (try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false })).kind;
            const path = try arena.dupe(u8, entry.path);
            if (Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, path, Io.Dir.path.sep, '/');
            switch (entry.kind) {
                .directory => {
                    try t.countIn(path);
                    try t.directories.put(arena, path, 0);
                    try walker.enter(io, entry);
                },
                .file => {
                    var file: File = .{ .content = .{ .folder = path } };
                    if (comptime Io.File.Permissions.has_executable_bit) {
                        if (options.permissions) file.executable = (try entry.dir.statFile(io, entry.basename, .{})).permissions.toMode() & 0o100 != 0;
                    }
                    try t.countIn(path);
                    try t.entries.put(arena, path, .{ .file = file });
                },
                .sym_link => {
                    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
                    const target = try input.link(io, entry.dir, entry.basename, &buffer);
                    if (!naming.leadsInside(path, target)) return refuse(gpa, diagnostic, error.UnsupportedEntry, "{s} in the {s} links to {s}: a link is copied when its target is inside the tree", .{ entry.path, options.named, target });
                    try t.countIn(path);
                    try t.entries.put(arena, path, .{ .link = try arena.dupe(u8, target) });
                },
                else => return refuse(gpa, diagnostic, error.UnsupportedEntry, "{s} in the {s} is a {t}: only files, directories and links are copied", .{ entry.path, options.named, entry.kind }),
            }
        }
        return t;
    }

    /// The tree as it is now, for changes of its own.
    pub fn clone(t: *const Tree) Allocator.Error!Tree {
        var copy = t.*;
        copy.entries = try t.entries.clone(t.arena);
        copy.directories = try t.directories.clone(t.arena);
        copy.unknown = try t.unknown.clone(t.arena);
        return copy;
    }

    /// The bytes of a file, or the target of a link.
    pub fn bytesOf(t: *const Tree, entry: Entry) Error![]const u8 {
        return switch (entry) {
            .link => |target| target,
            .file => |file| switch (file.content) {
                .bytes => |bytes| bytes,
                .folder => |path| try input.file(t.io, t.arena, t.dir.get(), try t.native(path), series.limits.file_bytes),
            },
        };
    }

    pub fn modeOf(t: *const Tree, entry: Entry) Error!series.Mode {
        return switch (entry) {
            .link => .link,
            .file => |file| if (try t.isExecutable(file)) .executable else .file,
        };
    }

    fn isExecutable(t: *const Tree, file: File) Error!bool {
        if (file.executable) |executable| return executable;
        var buffer: [4]u8 = undefined;
        return isProgram(switch (file.content) {
            .bytes => |bytes| bytes,
            .folder => |path| try input.head(t.io, t.dir.get(), try t.native(path), &buffer),
        });
    }

    /// Applies the patches of a series until one that could not be read, holding each to the
    /// tree the ones before it leave, and finds all there is to say of each.
    pub fn applySeries(t: *Tree, patches: []const Read, findings: *Findings) Error!void {
        var refused: ?[]const u8 = null;
        var left: usize = 0;
        for (patches) |patch| switch (patch.outcome) {
            .refused => |why| {
                refused = refused orelse patch.name;
                try findings.add(why.err, "{s}: {s}", .{ patch.name, why.message });
            },
            .patch => |read_patch| if (refused == null) try t.apply(patch.name, read_patch.changes, .assumed, findings) else {
                left += 1;
            },
        };
        if (left != 0) try findings.add(error.HunkFailed, "{d} of the patches after {s} are not tried: each applies to the tree the ones before it leave", .{ left, refused.? }); // safe: counted past a refused one
    }

    /// What becomes of a change that does not apply.
    pub const Failed = enum {
        /// The tree goes on as the patch once left it, as near as can be told, so that the
        /// patches after it are held to that. It is never written out.
        assumed,
        /// What does not apply is left out: hunks one by one, any other change whole. A hunk
        /// whose lines only moved, and stand at one place in the file, is put there and said to
        /// be. The tree is a person's to look at before a patch is written of it.
        left_out,
    };

    /// What a change makes: what stands at its new path, nothing at all, or what cannot be told.
    pub const Made = union(enum) { entry: Entry, gone, unknown };

    /// Applies the changes of the patch `name`. Every change reads the tree as it was before
    /// the patch, as git writes them: a copy is of its source's text before the patch, whichever
    /// of the two comes first. The files changed, moved and deleted then go, with the directories
    /// that leaves empty, and each result is put in its place.
    pub fn apply(t: *Tree, name: []const u8, changes: []const series.Change, failed: Failed, findings: *Findings) Error!void {
        const results = try t.arena.alloc(Made, changes.len);
        // A few bytes of a delta may make any number: all a patch's are held to one file's.
        var room = series.limits.file_bytes;
        for (changes, results) |change, *made| made.* = try t.resultOf(name, change, &room, failed, findings);
        try t.settle(name, changes, results, failed, findings);
    }

    /// Puts what the changes of the patch `name` make, one result for each, in the tree.
    pub fn settle(t: *Tree, name: []const u8, changes: []const series.Change, results: []const Made, failed: Failed, findings: *Findings) Error!void {
        for (changes, results) |change, made| switch (change.kind) {
            .modify, .delete, .rename => if (made != .unknown or failed == .assumed) t.remove(change.from.?.bytes), // safe: `read` gives these a name to read
            .create, .copy => {},
        };
        for (changes, results) |change, made| {
            const to = (change.to orelse continue).bytes;
            switch (made) {
                .gone => {},
                .unknown => if (failed == .assumed) try t.unknown.put(t.arena, try t.arena.dupe(u8, to), name),
                .entry => |entry| {
                    _ = t.unknown.swapRemove(to);
                    switch (try t.put(to, entry)) {
                        .put => {},
                        .inside_another => try findings.add(error.FileExists, "{s}: a directory of {f} is a file or a link in the tree", .{ name, naming.shown(to) }),
                        .taken => {
                            try findings.add(error.FileExists, "{s}: {f} is in the tree already, and the patch makes it", .{ name, naming.shown(to) });
                            // The patches after it change the file it made.
                            if (failed == .assumed) if (t.entries.getPtr(to)) |there| {
                                there.* = entry;
                            };
                        },
                    }
                },
            }
        }
    }

    /// What `change` makes of the tree, which it leaves as it is. `room` is what the patch's
    /// binary changes may still make.
    fn resultOf(t: *Tree, name: []const u8, change: series.Change, room: *aegis.units.Bytes(u64), failed: Failed, findings: *Findings) Error!Made {
        const from = (change.from orelse return t.changed(name, change, "", change.new_mode orelse .file, room, failed, findings)).bytes;
        errdefer explain(t.gpa, t.diagnostic, "{s}: {f} cannot be read in the tree", .{ name, naming.shown(from) });
        if (t.unknown.get(from)) |by| {
            try findings.add(error.MissingFile, "{s}: {f} is not tried: {s} has to apply to it first", .{ name, naming.shown(from), by });
            return .unknown;
        }
        const entry = t.entries.get(from) orelse {
            if (t.directories.contains(from))
                try findings.add(error.UnsupportedEntry, "{s}: {f} is a directory in the tree: only files and links are changed", .{ name, naming.shown(from) })
            else
                try findings.add(error.MissingFile, "{s}: {f} is not in the tree", .{ name, naming.shown(from) });
            return .unknown;
        };
        // The bit that lets a file run may differ, as git has it; a link is no file.
        if (change.old_mode orelse change.new_mode) |mode| if ((mode == .link) != (entry == .link)) {
            const kinds: [2][]const u8 = if (entry == .link) .{ "link", "file" } else .{ "file", "link" };
            try findings.add(error.UnsupportedEntry, "{s}: {f} is a {s} in the tree, and the patch changes a {s}", .{ name, naming.shown(from), kinds[0], kinds[1] });
            return .unknown;
        };
        const mode = change.new_mode orelse try t.modeOf(entry);
        if (change.kind != .delete and change.binary == null and change.file.hunks.len == 0) switch (entry) {
            // Moved, copied or given another mode, unread.
            .file => |file| return .{ .entry = .{ .file = .{ .content = file.content, .executable = mode == .executable } } },
            .link => {},
        };
        return t.changed(name, change, try t.bytesOf(entry), mode, room, failed, findings);
    }

    /// What `change` makes of the text `base`, as what `mode` says.
    fn changed(t: *Tree, name: []const u8, change: series.Change, base: []const u8, mode: series.Mode, room: *aegis.units.Bytes(u64), failed: Failed, findings: *Findings) Error!Made {
        var text = base;
        var whole = true;
        if (change.binary) |patch| switch (try binary.apply(t.gpa, t.arena, patch, base, room)) {
            .made => |made| text = made,
            .refused => |why| {
                try findings.add(error.BinaryMismatch, "{s}: {f}: {s}", .{ name, naming.shown(change.path()), why });
                return .unknown;
            },
        } else {
            const result = try hunks.apply(t.arena, base, change.file.hunks);
            for (result.failures) |miss| {
                const hunk = miss.hunk;
                const line = try findings.arena.print("{s}: {f}: hunk {d} `@@ -{d},{d} +{d},{d} @@` does not apply at line {d}: {s}", .{ name, naming.shown(change.path()), miss.number, hunk.old_start, hunk.old_len, hunk.new_start, hunk.new_len, hunk.old_start, miss.why });
                if (failed == .left_out and miss.moved) {
                    try findings.moved.append(findings.arena, line);
                    continue;
                }
                try findings.add(error.HunkFailed, "{s}", .{line});
                whole = false;
            }
            text = if (result.failures.len == 0 or failed == .assumed) result.text else result.applied;
        }
        const to = (change.to orelse {
            if (!whole) return .unknown;
            if (text.len == 0) return .gone;
            try findings.add(error.DeletionLeavesContent, "{s}: deletes {f} but leaves {d} bytes of it", .{ name, naming.shown(change.path()), text.len });
            return .unknown;
        }).bytes;
        if (mode != .link) return .{ .entry = .{ .file = .{ .content = .{ .bytes = text }, .executable = mode == .executable } } };
        if (!whole) return .unknown;
        if (!naming.leadsInside(to, text)) {
            try findings.add(error.UnsupportedEntry, "{s}: {f} links to {f}: a link is made when its target is inside the tree", .{ name, naming.shown(to), naming.shown(text) });
            return .unknown;
        }
        return .{ .entry = .{ .link = text } };
    }

    const Put = enum { put, taken, inside_another };

    /// Puts `entry` at `path`, with the directories it is in, unless another stands there or
    /// one of those is an entry itself.
    fn put(t: *Tree, path: []const u8, entry: Entry) Allocator.Error!Put {
        if (t.entries.contains(path) or t.directories.contains(path)) return .taken;
        var above = naming.parent(path);
        while (above.len != 0) : (above = naming.parent(above)) if (t.entries.contains(above)) return .inside_another;
        const key = try t.arena.dupe(u8, path);
        try t.countIn(key);
        try t.entries.put(t.arena, key, entry);
        return .put;
    }

    /// Counts the entry at `path` in its directory, which is made if it is not there.
    fn countIn(t: *Tree, path: []const u8) Allocator.Error!void {
        var above = naming.parent(path);
        while (above.len != 0) : (above = naming.parent(above)) {
            const found = try t.directories.getOrPut(t.arena, above);
            if (!found.found_existing) found.value_ptr.* = 0;
            found.value_ptr.* += 1;
            if (found.found_existing) return;
        }
    }

    /// Takes out the entry at `path`, and the directories that leaves with nothing in them.
    fn remove(t: *Tree, path: []const u8) void {
        if (!t.entries.swapRemove(path)) return;
        var above = naming.parent(path);
        while (above.len != 0) : (above = naming.parent(above)) {
            const count = t.directories.getPtr(above) orelse return;
            count.* -= 1;
            if (count.* != 0) return;
            _ = t.directories.swapRemove(above);
        }
    }

    pub const WriteOptions = struct {
        /// Whether a file stands for a link the system does not let its user make: a copy of
        /// the one the link leads to.
        copies_for_links: bool = true,
    };

    /// Writes the tree into `out`, which is empty. Its files are their owner's to write and
    /// everyone's to read, whatever the user's umask.
    pub fn write(t: *const Tree, out: Io.Dir, options: WriteOptions) Error!void {
        for (t.directories.keys()) |path| {
            errdefer explain(t.gpa, t.diagnostic, "the directory {f} cannot be made in the patched tree", .{naming.shown(path)});
            const at = try t.native(path);
            try out.createDirPath(t.io, at);
            try permit(t.io, out, at, true);
        }
        for (t.entries.keys(), t.entries.values()) |path, entry| switch (entry) {
            .link => {},
            .file => |file| try t.writeFile(out, path, file),
        };
        for (t.entries.keys(), t.entries.values()) |path, entry| switch (entry) {
            .file => {},
            .link => |target| try t.writeLink(out, path, target, options),
        };
    }

    /// Writes one file, unless its name is there: the file system may take two that differ in
    /// their case for one.
    fn writeFile(t: *const Tree, out: Io.Dir, path: []const u8, file: File) Error!void {
        errdefer explain(t.gpa, t.diagnostic, "{f} cannot be written in the patched tree", .{naming.shown(path)});
        const at = try t.native(path);
        const executable = try t.isExecutable(file);
        const permissions: Io.File.Permissions = if (executable) .executable_file else .default_file;
        switch (file.content) {
            .folder => |from| {
                if (out.statFile(t.io, at, .{ .follow_symlinks = false })) |_| return t.taken(path) else |err| switch (err) {
                    error.FileNotFound => {},
                    else => |e| return e,
                }
                try t.dir.get().copyFile(try t.native(from), out, at, t.io, .{ .permissions = permissions });
            },
            .bytes => |bytes| out.writeFile(t.io, .{ .sub_path = at, .data = bytes, .flags = .{ .exclusive = true, .permissions = permissions } }) catch |err| switch (err) {
                // Windows says of a directory by that name that it is one.
                error.PathAlreadyExists, error.IsDir => return t.taken(path),
                else => |e| return e,
            },
        }
        try permit(t.io, out, at, executable);
    }

    fn taken(t: *const Tree, path: []const u8) Error {
        return refuse(t.gpa, t.diagnostic, error.FileExists, "{f} and another name of the patched tree are one to this file system", .{naming.shown(path)});
    }

    fn writeLink(t: *const Tree, out: Io.Dir, path: []const u8, target: []const u8, options: WriteOptions) Error!void {
        errdefer explain(t.gpa, t.diagnostic, "the link {f} cannot be made in the patched tree", .{naming.shown(path)});
        const at = try t.native(path);
        const end = try t.follow(path);
        // Windows tells a link to a directory from one to a file. A link to nothing is a file's.
        out.symLink(t.io, target, at, .{ .is_directory = end == .directory }) catch |err| switch (err) {
            error.PathAlreadyExists => return t.taken(path),
            error.PermissionDenied => {
                // std leaves the empty file or directory it was to make the link of.
                const left = if (end == .directory) out.deleteDir(t.io, at) else out.deleteFile(t.io, at);
                left catch |gone| switch (gone) {
                    error.FileNotFound => {},
                    else => |e| return e,
                };
                if (options.copies_for_links) switch (end) {
                    .file => |file| return t.writeFile(out, path, file),
                    .directory, .nothing => {},
                };
                return refuse(t.gpa, t.diagnostic, err, "{f} is a link, which this system does not let its user make: on Windows, turn on Developer Mode or build as an administrator", .{naming.shown(path)});
            },
            else => |e| return e,
        };
    }

    const End = union(enum) { file: File, directory, nothing };

    /// What the entry at `path` is once every link is followed, in the tree alone.
    fn follow(t: *const Tree, path: []const u8) Allocator.Error!End {
        var at = path;
        // More than any system follows before it takes them for a circle.
        for (0..64) |_| {
            if (at.len == 0 or t.directories.contains(at)) return .directory;
            if (t.entries.get(at)) |entry| switch (entry) {
                .file => |file| return .{ .file = file },
                .link => |target| {
                    at = try t.join(naming.parent(at), target, "");
                    continue;
                },
            };
            // One of its directories may be a link.
            var above = naming.parent(at);
            at = while (above.len != 0) : (above = naming.parent(above)) {
                const entry = t.entries.get(above) orelse continue;
                switch (entry) {
                    .file => return .nothing,
                    .link => |target| break try t.join(naming.parent(above), target, at[above.len + 1 ..]),
                }
            } else return .nothing;
        }
        return .nothing;
    }

    /// The path `rest` below the target of a link in the directory `dir`. A target climbs
    /// before it goes down, as `leadsInside` holds it to.
    fn join(t: *const Tree, dir: []const u8, target: []const u8, rest: []const u8) Allocator.Error![]const u8 {
        var base = dir;
        var out: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ target, rest }) |part| {
            var steps = std.mem.tokenizeScalar(u8, part, '/');
            while (steps.next()) |step| {
                if (std.mem.eql(u8, step, ".")) continue;
                if (std.mem.eql(u8, step, "..")) {
                    base = naming.parent(base);
                    continue;
                }
                try out.append(t.arena, '/');
                try out.appendSlice(t.arena, step);
            }
        }
        const path = try std.mem.concat(t.arena, u8, &.{ base, out.items });
        return std.mem.trimStart(u8, path, "/");
    }

    /// A path of the tree as this host spells it.
    fn native(t: *const Tree, path: []const u8) Allocator.Error![]const u8 {
        if (Io.Dir.path.sep == '/') return path;
        return std.mem.replaceOwned(u8, t.arena, path, "/", Io.Dir.path.sep_str);
    }
};

/// Gives what stands at `path` the permissions of everything retrofit makes, where the system
/// has any: a directory or an executable 0755, any other file 0644.
pub fn permit(io: Io, dir: Io.Dir, path: []const u8, executable: bool) Io.Dir.SetFilePermissionsError!void {
    if (comptime !Io.File.Permissions.has_executable_bit) return;
    try dir.setFilePermissions(io, path, .fromMode(if (executable) 0o755 else 0o644), .{});
}

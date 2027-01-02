//! The difference between two trees as git writes one: the same two make the same bytes on
//! every system.

const std = @import("std");
const parallax = @import("parallax");
const binary = @import("../binary.zig");
const series = @import("../series.zig");
const tree = @import("../tree.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Tree = tree.Tree;
const Entry = tree.Entry;

pub const Error = tree.Error || Io.Writer.Error || parallax.Differ.Error;

/// The digits of an object id git writes where the diff itself holds the file.
const short_id = 7;
/// How far git looks for a zero byte, which no text has.
const sniffed = 8000;

/// One file's change: what `write` writes a section of.
const Difference = struct {
    kind: series.Change.Kind,
    from: ?[]const u8,
    to: ?[]const u8,

    fn path(d: Difference) []const u8 {
        return d.to orelse d.from.?; // safe: every difference has one of them
    }

    /// By the path, as git sorts them, and a deletion before a creation in its place.
    fn lessThan(_: void, x: Difference, y: Difference) bool {
        return switch (std.mem.order(u8, x.path(), y.path())) {
            .lt => true,
            .gt => false,
            .eq => x.kind == .delete and y.kind != .delete,
        };
    }
};

/// Writes what makes `new` of `old`, and says how many files that changes. A rename or a copy
/// among `known`, which are an earlier patch's changes, stays one while both its names do.
pub fn write(arena: Allocator, w: *Io.Writer, old: *const Tree, new: *const Tree, known: []const series.Change) Error!usize {
    const all = try differences(arena, old, new, known);
    for (all) |d| try section(arena, w, old, new, d);
    return all.len;
}

/// Whether `one` in the tree `old` and `other` in `new` are the same, their modes too.
pub fn isSame(old: *const Tree, one: Entry, new: *const Tree, other: Entry) tree.Error!bool {
    if ((one == .link) != (other == .link)) return false;
    if (one == .file and other == .file and old.dir.get().handle == new.dir.get().handle) {
        const a = one.file;
        const b = other.file;
        if (a.content == .folder and b.content == .folder and std.mem.eql(u8, a.content.folder, b.content.folder) and std.meta.eql(a.executable, b.executable)) return true;
    }
    if (try old.modeOf(one) != try new.modeOf(other)) return false;
    // Released at once: a tree may hold more than memory does.
    var scratch: std.heap.ArenaAllocator = .init(old.gpa);
    defer scratch.deinit();
    var sides = [_]Tree{ old.*, new.* };
    for (&sides) |*side| side.arena = scratch.allocator();
    return std.mem.eql(u8, try sides[0].bytesOf(one), try sides[1].bytesOf(other));
}

fn differences(arena: Allocator, old: *const Tree, new: *const Tree, known: []const series.Change) Error![]const Difference {
    var found: std.ArrayList(Difference) = .empty;
    var gone: std.array_hash_map.String(Entry) = .empty;
    var come: std.array_hash_map.String(Entry) = .empty;
    for (old.entries.keys(), old.entries.values()) |path, was| {
        const is = new.entries.get(path) orelse {
            try gone.put(arena, path, was);
            continue;
        };
        if (try isSame(old, was, new, is)) continue;
        if ((was == .link) == (is == .link)) {
            try found.append(arena, .{ .kind = .modify, .from = path, .to = path });
            continue;
        }
        try found.append(arena, .{ .kind = .delete, .from = path, .to = null });
        try found.append(arena, .{ .kind = .create, .from = null, .to = path });
    }
    for (new.entries.keys(), new.entries.values()) |path, is| if (!old.entries.contains(path)) try come.put(arena, path, is);

    for (known) |change| {
        if (change.kind != .rename and change.kind != .copy) continue;
        const from = change.from.?.bytes; // safe: a rename and a copy have both names
        const to = change.to.?.bytes; // safe: as above
        const was = (if (change.kind == .rename) gone.get(from) else old.entries.get(from)) orelse continue;
        const is = come.get(to) orelse continue;
        if ((was == .link) != (is == .link)) continue;
        try found.append(arena, .{ .kind = change.kind, .from = from, .to = to });
        _ = come.swapRemove(to);
        if (change.kind == .rename) _ = gone.swapRemove(from);
    }
    try renames(arena, old, new, &gone, &come, &found);
    for (gone.keys()) |path| try found.append(arena, .{ .kind = .delete, .from = path, .to = null });
    for (come.keys()) |path| try found.append(arena, .{ .kind = .create, .from = null, .to = path });
    std.mem.sort(Difference, found.items, {}, Difference.lessThan);
    return found.items;
}

/// Takes each file that went and came back whole under another name for a rename, the names in
/// their order. An empty file says nothing of where it is from.
fn renames(arena: Allocator, old: *const Tree, new: *const Tree, gone: *std.array_hash_map.String(Entry), come: *std.array_hash_map.String(Entry), found: *std.ArrayList(Difference)) Error!void {
    if (gone.count() == 0 or come.count() == 0) return;
    var buffer: binary.IdBuffer = undefined;
    // The paths that went by what they held, the last in order on top.
    var held: std.array_hash_map.String(std.ArrayList([]const u8)) = .empty;
    const went = try sorted(arena, gone.keys());
    var left = went.len;
    while (left != 0) {
        left -= 1;
        const entry = gone.get(went[left]).?; // safe: a key of it
        const bytes = try old.bytesOf(entry);
        if (entry == .link or bytes.len == 0) continue;
        const slot = try held.getOrPut(arena, try arena.dupe(u8, binary.idOf(bytes, true, &buffer)));
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(arena, went[left]);
    }
    for (try sorted(arena, come.keys())) |to| {
        const entry = come.get(to).?; // safe: a key of it
        if (entry == .link) continue;
        const paths = held.getPtr(binary.idOf(try new.bytesOf(entry), true, &buffer)) orelse continue;
        const from = paths.pop() orelse continue;
        try found.append(arena, .{ .kind = .rename, .from = from, .to = to });
        _ = gone.swapRemove(from);
        _ = come.swapRemove(to);
    }
}

/// `paths` in the order of their bytes.
pub fn sorted(arena: Allocator, paths: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try arena.dupe([]const u8, paths);
    std.mem.sort([]const u8, copy, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lessThan);
    return copy;
}

/// One side of a file's change.
const Side = struct {
    path: []const u8,
    mode: series.Mode,
    bytes: []const u8,

    fn of(t: *const Tree, path: ?[]const u8) tree.Error!?Side {
        const name = path orelse return null;
        const entry = t.entries.get(name).?; // safe: a difference names what its trees hold
        return .{ .path = name, .mode = try t.modeOf(entry), .bytes = try t.bytesOf(entry) };
    }
};

fn section(arena: Allocator, w: *Io.Writer, old: *const Tree, new: *const Tree, d: Difference) Error!void {
    const was = try Side.of(old, d.from);
    const is = try Side.of(new, d.to);
    const names: [2][]const u8 = .{ try quoted(arena, "a/", d.from orelse d.path()), try quoted(arena, "b/", d.path()) };
    try w.print("diff --git {s} {s}\n", .{ names[0], names[1] });
    const before = if (was) |side| side.bytes else "";
    const after = if (is) |side| side.bytes else "";
    const binary_change = isBinary(before) or isBinary(after);
    var lines: ?parallax.OwnedDiff = null;
    if (!binary_change) lines = try parallax.diffLines(arena, before, after, .{});

    if (was == null) try w.print("new file mode {s}\n", .{is.?.mode.digits()}); // safe: every difference has one of them
    if (is == null) try w.print("deleted file mode {s}\n", .{was.?.mode.digits()}); // safe: as above
    const kept_mode = if (was != null and is != null and was.?.mode == is.?.mode) was.?.mode else null; // safe: both are there
    if (was != null and is != null and kept_mode == null) try w.print("old mode {s}\nnew mode {s}\n", .{ was.?.mode.digits(), is.?.mode.digits() }); // safe: both are there
    switch (d.kind) {
        .rename, .copy => {
            const verb: []const u8 = if (d.kind == .rename) "rename" else "copy";
            const likeness = if (std.mem.eql(u8, before, after)) 100 else likenessOf(before, after, if (lines) |found| found.diff else null);
            try w.print("similarity index {d}%\n{s} from {s}\n{s} to {s}\n", .{ likeness, verb, try quoted(arena, "", d.from.?), verb, try quoted(arena, "", d.path()) }); // safe: both names are there
        },
        .modify, .create, .delete => {},
    }
    if (was != null and is != null and std.mem.eql(u8, before, after)) return;

    var buffers: [2]binary.IdBuffer = undefined;
    const none: [40]u8 = @splat('0');
    const digits: usize = if (binary_change) none.len else short_id;
    const ids: [2][]const u8 = .{
        if (was != null) binary.idOf(before, false, &buffers[0]) else &none,
        if (is != null) binary.idOf(after, false, &buffers[1]) else &none,
    };
    try w.print("index {s}..{s}", .{ ids[0][0..digits], ids[1][0..digits] });
    if (kept_mode) |mode| try w.print(" {s}", .{mode.digits()});
    try w.writeByte('\n');
    const found = lines orelse return binary.write(arena, w, before, after);
    try parallax.writeUnified(w, found.diff, .{
        .function_names = true,
        .files = .{
            .old = if (was != null) try label(arena, names[0]) else "/dev/null",
            .new = if (is != null) try label(arena, names[1]) else "/dev/null",
        },
    }, .{});
}

/// `prefix` and `name` as git writes them in a patch.
fn quoted(arena: Allocator, prefix: []const u8, name: []const u8) Allocator.Error![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    parallax.patch.writeName(&text.writer, try std.mem.concat(arena, u8, &.{ prefix, name }), .{}) catch return error.OutOfMemory;
    return text.written();
}

/// A name after `---` or `+++`: git ends one that holds a space with a tab.
fn label(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return if (std.mem.findScalar(u8, text, ' ') == null) text else std.mem.concat(arena, u8, &.{ text, "\t" });
}

fn isBinary(bytes: []const u8) bool {
    return std.mem.findScalar(u8, bytes[0..@min(bytes.len, sniffed)], 0) != null;
}

/// How much of the larger of two different files the other has, in hundredths: the lines the
/// diff keeps, or the bytes two binary files begin with. For who reads it: nothing goes by it.
fn likenessOf(before: []const u8, after: []const u8, lines: ?parallax.Diff) u64 {
    var kept: u64 = std.mem.findDiff(u8, before, after) orelse before.len;
    if (lines) |diff| {
        kept = before.len;
        for (diff.changes) |change| kept -= diff.old.span(change.old_start, change.old_len).len;
    }
    return @min(99, kept * 100 / @max(1, before.len, after.len));
}

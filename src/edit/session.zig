//! One patch of a series laid out to edit, and taken back.
//!
//! `edit` writes the tree the series makes up to a patch into a folder, and `renew` writes that
//! patch as what makes the folder's tree of the one before it, then renews those after it. The
//! record beside the tree says which patch it is of, and what it was made from and as.
//!
//! Renewed patches take the old ones' places all or none, however `renew` ends: they are written
//! into a folder beside the tree, which is given its last name once it holds every one, and
//! moved into the series from there. What finds a folder of that name moves what it still holds.

const std = @import("std");
const aegis = @import("aegis");
const parallax = @import("parallax");
const input = @import("../input.zig");
const naming = @import("../name.zig");
const series = @import("../series.zig");
const tree = @import("../tree.zig");
const write = @import("write.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Tree = tree.Tree;

pub const Error = write.Error || Io.Dir.CreateDirPathOpenError || Io.Dir.RenameError || error{
    /// No patch was named and every one applies, or none is laid out to renew.
    NothingToEdit,
    /// A patch's name is not one a series holds.
    BadPatchName,
    /// The folder's tree holds changes that no patch has.
    UnrenewedChanges,
    /// The upstream or an earlier patch is not what the tree was laid out from.
    BaseChanged,
    /// The patch written would not make the tree it was written from.
    PatchNotExact,
};

/// The folder's entries: the tree, the record beside it, the renewed patches and their record
/// being written, and the same once all are.
const tree_path = "tree";
const record_path = "editing";
const writing_path = "renewing";
const written_path = "renewed";
const record_bytes: aegis.units.Bytes(u64) = .fromRaw(4096);

const Digest = [64]u8;

/// Whether `name` is one a patch of a series has: a file's name that ends in `.patch`.
fn isPatchName(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".patch") or std.mem.findAny(u8, name, "/\n") != null) return false;
    _ = naming.inside(name) catch |err| switch (err) {
        error.PathOutsideTree => return false,
    };
    return true;
}

/// What the tree in the folder is.
const Record = struct {
    /// The patch it was laid out for.
    patch: []const u8,
    /// The tree before that patch, and the one laid out or last renewed.
    before: Digest,
    laid: Digest,

    fn parse(_: void, text: []const u8) error{BadRecord}!Record {
        var lines = std.mem.splitScalar(u8, text, '\n');
        const patch = std.mem.cutPrefix(u8, lines.next() orelse return error.BadRecord, "patch ") orelse return error.BadRecord;
        if (!isPatchName(patch)) return error.BadRecord;
        return .{
            .patch = patch,
            .before = try digestOf(lines.next(), "before "),
            .laid = try digestOf(lines.next(), "tree "),
        };
    }

    fn digestOf(line: ?[]const u8, key: []const u8) error{BadRecord}!Digest {
        const text = std.mem.cutPrefix(u8, line orelse return error.BadRecord, key) orelse return error.BadRecord;
        if (text.len != @sizeOf(Digest)) return error.BadRecord;
        return text[0..@sizeOf(Digest)].*;
    }
};

pub const Session = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    diagnostic: *tree.Diagnostic,
    upstream: aegis.own.Unowned(Io.Dir),
    patches: aegis.own.Unowned(Io.Dir),
    folder: aegis.own.Unowned(Io.Dir),
    /// The folder as messages name it.
    folder_name: []const u8,
    /// What was done, a line for each thing.
    says: *Io.Writer,

    fn refuse(s: *const Session, err: Error, comptime format: []const u8, args: anytype) Error {
        return tree.refuse(s.gpa, s.diagnostic, err, format, args);
    }

    /// The patches of the series in its order, as `patched` applies them.
    fn readSeries(s: *const Session) Error![]const tree.Read {
        var names: std.ArrayList([]const u8) = .empty;
        var entries = s.patches.get().iterate();
        while (try entries.next(s.io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".patch")) return s.refuse(error.BadPatchName, "{s} in the patches directory is no .patch: it holds the series alone, every file applied", .{entry.name});
            try names.append(s.arena, try s.arena.dupe(u8, entry.name));
        }
        return tree.readSeries(s.io, s.gpa, s.arena, s.patches.get(), try write.sorted(s.arena, names.items), s.diagnostic);
    }

    fn readUpstream(s: *const Session) Error!Tree {
        return .read(s.io, s.gpa, s.arena, s.upstream.get(), .{}, s.diagnostic);
    }

    /// How many patches of `read` come before the one `name`.
    fn placeOf(read: []const tree.Read, name: []const u8) usize {
        for (read, 0..) |patch, i| if (std.mem.order(u8, patch.name, name) != .lt) return i;
        return read.len;
    }

    /// The patch `name` among those of `read`, or null for a new one.
    fn found(read: []const tree.Read, name: []const u8) ?tree.Read {
        const at = placeOf(read, name);
        return if (at < read.len and std.mem.eql(u8, read[at].name, name)) read[at] else null;
    }

    /// Lays out the tree with the series applied up to the patch `named`, which may be a new one,
    /// or to the first that does not apply. A hunk of that patch whose lines stand at one other
    /// place is put there, what else of it does not apply is left out, and both are said.
    pub fn edit(s: *const Session, named: ?[]const u8) Error!void {
        try s.finish();
        const read = try s.readSeries();
        const start = try s.readUpstream();
        const name = named orelse try s.firstFailing(&start, read) orelse
            return s.refuse(error.NothingToEdit, "every patch applies: name the one to edit after `--`, or a new one by the place it takes in the series, as `-- 0001-what-it-fixes.patch`", .{});
        if (!isPatchName(name)) return s.refuse(error.BadPatchName, "{f} is no name of a patch: a file's name that ends in .patch", .{naming.shown(name)});
        try s.mayReplace();

        const before = try s.applyBefore(start, read, name);
        const laid = try s.layOut(&before, found(read, name));
        try s.clear();
        errdefer s.clear() catch |err| std.log.warn("part of a tree is left in {s}: {t}", .{ s.folder_name, err });
        {
            var out = try s.folder.get().createDirPathOpen(s.io, tree_path, .{});
            defer out.close(s.io);
            try laid.tree.write(out, .{ .copies_for_links = false });
        }
        try s.remember(.{ .patch = name, .before = try s.digestOf(&before, .all), .laid = try s.digestOf(&laid.tree, .on_disk) });
        for (laid.misses.moved.items) |line| try s.says.print("moved: {s}\n", .{line});
        for (laid.misses.lines.items) |line| try s.says.print("left out: {s}\n", .{line});
        try s.says.print("{s} is laid out in {s}/{s}: edit it there, then renew\n", .{ name, s.folder_name, tree_path });
    }

    /// The first patch that does not apply to the tree the ones before it leave.
    fn firstFailing(s: *const Session, start: *const Tree, read: []const tree.Read) Error!?[]const u8 {
        var t = try start.clone();
        for (read) |patch| {
            var findings: tree.Findings = .{ .arena = s.arena };
            try t.applySeries(&.{patch}, &findings);
            if (findings.first != null) return patch.name;
        }
        return null;
    }

    /// The tree every patch before the one `name` makes. They have to apply.
    fn applyBefore(s: *const Session, start: Tree, read: []const tree.Read, name: []const u8) Error!Tree {
        var t = try start.clone();
        var findings: tree.Findings = .{ .arena = s.arena };
        try t.applySeries(read[0..placeOf(read, name)], &findings);
        try findings.end(s.gpa, s.diagnostic);
        return t;
    }

    const Laid = struct { tree: Tree, misses: tree.Findings };

    /// The tree `before` with what of `patch` applies to it.
    fn layOut(s: *const Session, before: *const Tree, patch: ?tree.Read) Error!Laid {
        var laid: Laid = .{ .tree = try before.clone(), .misses = .{ .arena = s.arena } };
        if (patch) |old| switch (old.outcome) {
            .patch => |read| try laid.tree.apply(old.name, read.changes, .left_out, &laid.misses),
            .refused => |why| try laid.misses.add(why.err, "{s}: {s}", .{ old.name, why.message }),
        };
        return laid;
    }

    /// Refuses when the folder's tree holds what no patch does.
    fn mayReplace(s: *const Session) Error!void {
        const at = s.folder.get().statFile(s.io, tree_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        if (at.kind != .directory) return s.refuse(error.UnrenewedChanges, "{s}/{s} is no folder", .{ s.folder_name, tree_path });
        const record = try s.recall() orelse
            return s.refuse(error.UnrenewedChanges, "{s}/{s} is there, and no record beside it says what it is of: delete it to lay out another", .{ s.folder_name, tree_path });
        var dir = try s.folder.get().openDir(s.io, tree_path, .{ .iterate = true });
        defer dir.close(s.io);
        const now = try s.readEdited(dir, null);
        if (std.mem.eql(u8, &try s.digestOf(&now, .on_disk), &record.laid)) return;
        return s.refuse(error.UnrenewedChanges, "{s}/{s} holds changes to {s} that no patch has: renew takes them, and deleting it drops them", .{ s.folder_name, tree_path, record.patch });
    }

    /// Takes the tree and its record out of the folder.
    fn clear(s: *const Session) Error!void {
        s.folder.get().deleteFile(s.io, record_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        try s.folder.get().deleteTree(s.io, tree_path);
    }

    /// The folder's tree. Where a file's permissions do not say if it is executable, it is what it
    /// is in `like`, and else what its first bytes say.
    fn readEdited(s: *const Session, dir: Io.Dir, like: ?*const Tree) Error!Tree {
        var t: Tree = try .read(s.io, s.gpa, s.arena, dir, .{ .named = "edited tree", .permissions = true }, s.diagnostic);
        const was = like orelse return t;
        if (comptime Io.File.Permissions.has_executable_bit) return t;
        for (t.entries.keys(), t.entries.values()) |path, *entry| switch (entry.*) {
            .link => {},
            .file => |*file| if (was.entries.get(path)) |old| {
                file.executable = try was.modeOf(old) == .executable;
            },
        };
        return t;
    }

    fn recall(s: *const Session) Error!?Record {
        const text = input.file(s.io, s.arena, s.folder.get(), record_path, record_bytes) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        };
        return aegis.input.Untrusted([]const u8).init(text).parse({}, Record.parse) catch |err| switch (err) {
            error.BadRecord => null,
        };
    }

    fn remember(s: *const Session, record: Record) Error!void {
        try s.folder.get().writeFile(s.io, .{ .sub_path = record_path, .data = try s.textOf(record) });
    }

    /// `record` as `Record.parse` reads it.
    fn textOf(s: *const Session, record: Record) Allocator.Error![]const u8 {
        return s.arena.print("patch {s}\nbefore {s}\ntree {s}\n", .{ record.patch, &record.before, &record.laid });
    }

    /// What of a file's mode a digest holds.
    const Modes = enum {
        all,
        /// What the system keeps of it: Windows does not say whether a file is executable.
        on_disk,
    };

    /// The same for two trees of the same names, modes and bytes, and for no others.
    fn digestOf(s: *const Session, t: *const Tree, modes: Modes) Error!Digest {
        const Sha256 = std.crypto.hash.sha2.Sha256;
        var whole: Sha256 = .init(.{});
        for (try write.sorted(s.arena, t.entries.keys())) |path| {
            const entry = t.entries.get(path).?; // safe: a key of it
            // Released at once: a tree may hold more than memory does.
            var one = t.*;
            var scratch: std.heap.ArenaAllocator = .init(s.gpa);
            defer scratch.deinit();
            one.arena = scratch.allocator();
            var held: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(try one.bytesOf(entry), &held, .{});
            whole.update(path);
            whole.update("\x00");
            const mode = try one.modeOf(entry);
            const told = modes == .all or mode == .link or Io.File.Permissions.has_executable_bit;
            whole.update((if (told) mode else series.Mode.file).digits());
            whole.update(&held);
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        whole.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// A patch written anew, and what of the old one was put at another place for it.
    const Written = struct { name: []const u8, text: []const u8, files: usize, moved: []const []const u8 = &.{} };

    /// Writes the patch laid out as what makes the folder's tree, and those after it anew where
    /// the change moves them. Nothing is written when any of it is refused.
    pub fn renew(s: *const Session) Error!void {
        try s.finish();
        const record = try s.recall() orelse return s.refuse(error.NothingToEdit, "no patch is laid out in {s}: edit lays one out", .{s.folder_name});
        const read = try s.readSeries();
        const start = try s.readUpstream();
        const old = found(read, record.patch);
        const before = try s.applyBefore(start, read, record.patch);
        if (!std.mem.eql(u8, &try s.digestOf(&before, .all), &record.before)) return s.refuse(error.BaseChanged, "the upstream or a patch before {s} is not what it was when the tree was laid out: the patch would hold that change too", .{record.patch});
        const laid = try s.layOut(&before, old);

        var dir = s.folder.get().openDir(s.io, tree_path, .{ .iterate = true }) catch |err| return s.refuse(err, "the tree in {s} cannot be opened", .{s.folder_name});
        defer dir.close(s.io);
        const edited = try s.readEdited(dir, &laid.tree);
        for (edited.entries.keys()) |path| _ = naming.inside(path) catch |err| switch (err) {
            error.PathOutsideTree => return s.refuse(err, "{f} in the edited tree has a name no patch may hold", .{naming.shown(path)}),
        };
        const digest = try s.digestOf(&edited, .all);
        if (std.mem.eql(u8, &digest, &record.before)) return s.refuse(error.NoChange, "the tree is what it is without {s}: a patch changes something, so delete it if it is not needed", .{record.patch});

        var written: std.ArrayList(Written) = .empty;
        const kept = old != null and laid.misses.isExact() and std.mem.eql(u8, &digest, &try s.digestOf(&laid.tree, .all));
        if (!kept) try written.append(s.arena, try s.compose(record.patch, old, &before, &edited));
        const after = read[placeOf(read, record.patch) + @intFromBool(old != null) ..];
        // Without the patch as it was, nothing says what those after it were written over.
        const next = try s.renewAfter(after, if (laid.misses.isExact()) laid.tree else null, edited, &written);

        try s.publish(written.items, .{ .patch = record.patch, .before = record.before, .laid = try s.digestOf(&edited, .on_disk) });
        if (kept) try s.says.print("{s} is as it was\n", .{record.patch});
        for (written.items) |patch| {
            for (patch.moved) |line| try s.says.print("moved: {s}\n", .{line});
            try s.says.print("{s} is written: {d} {s} changed\n", .{ patch.name, patch.files, @as([]const u8, if (patch.files == 1) "file" else "files") });
        }
        const stopped = next orelse return s.says.writeAll("the series applies\n");
        for (stopped.why) |line| try s.says.print("{s}\n", .{line});
        try s.says.print("{s} no longer applies, and it and what comes after it are as they were: edit it next\n", .{stopped.name});
    }

    /// The first patch that could not be renewed, and what is wrong with it.
    const Stopped = struct { name: []const u8, why: []const []const u8 };

    /// Holds each patch of `after` to the new tree in turn, and adds the ones that had to be
    /// written anew. `was` is the old tree before them, when it is known: a change is merged by
    /// it. Without it a patch is taken when all that does not apply where it says only moved.
    fn renewAfter(s: *const Session, after: []const tree.Read, was: ?Tree, is: Tree, written: *std.ArrayList(Written)) Error!?Stopped {
        var old_before = was;
        var new_before = is;
        for (after) |patch| {
            const changes = switch (patch.outcome) {
                .patch => |one| one.changes,
                .refused => |why| return .{ .name = patch.name, .why = try s.arena.dupe([]const u8, &.{why.message}) },
            };
            const old_after = if (old_before) |t| try s.applied(t, patch.name, changes) else null;
            var held = try new_before.clone();
            var findings: tree.Findings = .{ .arena = s.arena };
            try held.apply(patch.name, changes, .left_out, &findings);
            if (!findings.isExact()) {
                const stopped: Stopped = .{ .name = patch.name, .why = try std.mem.concat(s.arena, []const u8, &.{ findings.moved.items, findings.lines.items }) };
                if (old_after) |then| {
                    held = try s.merged(&old_before.?, &then, &new_before, patch.name, changes) orelse return stopped; // safe: the tree after it is of the one before
                } else if (findings.first != null) return stopped;
                if (std.mem.eql(u8, &try s.digestOf(&held, .all), &try s.digestOf(&new_before, .all))) return .{ .name = patch.name, .why = try s.arena.dupe([]const u8, &.{"the edited tree has all of its change already: delete the patch"}) };
                var composed = try s.compose(patch.name, patch, &new_before, &held);
                if (old_after == null) composed.moved = findings.moved.items;
                try written.append(s.arena, composed);
            }
            old_before = old_after;
            new_before = held;
        }
        return null;
    }

    /// The tree `before` with `changes` applied, each where it says, or null when they do not.
    fn applied(s: *const Session, before: Tree, name: []const u8, changes: []const series.Change) Error!?Tree {
        var t = try before.clone();
        var findings: tree.Findings = .{ .arena = s.arena };
        try t.apply(name, changes, .left_out, &findings);
        return if (findings.isExact()) t else null;
    }

    /// The change that made `old_after` of `old_before`, made over `new_before` by merging each
    /// file's three texts, or null where they conflict.
    fn merged(s: *const Session, old_before: *const Tree, old_after: *const Tree, new_before: *const Tree, name: []const u8, changes: []const series.Change) Error!?Tree {
        const results = try s.arena.alloc(Tree.Made, changes.len);
        for (changes, results) |change, *made| made.* = try s.mergedChange(old_before, old_after, new_before, change) orelse return null;
        var t = try new_before.clone();
        var findings: tree.Findings = .{ .arena = s.arena };
        try t.settle(name, changes, results, .left_out, &findings);
        return if (findings.first == null) t else null;
    }

    fn mergedChange(s: *const Session, old_before: *const Tree, old_after: *const Tree, new_before: *const Tree, change: series.Change) Error!?Tree.Made {
        const base = if (change.from) |from| old_before.entries.get(from.bytes).? else null; // safe: the change applied to it
        const ours = if (change.from) |from| new_before.entries.get(from.bytes) orelse return null else null;
        const unchanged = base == null or try write.isSame(old_before, base.?, new_before, ours.?); // safe: both are there, or neither
        const to = change.to orelse return if (unchanged) .gone else null;
        const theirs = old_after.entries.get(to.bytes).?; // safe: the change put it there
        const mode = try old_after.modeOf(theirs);
        const text = try old_after.bytesOf(theirs);
        if (unchanged) return .{ .entry = if (mode == .link) .{ .link = text } else .{ .file = .{ .content = .{ .bytes = text }, .executable = mode == .executable } } };
        const was = base.?; // safe: without one it is unchanged
        const now = ours.?; // safe: as above
        if (theirs == .link or was == .link or now == .link or change.binary != null) return null;
        const merge = try parallax.merge.mergeAlloc(s.arena, try old_before.bytesOf(was), try new_before.bytesOf(now), text, .{});
        if (merge.conflicts != 0) return null;
        const old_mode = try old_before.modeOf(was);
        const new_mode = if (mode == old_mode) try new_before.modeOf(now) else mode;
        return .{ .entry = .{ .file = .{ .content = .{ .bytes = merge.bytes }, .executable = new_mode == .executable } } };
    }

    /// The patch `name` that makes `after` of `before`, with the words around it that `old` has,
    /// and applied again to prove it.
    fn compose(s: *const Session, name: []const u8, old: ?tree.Read, before: *const Tree, after: *const Tree) Error!Written {
        const frame: Frame = if (old) |patch| try .of(s.arena, patch.text) else try .new(s.arena, name);
        if (frame.mails > 1) return s.refuse(error.BadPatchName, "{s} holds {d} mails: a patch written anew is one commit's, so give each a file of its own", .{ name, frame.mails });
        const known: []const series.Change = if (old) |patch| switch (patch.outcome) {
            .patch => |read| read.changes,
            .refused => &.{},
        } else &.{};
        var out: Io.Writer.Allocating = .init(s.arena);
        try out.writer.writeAll(frame.head);
        const files = write.write(s.arena, &out.writer, before, after, known) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.InputTooLarge => return s.refuse(err, "{s}: a file has more lines than a diff is taken of", .{name}),
            else => |e| return e,
        };
        try out.writer.writeAll(frame.tail);
        const text = out.written();

        var why: series.Diagnostic = .{};
        const patch = series.read(s.arena, .init(text), &why) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return s.refuse(error.PatchNotExact, "{s}: what was written is no patch: {s}", .{ name, why.message }),
        };
        const back = try s.applied(before.*, name, patch.changes) orelse return s.refuse(error.PatchNotExact, "{s}: what was written does not apply to the tree it was written over", .{name});
        if (!std.mem.eql(u8, &try s.digestOf(&back, .all), &try s.digestOf(after, .all))) return s.refuse(error.PatchNotExact, "{s}: what was written does not make the edited tree", .{name});
        return .{ .name = name, .text = text, .files = files };
    }

    /// Puts the patches `written` in the series and `record` beside the tree, all or none: until
    /// the folder that holds them has its last name the series is as it was, and from then on
    /// `finish` has all it needs.
    fn publish(s: *const Session, written: []const Written, record: Record) Error!void {
        const folder = s.folder.get();
        {
            errdefer tree.explain(s.gpa, s.diagnostic, "the renewed patches cannot be written in {s}", .{s.folder_name});
            var out = try folder.createDirPathOpen(s.io, writing_path, .{});
            {
                // Closed before it is renamed: Windows renames no folder that is open.
                defer out.close(s.io);
                for (written) |patch| try out.writeFile(s.io, .{ .sub_path = patch.name, .data = patch.text });
                try out.writeFile(s.io, .{ .sub_path = record_path, .data = try s.textOf(record) });
            }
            try folder.rename(writing_path, folder, written_path, s.io);
        }
        _ = try s.place();
    }

    /// Finishes what an earlier `renew` was stopped in: the patches it had all written are moved
    /// into the series, and what it had written of others is dropped.
    fn finish(s: *const Session) Error!void {
        try s.folder.get().deleteTree(s.io, writing_path);
        if (try s.place()) try s.says.writeAll("a renewing that was cut short is finished: its patches are in the series\n");
    }

    /// Moves the renewed patches into the series, each whole over the old one, and then their
    /// record. False when there are none.
    fn place(s: *const Session) Error!bool {
        const folder = s.folder.get();
        var names: std.ArrayList([]const u8) = .empty;
        {
            var from = folder.openDir(s.io, written_path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => |e| return e,
            };
            defer from.close(s.io);
            var entries = from.iterate();
            while (try entries.next(s.io)) |entry| {
                if (std.mem.eql(u8, entry.name, record_path)) continue;
                if (!isPatchName(entry.name)) return s.refuse(error.BadPatchName, "{f} in {s}/{s} is no patch: delete it", .{ naming.shown(entry.name), s.folder_name, written_path });
                try names.append(s.arena, try s.arena.dupe(u8, entry.name));
            }
            for (try write.sorted(s.arena, names.items)) |name| {
                errdefer tree.explain(s.gpa, s.diagnostic, "{s} is written, and cannot be put in the series: the next edit or renew puts it there", .{name});
                try from.rename(name, s.patches.get(), name, s.io);
            }
            from.rename(record_path, folder, record_path, s.io) catch |err| switch (err) {
                // Moved before what stopped the last one.
                error.FileNotFound => {},
                else => |e| return e,
            };
        }
        try folder.deleteTree(s.io, written_path);
        return true;
    }
};

/// The words around a patch's diff.
const Frame = struct {
    /// Up to the first file's change: a mail's headers and message, or what a bare diff has there.
    head: []const u8,
    /// The signature below the last hunk.
    tail: []const u8,
    mails: usize = 1,

    /// The frame of a patch that is there, without the diffstat of its diff.
    fn of(arena: Allocator, text: []const u8) Allocator.Error!Frame {
        const layout = series.layoutOf(text);
        return .{ .head = try withoutStat(arena, text[0..layout.diff]), .tail = signature(text[layout.diff..]), .mails = layout.mails };
    }

    /// A mail with its subject by the patch's name and nothing of who or when: the same on
    /// every machine, and its maintainer's to fill in.
    fn new(arena: Allocator, name: []const u8) Allocator.Error!Frame {
        const words = std.mem.trimStart(u8, std.mem.cutSuffix(u8, name, ".patch") orelse name, "0123456789-_");
        const subject = try arena.dupe(u8, words);
        std.mem.replaceScalar(u8, subject, '-', ' ');
        const commit: [40]u8 = @splat('0');
        return .{ .head = try arena.print("From {s} Mon Sep 17 00:00:00 2001\nSubject: [PATCH] {s}\n\n---\n\n", .{ &commit, subject }), .tail = "" };
    }

    /// `head` without a diffstat below its last `---`: lines led by a space, one of which says
    /// how many files changed.
    fn withoutStat(arena: Allocator, head: []const u8) Allocator.Error![]const u8 {
        var notes = head.len;
        var rest = head;
        while (rest.len != 0) {
            const line, const next = series.cutLine(rest);
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " \r"), "---")) notes = head.len - next.len;
            rest = next;
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, head[0..notes]);
        rest = head[notes..];
        while (rest.len != 0) {
            var block = rest;
            var stat = false;
            while (block.len != 0 and block[0] == ' ') {
                const line, const next = series.cutLine(block);
                stat = stat or isSummary(line);
                block = next;
            }
            const len = rest.len - block.len;
            if (!stat) try out.appendSlice(arena, rest[0..len]);
            // The empty line that set it apart below goes with it when one above does.
            if (stat and std.mem.endsWith(u8, out.items, "\n\n") and std.mem.startsWith(u8, block, "\n")) block = block[1..];
            const next = series.cutLine(block)[1];
            try out.appendSlice(arena, block[0 .. block.len - next.len]);
            rest = next;
        }
        return out.items;
    }

    /// Whether `line` is ` 2 files changed, …`.
    fn isSummary(line: []const u8) bool {
        const count, const rest = std.mem.cutScalar(u8, line[1..], ' ') orelse return false;
        if (count.len == 0) return false;
        for (count) |c| if (!std.ascii.isDigit(c)) return false;
        return std.mem.startsWith(u8, rest, "file changed") or std.mem.startsWith(u8, rest, "files changed");
    }

    /// The signature `text` ends with, from its `-- ` line on, or nothing. A hunk that ends with
    /// a removed line `- ` looks like one but for the line after it, which a hunk's sign leads.
    fn signature(text: []const u8) []const u8 {
        const whole = std.mem.trimEnd(u8, text, "\r\n");
        const last = (std.mem.findScalarLast(u8, whole, '\n') orelse return "") + 1;
        if (last == whole.len or std.mem.findScalar(u8, " +-\\", whole[last]) != null) return "";
        const above = whole[0 .. last - 1];
        const from = if (std.mem.findScalarLast(u8, above, '\n')) |newline| newline + 1 else 0;
        return if (std.mem.eql(u8, std.mem.trimEnd(u8, above[from..], " \r"), "--")) text[from..] else "";
    }
};

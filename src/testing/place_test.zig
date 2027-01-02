//! The output folder: made the patched tree from whatever it held, by one program or by several
//! at once, with nothing gone or cut short for whoever reads it meanwhile.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const place = @import("../place.zig");
const tree = @import("../tree.zig");
const testing = std.testing;
const expect = shakedown.expect;
const Io = std.Io;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,

    fn init() !Fixture {
        const tmp = testing.tmpDir(.{ .iterate = true });
        try tmp.dir.createDirPath(testing.io, "upstream");
        return .{ .arena = .init(testing.allocator), .tmp = tmp };
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn write(f: *Fixture, path: []const u8, data: []const u8) !void {
        if (Io.Dir.path.dirname(path)) |parent| try f.tmp.dir.createDirPath(testing.io, parent);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(f: *Fixture, path: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(testing.io, path, f.arena.allocator(), .limited(1 << 20));
    }

    /// Makes `out` the upstream's tree with the patches at `patches`.
    fn at(f: *Fixture, io: Io, out: []const u8, patches: []const []const u8, diagnostic: *tree.Diagnostic) !void {
        var upstream = try f.tmp.dir.openDir(testing.io, "upstream", .{ .iterate = true });
        defer upstream.close(testing.io);
        try place.at(io, testing.allocator, f.tmp.dir, upstream, out, patches, diagnostic);
    }

    fn make(f: *Fixture, out: []const u8) !void {
        var diagnostic: tree.Diagnostic = .{};
        defer testing.allocator.free(diagnostic.message);
        errdefer std.debug.print("{s}\n", .{diagnostic.message});
        try f.at(testing.io, out, &.{}, &diagnostic);
    }

    /// Every entry of the folder `path`: its path, its kind, whether its owner may run it, and
    /// its bytes or its target, by the paths' order.
    fn listing(f: *Fixture, path: []const u8) ![]const u8 {
        const a = f.arena.allocator();
        var lines: std.ArrayList([]const u8) = .empty;
        var dir = try f.tmp.dir.openDir(testing.io, path, .{ .iterate = true });
        defer dir.close(testing.io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(testing.io)) |entry| {
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const holds: []const u8 = switch (entry.kind) {
                .file => try entry.dir.readFileAlloc(testing.io, entry.basename, a, .limited(1 << 20)),
                .sym_link => buffer[0..try entry.dir.readLink(testing.io, entry.basename, &buffer)],
                else => "",
            };
            const runs = Io.File.Permissions.has_executable_bit and entry.kind == .file and (try entry.dir.statFile(testing.io, entry.basename, .{})).permissions.toMode() & 0o100 != 0;
            try lines.append(a, try a.print("{s} {t} {} {s}\n", .{ entry.path, entry.kind, runs, holds }));
        }
        std.mem.sort([]const u8, lines.items, {}, struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lessThan);
        return std.mem.concat(a, u8, lines.items);
    }

    /// Nothing but these stands beside the output: no program's own folder is left.
    fn expectBeside(f: *Fixture, names: []const []const u8) !void {
        var entries = f.tmp.dir.iterate();
        next: while (try entries.next(testing.io)) |entry| {
            for (names) |name| if (std.mem.eql(u8, name, entry.name)) continue :next;
            std.debug.print("left beside the output: {s}\n", .{entry.name});
            return error.LeftBeside;
        }
    }
};

test "a folder that holds another tree becomes exactly the new one, whatever stands where" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/same.c", "same\n");
    try f.write("upstream/changed.c", "new\n");
    try f.write("upstream/longer.c", "one\ntwo\n");
    try f.write("upstream/new/deep/n.h", "n\n");
    try f.write("upstream/now_file", "a file\n");
    try f.write("upstream/now_dir/in/d.h", "d\n");
    try f.write("out/same.c", "same\n");
    try f.write("out/changed.c", "old\n");
    try f.write("out/longer.c", "one\n");
    try f.write("out/gone.c", "gone\n");
    try f.write("out/gone/deep/g.h", "g\n");
    try f.write("out/now_file/was/x.h", "x\n");
    try f.write("out/now_file/y.h", "y\n");
    try f.write("out/now_dir/in", "a file\n");
    if (Io.File.Permissions.has_executable_bit) {
        try f.write("upstream/configure", "#!run\n");
        try f.write("out/configure", "#!run\n");
        try f.tmp.dir.setFilePermissions(testing.io, "out/configure", .fromMode(0o644), .{});
    }
    // Windows makes a link only for a privileged user.
    if (builtin.target.os.tag != .windows) {
        for ([_][2][]const u8{ .{ "same.c", "upstream/link.c" }, .{ "new", "upstream/linked" }, .{ "changed.c", "out/link.c" }, .{ "same.c", "out/now_link" }, .{ "same.c", "upstream/now_link" }, .{ "gone", "out/away" } }) |link|
            try f.tmp.dir.symLink(testing.io, link[0], link[1], .{});
        try f.write("out/linked/deep/n.h", "a file where the tree reaches one through a link\n");
        // A link where the tree has a file, and one where it has a directory.
        try f.write("upstream/was_link.c", "a file\n");
        try f.write("upstream/was_linked/w.h", "w\n");
        try f.tmp.dir.symLink(testing.io, "same.c", "out/was_link.c", .{});
        try f.tmp.dir.symLink(testing.io, "gone", "out/was_linked", .{});
    }
    try f.make("fresh");
    try f.make("out");
    try testing.expectEqualStrings(try f.listing("fresh"), try f.listing("out"));
    try testing.expectEqualStrings("n\n", try f.read("fresh/new/deep/n.h"));
    try f.expectBeside(&.{ "upstream", "fresh", "out" });
}

test "a file that is right already is not touched: its time and its identity stay" {
    var f: Fixture = try .init();
    defer f.deinit();
    const paths = [_][]const u8{ "a.c", "in/b.h", "in/deep/empty.h", "changed.c" };
    for (paths) |path| try f.write(try f.arena.allocator().print("upstream/{s}", .{path}), if (std.mem.endsWith(u8, path, "empty.h")) "" else path);
    try f.make("out");
    var before: [paths.len]Io.File.Stat = undefined;
    // A time no file made now has.
    const then: Io.Timestamp = .fromNanoseconds(1_000_000_000 * std.time.ns_per_s);
    for (paths, &before) |path, *stat| {
        const name = try f.arena.allocator().print("out/{s}", .{path});
        // By an open file: std sets no time by a path on Windows.
        const file = try f.tmp.dir.openFile(testing.io, name, .{ .mode = .write_only });
        defer file.close(testing.io);
        try file.setTimestamps(testing.io, .{ .modify_timestamp = .init(then) });
        stat.* = try f.tmp.dir.statFile(testing.io, name, .{});
    }
    try f.write("upstream/changed.c", "changed.d");
    try f.make("out");
    for (paths, before) |path, stat| {
        const now = try f.tmp.dir.statFile(testing.io, try f.arena.allocator().print("out/{s}", .{path}), .{});
        const kept = now.inode == stat.inode and now.mtime.nanoseconds == stat.mtime.nanoseconds;
        try expect.equal(!std.mem.eql(u8, path, "changed.c"), kept);
    }
    try testing.expectEqualStrings("changed.d", try f.read("out/changed.c"));
}

test "a name that differs in its case alone is the file system's to tell apart, and its file is there" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/inc/foo.h", "int f(void);\n");
    try f.write("out/Inc/Foo.h", "int f(void);\n");
    try f.write("out/Inc/Old.h", "old\n");
    try f.make("out");
    try testing.expectEqualStrings("int f(void);\n", try f.read("out/inc/foo.h"));
    try testing.expectError(error.FileNotFound, f.read("out/Inc/Old.h"));
}

/// Files enough that a program that made the folder anew would leave it without some for a
/// while, each long enough to be found cut short.
const Crowd = struct {
    const count = 48;
    const len = 48 * 1024;

    fn name(buffer: []u8, i: usize) []const u8 {
        return std.mem.print(buffer, "d{d}/f{d}.c", .{ i % 6, i }) catch unreachable; // safe: two short numbers
    }

    fn fill(f: *Fixture, letter: u8) !void {
        const text = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(text);
        @memset(text, letter);
        var buffer: [32]u8 = undefined;
        for (0..count) |i| try f.write(try f.arena.allocator().print("upstream/{s}", .{name(&buffer, i)}), text);
    }

    /// Reads every file of `out` until `done`, each of which must be whole: `len` of one of
    /// `letters`.
    fn read(dir: Io.Dir, letters: []const u8, done: *const std.atomic.Value(bool)) anyerror!void {
        const text = try testing.allocator.alloc(u8, len + 1);
        defer testing.allocator.free(text);
        while (true) {
            // Once more after the last program is done.
            const last = done.load(.acquire);
            for (0..count) |i| {
                var buffer: [32]u8 = undefined;
                const got = dir.readFile(testing.io, name(&buffer, i), text) catch |err| {
                    std.debug.print("{s}: {t}\n", .{ name(&buffer, i), err });
                    return error.NotThere;
                };
                if (got.len != len) return error.CutShort;
                if (std.mem.findScalar(u8, letters, got[0]) == null or std.mem.findNone(u8, got, got[0..1]) != null) return error.NotWhole;
            }
            if (last) return;
        }
    }

    /// Several programs at once, each making `out` a few times.
    fn write(f: *Fixture) !void {
        var writers: [4]Io.Future(anyerror!void) = undefined;
        var begun: usize = 0;
        defer for (writers[0..begun]) |*writer| writer.cancel(testing.io) catch {}; // each result was looked at, or an earlier one failed
        while (begun < writers.len) : (begun += 1) writers[begun] = try testing.io.concurrent(struct {
            fn one(fixture: *Fixture) anyerror!void {
                for (0..4) |_| try fixture.make("out");
            }
        }.one, .{f});
        for (&writers) |*writer| try writer.await(testing.io);
    }
};

test "several programs make one folder at once: each ends well, and the tree is whole" {
    var f: Fixture = try .init();
    defer f.deinit();
    try Crowd.fill(&f, 'a');
    try Crowd.write(&f);
    try f.make("fresh");
    try testing.expect(std.mem.eql(u8, try f.listing("fresh"), try f.listing("out")));
    // From another tree, with a directory where each program wants a file, and the reverse.
    try Crowd.fill(&f, 'b');
    try f.write("upstream/x", "a file\n");
    try f.write("upstream/y/y.h", "y\n");
    try f.write("out/x/deep/x.h", "x\n");
    try f.write("out/y", "a file\n");
    try Crowd.write(&f);
    try f.make("fresh");
    try testing.expect(std.mem.eql(u8, try f.listing("fresh"), try f.listing("out")));
    try f.expectBeside(&.{ "upstream", "fresh", "out" });
}

test "whoever reads the folder while several programs make it finds every file, and finds it whole" {
    var f: Fixture = try .init();
    defer f.deinit();
    try Crowd.fill(&f, 'a');
    try f.make("out");
    var out = try f.tmp.dir.openDir(testing.io, "out", .{});
    defer out.close(testing.io);
    // First over the same tree. Then over an older one, whose files are replaced: Windows may
    // refuse that of a file that is being read, and has no `--fuzz`, the one build it happens in.
    for ([_][]const u8{ "a", "ab" }) |letters| {
        if (letters.len == 2) {
            if (builtin.target.os.tag == .windows) continue;
            try Crowd.fill(&f, 'b');
        }
        var done: std.atomic.Value(bool) = .init(false);
        var reading = try testing.io.concurrent(Crowd.read, .{ out, letters, &done });
        const written = Crowd.write(&f);
        done.store(true, .release);
        try reading.await(testing.io);
        try written;
    }
}

test "a refused patch leaves the folder as it was, and nothing beside it" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.c", "one\n");
    try f.make("out");
    const before = try f.listing("out");
    try f.write("upstream/a.c", "two\n");
    try f.write("0001.patch", "--- a/a.c\n+++ b/a.c\n@@ -1 +1 @@\n-one\n+three\n");
    const patch = try f.tmp.dir.realPathFileAlloc(testing.io, "0001.patch", f.arena.allocator());
    var diagnostic: tree.Diagnostic = .{};
    defer testing.allocator.free(diagnostic.message);
    try expect.failure(error.HunkFailed, f.at(testing.io, "out", &.{patch}, &diagnostic));
    try testing.expectEqualStrings(before, try f.listing("out"));
    try f.expectBeside(&.{ "upstream", "out", "0001.patch" });
}

test "a fault while the tree is put in place is returned and names what it was at, and nothing is left beside" {
    const faults = [_]struct { std.meta.Elem(@FieldType(shakedown.FaultIo.Options, "plan")), []const u8 }{
        .{ .{ .at = .{ .nth = .{ .call = .dirRenamePreserve, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } }, "new.c cannot be put in the patched tree" },
        .{ .{ .at = .{ .nth = .{ .call = .dirRename, .n = 1, .path = .{ .exact = "out/changed.c" } } }, .fault = .{ .fail = error.AccessDenied } }, "changed.c cannot be put in the patched tree" },
        .{ .{ .at = .{ .nth = .{ .call = .dirRenamePreserve, .n = 1 } }, .fault = .{ .fail = error.Canceled } }, "new.c cannot be put in the patched tree" },
    };
    for (faults) |fault| {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("upstream/changed.c", "new\n");
        try f.write("upstream/new.c", "new\n");
        try f.write("out/changed.c", "old\n");
        const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{fault[0]} });
        defer fio.deinit();
        var diagnostic: tree.Diagnostic = .{};
        defer testing.allocator.free(diagnostic.message);
        try expect.failure(fault[0].fault.fail, f.at(fio.io(), "out", &.{}, &diagnostic));
        try testing.expectEqualStrings(fault[1], diagnostic.message);
        try f.expectBeside(&.{ "upstream", "out" });
    }
}

test "what is refused because it is being deleted is asked for again, however often; what is refused for four seconds is an error" {
    // Linux and the BSDs say what became of a name, so there the same answers are errors at once.
    // So does macOS of a directory that is not empty.
    const calls = [_]struct { shakedown.IoCall, []const u8, anyerror }{
        .{ .dirOpenDir, "out/x", error.Unexpected },
        .{ .dirRead, "out/x", error.Unexpected },
        .{ .dirDeleteFile, "out/x/deep/x.h", error.Unexpected },
        .{ .dirDeleteFile, "out/gone.c", error.Unexpected },
        .{ .dirDeleteDir, "out/x/deep", error.Unexpected },
        .{ .dirDeleteDir, "out/x", error.DirNotEmpty },
        .{ .dirStatFile, "out/x", error.Unexpected },
    };
    for (calls) |call| for ([_]u32{ 1, 2, 3, 0 }) |times| {
        errdefer std.debug.print("{t} of {s}, {d} times\n", .{ call[0], call[1], times });
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("upstream/x", "a file\n");
        try f.write("out/x/deep/x.h", "x\n");
        try f.write("out/gone.c", "gone\n");
        // Its time moves by the pauses alone.
        var clock: shakedown.Clock = .init(testing.io, .{ .advance = .{ .auto = .{} } });
        const began = clock.read(.awake);
        const fio = try shakedown.FaultIo.init(testing.allocator, clock.io(), .{ .plan = &.{
            .{ .at = .{ .nth = .{ .call = call[0], .n = 1, .path = .{ .exact = call[1] } } }, .fault = .{ .fail = call[2] }, .times = times },
        } });
        defer fio.deinit();
        var diagnostic: tree.Diagnostic = .{};
        defer testing.allocator.free(diagnostic.message);
        const made = f.at(fio.io(), "out", &.{}, &diagnostic);
        const again = builtin.target.os.tag == .windows or (builtin.target.os.tag.isDarwin() and call[2] == error.Unexpected);
        const waited = began.durationTo(clock.read(.awake)).toMilliseconds();
        try testing.expect(if (!again) waited == 0 else if (times == 0) waited >= 4_000 else waited < 100);
        if (again and times != 0) {
            try made;
            try testing.expectEqualStrings("x file false a file\n\n", try f.listing("out"));
        } else try expect.failure(call[2], made);
        try f.expectBeside(&.{ "upstream", "out" });
    };
}

/// A file another program is deleting the way that leaves its name until the last handle closes.
const Deleting = struct {
    const w = std.os.windows;

    fn begin(dir: Io.Dir, comptime name: []const u8) !w.HANDLE {
        var handle: w.HANDLE = undefined;
        var block: w.IO_STATUS_BLOCK = undefined;
        var wide: w.UNICODE_STRING = .init(std.unicode.wtf8ToWtf16LeStringLiteral(name));
        const opened = w.ntdll.NtCreateFile(
            &handle,
            .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true }, .SYNCHRONIZE = true } },
            &.{ .RootDirectory = dir.handle, .ObjectName = &wide },
            &block,
            null,
            .{},
            .VALID_FLAGS,
            .OPEN,
            .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
            null,
            0,
        );
        if (opened != .SUCCESS) return w.unexpectedStatus(opened);
        errdefer w.CloseHandle(handle);
        var deletes: w.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
        const marked = w.ntdll.NtSetInformationFile(handle, &block, &deletes, @sizeOf(w.FILE.DISPOSITION.INFORMATION), .Disposition);
        if (marked != .SUCCESS) return w.unexpectedStatus(marked);
        return handle;
    }

    /// Ends one after the other, each a while after the one before.
    fn end(handles: [2]w.HANDLE) void {
        for (handles) |handle| {
            testing.io.sleep(.fromMilliseconds(200), .awake) catch {}; // canceled, it ends at once
            w.CloseHandle(handle);
        }
    }
};

test "a directory is deleted once each of two files in it, which other programs are deleting, is gone" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    for ([_][]const u8{ "x/a.h", "x/b.h", "x/c.h" }) |path| try f.write(path, path);
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    {
        const first = try Deleting.begin(f.tmp.dir, "x\\a.h");
        const second = Deleting.begin(f.tmp.dir, "x\\b.h") catch |err| {
            Deleting.w.CloseHandle(first);
            return err;
        };
        var ending = testing.io.concurrent(Deleting.end, .{.{ first, second }}) catch |err| {
            Deleting.w.CloseHandle(first);
            Deleting.w.CloseHandle(second);
            return err;
        };
        defer ending.await(testing.io);
        try place.delete(fio.io(), f.arena.allocator(), f.tmp.dir, .{ .path = "x", .kind = .directory });
    }
    // Refused while the two were there, and deleted after.
    try testing.expectEqual(2, fio.count(.dirDeleteDir));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "x", .{}));
}

test "several programs take the same directories of another build away at once" {
    for (0..50) |_| {
        var f: Fixture = try .init();
        defer f.deinit();
        for ([_][]const u8{ "upstream/x", "upstream/y/y.h", "out/x/deep/x.h", "out/y", "out/z/deep/er/z.h", "out/w/w.h" }) |path| try f.write(path, path);
        try Crowd.write(&f);
        try f.make("fresh");
        try testing.expectEqualStrings(try f.listing("fresh"), try f.listing("out"));
        try f.expectBeside(&.{ "upstream", "fresh", "out" });
    }
}

test "a link to a directory, from another build, is taken away, and what it leads to stays" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/now_file", "a file\n");
    try f.write("upstream/now_dir/d.h", "d\n");
    try f.write("real/r.h", "r\n");
    try f.tmp.dir.createDirPath(testing.io, "out");
    for ([_][]const u8{ "out/gone", "out/now_file", "out/now_dir" }) |path|
        f.tmp.dir.symLink(testing.io, "../real", path, .{ .is_directory = true }) catch |err| {
            // Windows makes a link only for a privileged user.
            if (builtin.target.os.tag == .windows and (err == error.AccessDenied or err == error.PermissionDenied)) return error.SkipZigTest;
            return err;
        };
    try f.make("fresh");
    try f.make("out");
    try testing.expectEqualStrings(try f.listing("fresh"), try f.listing("out"));
    try testing.expectEqualStrings("r\n", try f.read("real/r.h"));
    try f.expectBeside(&.{ "upstream", "fresh", "out", "real" });
}

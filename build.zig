const std = @import("std");

/// What a project that depends on retrofit builds: the `retrofit` program, which
/// `patched` runs on the build's host. A package's own build calls `patched`, and
/// `editing` for the steps its maintainer makes patches with; the tests and the
/// gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    b.installArtifact(b.addExecutable(.{ .name = "retrofit", .root_module = program(b, b, "src/main.zig", target, optimize) }));
}

/// `upstream`'s tree with a package's own patches applied: every file in the directory
/// `patches`, each a `.patch` as `git format-patch` writes it, in the byte order of
/// their names (`0001-…`, `0002-…`), each hunk exactly where it says, or the build
/// fails naming every patch, file and hunk that does not apply. The upstream's hash pin proves the
/// upstream, and the tree this gives is the one the package compiles: upstream plus
/// exactly those patches. `b` is the build of the package that names retrofit a
/// dependency; the patches directory must exist when that build is configured, and a
/// file added to it, renamed or removed configures the build again.
pub fn patched(b: *std.Build, upstream: std.Build.LazyPath, patches: std.Build.LazyPath) std.Build.LazyPath {
    const self = b.dependencyFromBuildZig(@This(), .{});
    const exe = b.addExecutable(.{ .name = "retrofit", .root_module = program(b, self.builder, "src/main.zig", b.graph.host, .safe) });
    const run = b.addRunArtifact(exe);
    run.addDirectoryArg2(upstream, .{});
    // An upstream another step makes is named by its content already. One that cannot be
    // read is the program's to refuse, and the next build looks again.
    if (upstream != .generated) inputs(b, run, upstream) catch b.graph.poisonCache();
    const tree = run.addOutputDirectoryArg2("patched", .{});
    // The series is named by its directory and its patches' names, and each patch is an input
    // by its content. Under `--fuzz` the output's folder is named by the step's strings and
    // directories alone: two series over one upstream, given as files, shared one.
    run.addDirectoryArg2(patches, .{});
    const names = list(b, patches) catch |err| {
        // A directory that cannot be read cannot be declared either: the next build looks again.
        b.graph.poisonCache();
        run.step.dependOn(&b.addFail(b.fmt("retrofit: the patches directory could not be read when the build was configured: {t}", .{err})).step);
        return tree;
    };
    b.dependOnDirectoryContents(watched(b, patches));
    for (names) |name| {
        if (!std.mem.endsWith(u8, name, ".patch")) {
            run.step.dependOn(&b.addFail(b.fmt("retrofit: {s} in the patches directory is no .patch: it holds the series alone, every file applied", .{name})).step);
            continue;
        }
        run.addArg(name);
        run.addFileInput(patches.path(b, name));
    }
    return tree;
}

/// The two steps a maintainer makes and renews the patches of a series with. Each does
/// nothing until the build that asked for them names it (`b.step`) and it is asked for.
pub const Editing = struct {
    /// Lays out the upstream with the series applied up to the patch named after `--`,
    /// which may be a new one, in `tree` in the folder: `zig build edit -- 0002-why.patch`.
    /// With none named it is the first patch that does not apply. Its hunks whose lines only
    /// moved are put where they stand, and others that do not apply left out: both are printed.
    edit: *std.Build.Step,
    /// Writes the patch laid out as what makes the folder's tree, its message kept, and
    /// after it each patch the change moves: into the series together, or none of them.
    renew: *std.Build.Step,
};

/// The steps that edit the series `patched(b, upstream, patches)` applies. `folder` is one of
/// the package's own that holds the tree being edited: keep it out of the repository.
pub fn editing(b: *std.Build, upstream: std.Build.LazyPath, patches: std.Build.LazyPath, folder: std.Build.LazyPath) Editing {
    const self = b.dependencyFromBuildZig(@This(), .{});
    const exe = b.addExecutable(.{ .name = "retrofit-edit", .root_module = program(b, self.builder, "src/edit.zig", b.graph.host, .safe) });
    var steps: [2]*std.Build.Step = undefined;
    for (&steps, [_][]const u8{ "edit", "renew" }) |*step, verb| {
        const run = b.addRunArtifact(exe);
        run.addArg(verb);
        for ([_]std.Build.LazyPath{ upstream, patches, folder }) |directory| run.addDirectoryArg2(directory, .{});
        // What it writes is the maintainer's, and no output of the build's.
        run.has_side_effects = true;
        run.stdio = .inherit;
        run.addPassthruArgs();
        step.* = &run.step;
    }
    return .{ .edit = steps[0], .renew = steps[1] };
}

/// The program at `root` from `package`'s sources, built in `b`, with aegis and parallax.
fn program(b: *std.Build, package: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize) *std.Build.Module {
    return b.createModule(.{ .root_source_file = package.path(root), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "aegis", .module = package.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
        .{ .name = "parallax", .module = package.dependency("parallax", .{ .target = target, .optimize = optimize }).module("parallax") },
    } });
}

/// Makes every file and link of `upstream` an input of `run`, and every directory of it one of
/// the configuration, so a tree edited in place (a path dependency, a fork) is patched again.
/// A directory argument alone is an input by its path, not by what it holds.
fn inputs(b: *std.Build, run: *std.Build.Step.Run, upstream: std.Build.LazyPath) !void {
    const io = b.graph.io;
    var dir = try open(b, upstream);
    defer dir.close(io);
    // Each directory's path, and whether it holds a link.
    var directories: std.array_hash_map.String(bool) = .empty;
    try directories.put(b.allocator, "", false);
    var links: std.ArrayList(u8) = .empty;
    var walker = try dir.walkSelectively(b.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |found| {
        var entry = found;
        // Some file systems list an entry without its kind.
        if (entry.kind == .unknown) entry.kind = (try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false })).kind;
        switch (entry.kind) {
            .directory => {
                try directories.put(b.allocator, b.graph.dupeString(entry.path), false);
                try walker.enter(io, entry);
            },
            .file => run.addFileInput(upstream.path(b, entry.path)),
            .sym_link => {
                var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const target = buffer[0..try entry.dir.readLink(io, entry.basename, &buffer)];
                try links.print(b.allocator, "{s}\x00{s}\x00", .{ entry.path, target });
                try directories.put(b.allocator, std.Io.Dir.path.dirname(entry.path) orelse "", true);
            },
            else => {}, // the program refuses it by name
        }
    }
    for (directories.keys(), directories.values()) |path, holds_link| {
        const directory = watched(b, if (path.len == 0) upstream else upstream.path(b, path));
        // A link made again with another target leaves the listing as it was, but not the
        // directory's time.
        if (holds_link) b.dependOnDirectoryMetadata(directory) else b.dependOnDirectoryContents(directory);
    }
    // A link is no file to hash: a file that says where each one leads is.
    if (links.items.len != 0) run.addFileInput(b.addWriteFiles().add("links", links.items));
}

/// The names in the directory `patches`, in byte order.
fn list(b: *std.Build, patches: std.Build.LazyPath) ![]const []const u8 {
    const io = b.graph.io;
    var dir = try open(b, patches);
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| try names.append(b.allocator, b.graph.dupeString(entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lessThan);
    return names.items;
}

/// Opens a directory read as the build is configured: one of a package's sources, not a
/// generated one.
fn open(b: *std.Build, directory: std.Build.LazyPath) !std.Io.Dir {
    const io = b.graph.io;
    const options: std.Io.Dir.OpenOptions = .{ .iterate = true };
    return switch (directory) {
        .src_path => |source| source.owner.root.openDir(io, orDot(source.sub_path), options),
        .dependency => |found| found.dependency.builder.root.openDir(io, orDot(found.sub_path), options),
        .cwd_relative => |path| std.Io.Dir.cwd().openDir(io, path, options),
        .relative => |relative| if (relative.base == .cwd) std.Io.Dir.cwd().openDir(io, orDot(relative.sub_path), options) else error.NotSourceDirectory,
        .generated => error.NotSourceDirectory,
    };
}

/// `directory` as the configuration watches it: by its path from the working directory. Zig 0.17
/// looks for a watched directory of a fetched package below the build file's own directory, and
/// for every other path of that package below the working one: a build run from elsewhere (`zig
/// build --build-file`, or bay) failed as `FileSystemFailure`.
fn watched(b: *std.Build, directory: std.Build.LazyPath) std.Build.LazyPath {
    const root, const sub_path = switch (directory) {
        .src_path => |source| .{ source.owner.root, source.sub_path },
        .dependency => |found| .{ found.dependency.builder.root, found.sub_path },
        .cwd_relative, .relative, .generated => return directory,
    };
    const path = root.join(b.allocator, sub_path) catch @panic("OOM");
    return b.graph.cwdRelativePath(orDot(path.toString(b.allocator) catch @panic("OOM")));
}

/// A package's root is the empty path, which no directory opens by.
fn orDot(path: []const u8) []const u8 {
    return if (path.len == 0) "." else path;
}

/// What a build through `patched` or `editing` compiles of retrofit.
const package_inputs = [_][]const u8{
    "build.zig",
    "src/binary.zig",
    "src/edit.zig",
    "src/edit/session.zig",
    "src/edit/write.zig",
    "src/hunks.zig",
    "src/input.zig",
    "src/main.zig",
    "src/name.zig",
    "src/place.zig",
    "src/series.zig",
    "src/tree.zig",
};

/// retrofit's development: its tests, a consumer's build through `patched`, and the
/// gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency("retrofit", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const tests = b.addTest(.{
        .name = "retrofit-tests",
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = b.createModule(.{ .root_source_file = p.path("src/tests.zig"), .target = target, .optimize = optimize, .imports = &.{
            .{ .name = "aegis", .module = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
            .{ .name = "parallax", .module = p.dependency("parallax", .{ .target = target, .optimize = optimize }).module("parallax") },
            .{ .name = "shakedown", .module = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown") },
        } }),
    });
    const test_step = b.step("test", "Run the tests and a consumer's build");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const check = b.step("check", "Compile the tests and the program without running them");
    check.dependOn(&tests.step);
    check.dependOn(&package.artifact("retrofit").step);
    check.dependOn(&b.addExecutable(.{ .name = "retrofit-edit", .root_module = program(b, p, "src/edit.zig", target, optimize) }).step);
    const consumer_inputs = [_][]const u8{
        "test/app/build.zig",
        "test/app/build.zig.zon",
        "test/consumer/build.zig",
        "test/consumer/build.zig.zon",
        "test/consumer/main.zig",
        "test/consumer/upstream/lib.c",
        "test/consumer/patches/0001-return-two.patch",
        "test/consumer/patches/0002-add-g.patch",
        "test/consumer/refused/0001-stale.patch",
    } ++ package_inputs;
    // A consumer is built by a Zig of its own, with caches of its own, as a package that
    // depends on retrofit is: its patches applied and the patched upstream run, then a
    // stale patch refused.
    for ([_]struct { patches: []const u8, code: u8, stderr: ?[]const u8 }{
        .{ .patches = "patches", .code = 0, .stderr = null },
        .{ .patches = "refused", .code = 1, .stderr = "retrofit: 0001-stale.patch: lib.c: hunk 1 `@@ -1,3 +1,3 @@` does not apply at line 1: line 2 is `    return 1;`, the patch expects `    return 0;`" },
    }) |case| {
        const consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run" });
        consumer.setCwd(p.path("test/consumer"));
        consumer.addArg(b.fmt("-Dpatches={s}", .{case.patches}));
        consumer.addArg("--cache-dir");
        _ = consumer.addOutputDirectoryArg2("cache", .{});
        consumer.addArg("--prefix");
        _ = consumer.addOutputDirectoryArg2("prefix", .{});
        consumer.expectExitCode(case.code);
        if (case.stderr) |text| consumer.addCheck(.{ .expect_stderr_match = text });
        for (consumer_inputs) |input| consumer.addFileInput(p.path(input));
        test_step.dependOn(&consumer.step);
    }
    // The same from another directory than the project's, as `zig build --build-file` and bay run
    // it: the consumer itself, and a project the consumer is a dependency of.
    for ([_][]const u8{ "test/consumer/build.zig", "test/app/build.zig" }) |project| {
        const elsewhere = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run", "--build-file" });
        elsewhere.setCwd(p.path("."));
        elsewhere.addArg(project);
        elsewhere.addArg("--cache-dir");
        _ = elsewhere.addOutputDirectoryArg2("cache", .{ .make_absolute = true });
        elsewhere.addArg("--prefix");
        _ = elsewhere.addOutputDirectoryArg2("prefix", .{ .make_absolute = true });
        elsewhere.expectExitCode(0);
        for (consumer_inputs) |input| elsewhere.addFileInput(p.path(input));
        test_step.dependOn(&elsewhere.step);
    }
    // The README's example, built and run as a reader's copy of it is.
    const example_inputs = [_][]const u8{
        "examples/greet/build.zig",
        "examples/greet/build.zig.zon",
        "examples/greet/upstream/greet.c",
        "examples/greet/patches/greet/0001-spell-world.patch",
    } ++ package_inputs;
    const example = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run" });
    example.setCwd(p.path("examples/greet"));
    example.addArg("--cache-dir");
    _ = example.addOutputDirectoryArg2("cache", .{});
    example.addArg("--prefix");
    _ = example.addOutputDirectoryArg2("prefix", .{});
    example.expectExitCode(0);
    example.addCheck(.{ .expect_stdout_match = "hello, world" });
    for (example_inputs) |input| example.addFileInput(p.path(input));
    test_step.dependOn(&example.step);
    test_step.dependOn(exampleEdited(b, p, tools, &example_inputs));
    // The program refuses an upstream it cannot open by its path.
    const missing = b.addRunArtifact(b.addExecutable(.{ .name = "retrofit-host", .root_module = program(b, p, "src/main.zig", tools.preflight.toolTarget(b), .safe) }));
    missing.addArg("no-such-upstream");
    _ = missing.addOutputDirectoryArg2("patched", .{});
    missing.addDirectoryArg2(p.path("test/consumer/patches"), .{});
    missing.expectExitCode(1);
    missing.addCheck(.{ .expect_stderr_match = "error: retrofit: the upstream no-such-upstream cannot be opened (FileNotFound)" });
    test_step.dependOn(&missing.step);
    // The same consumer, copied and changed between builds that keep one cache.
    const rebuild = b.addRunArtifact(b.addExecutable(.{ .name = "rebuild", .root_module = b.createModule(.{
        .root_source_file = p.path("test/rebuild.zig"),
        .target = tools.preflight.toolTarget(b),
        .optimize = .safe,
    }) }));
    rebuild.addArg(b.graph.zig_exe);
    rebuild.addDirectoryArg2(p.path("test/consumer"), .{ .make_absolute = true });
    _ = rebuild.addOutputDirectoryArg2("rebuild", .{ .make_absolute = true });
    for (consumer_inputs) |input| rebuild.addFileInput(p.path(input));
    test_step.dependOn(&rebuild.step);
    // One package that is a dependency several times, built under `--fuzz`, which Zig has not on
    // Windows.
    if (b.graph.host.result.os.tag != .windows) {
        const twins = b.addRunArtifact(b.addExecutable(.{ .name = "twins", .root_module = b.createModule(.{
            .root_source_file = p.path("test/twins.zig"),
            .target = tools.preflight.toolTarget(b),
            .optimize = .safe,
        }) }));
        twins.addArg(b.graph.zig_exe);
        twins.addDirectoryArg2(p.path("test/twins"), .{ .make_absolute = true });
        _ = twins.addOutputDirectoryArg2("twins", .{ .make_absolute = true });
        for ([_][]const u8{
            "test/twins/build.zig",
            "test/twins/build.zig.zon",
            "test/twins/fuzz.zig",
            "test/twins/part/build.zig",
            "test/twins/part/build.zig.zon",
            "test/twins/part/main.zig",
            "test/twins/part/two/0001-return-two.patch",
            "test/twins/part/three/0001-return-three.patch",
            "test/consumer/upstream/lib.c",
        } ++ package_inputs) |input| twins.addFileInput(p.path(input));
        test_step.dependOn(&twins.step);
    }
    b.getInstallStep().dependOn(&tests.step);
    tools.preflight.addCi(b, p, .{ .tests = test_step });
}

/// A copy of the README's example whose patch is edited and renewed, and another made after it.
fn exampleEdited(b: *std.Build, p: *std.Build, tools: type, sources: []const []const u8) *std.Build.Step {
    const edit = b.addRunArtifact(b.addExecutable(.{ .name = "edit", .root_module = b.createModule(.{
        .root_source_file = p.path("test/edit.zig"),
        .target = tools.preflight.toolTarget(b),
        .optimize = .safe,
    }) }));
    edit.addArg(b.graph.zig_exe);
    edit.addDirectoryArg2(p.path("examples/greet"), .{ .make_absolute = true });
    _ = edit.addOutputDirectoryArg2("edit", .{ .make_absolute = true });
    for (sources) |source| edit.addFileInput(p.path(source));
    return &edit.step;
}

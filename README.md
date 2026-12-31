# retrofit

A package's own patches over a pinned upstream, applied by its build, exactly.

The upstream (a C library's repository, a set of headers) is a hash-pinned dependency
in `build.zig.zon`, so Zig proves it is the upstream. The package's changes to it are a
`git format-patch` series in a directory of the package. Its build compiles only the
tree retrofit makes from the two: the upstream plus exactly those patches, proven on
every build, with no copy of the upstream to keep in step and no vendor check beside it.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/retrofit#v0.3.0"`. Your `build.zig` imports
it, as below; nothing of it goes into your program.

## Stability

retrofit is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.1 to 0.2), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

<!-- BEGIN GENERATED zig build docs -- use -->
```zig
const std = @import("std");
const retrofit = @import("retrofit");

pub fn build(b: *std.Build) void {
    // The upstream its hash pins, with every patch in `patches/greet` over it.
    const upstream = b.dependency("greet", .{}).path("");
    const greet = retrofit.patched(b, upstream, b.path("patches/greet"));

    // `zig build edit -- 0001-spell-world.patch` lays the patch out in `edit/greet`, and
    // `zig build renew` writes it, and those after it, from what was made of it there.
    const editing = retrofit.editing(b, upstream, b.path("patches/greet"), b.path("edit/greet"));
    b.step("edit", "Lay out a patch of greet to edit").dependOn(editing.edit);
    b.step("renew", "Write the patch of greet that was edited").dependOn(editing.renew);

    const exe = b.addExecutable(.{ .name = "greet", .root_module = b.createModule(.{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    }) });
    exe.root_module.addCSourceFile(.{ .file = greet.path(b, "greet.c") });
    b.installArtifact(exe);
    b.step("run", "Greet").dependOn(&b.addRunArtifact(exe).step);
}
```
<!-- END GENERATED -->

retrofit and the upstream, `greet` here, are dependencies in `build.zig.zon`. The example is whole in
[examples/greet](examples/greet), its patch too.

`patched(b, upstream, patches)` returns the patched tree as a `LazyPath`. It adds one Run
step of retrofit's program, built for the build's host. Its inputs are the upstream's
files and links and each patch, so Zig's own cache reruns it when one of them changes (an
upstream that is a path dependency or a `--fork` checkout, edited in place), and never
otherwise. `zig build --fuzz` runs every step, this one too: it writes only the files that
differ, each put in place whole, so several builds of one package may share a tree and compile it.

## The series

Each patch is a mail, as `git format-patch` writes one: a message saying what it fixes
and why, with its evidence, then the diff. The message ends where `git am` ends it, at
`---` or the diff's first line, and may quote anything before that. The files' names are
the order (`0001-…`, `0002-…`), so there is no list to keep. Every file in the directory
must be a `.patch`, so nothing there is left out unseen, and a file added there is applied
by the next build.

Keep each upstream's series in `patches/<key>`, under the key `build.zig.zon` pins it by:
[bay](https://github.com/pedronaugusto/bay)'s `outdated` counts it there beside the
upstream's tag.

Keep the patches as git writes them, with `*.patch -text` in `.gitattributes`, so no
checkout translates their line endings.

## Making and renewing a patch

`editing(b, upstream, patches, folder)` returns two steps for a series' maintainer, which the build
names as it likes, `edit` and `renew` above. Neither needs git or a checkout of the upstream, and a
build that asks for neither compiles nothing of them.

- `zig build edit -- 0002-check-the-length.patch` writes the upstream, with the series applied up to
  that patch, into `tree` in the folder. A name the series does not have is a new patch, in the
  place its name sorts to. With no name it is the first patch that does not apply, as after a moved
  pin. A hunk of it whose lines only moved, and stand at one other place in the file, is put there
  and printed as `moved:`. One whose lines are gone, or stand at several places, is left out of the
  tree and printed as `left out:`, to be made by hand.
- Edit the tree: change, add, move and delete files.
- `zig build renew` writes the patch as the difference, and says which patches it wrote.

Everything above the diff stays as it was, and the signature below it, but for the diffstat, which is
dropped. A new patch has a subject by its name: say in it what it fixes and why, and who wrote it
(`From:`), which `git am` asks for.

A change in the middle of a series moves the patches after it. One that still applies as it is stays
byte for byte. Any other is merged over the new tree and written anew. After a moved pin there is no
old tree to merge by, and a later patch is written anew when all of it that does not apply only moved,
which is printed: read those before you commit. At the first patch that conflicts `renew` stops and
names it: `edit` it next. The same trees make the same bytes on every system: files in the order of
their names, git's diff with three lines of context, and no date or version.

`edit` does not write over a tree with changes that no patch has, and `renew` refuses when the
upstream or an earlier patch has changed since the tree was laid out. The renewed patches go into the
series together: a `renew` that is stopped on the way leaves the series as it was, or with some of them
in place and the others in `renewed` in the folder. Run either step again then, before anything else is
done to the series, and it puts the rest in place first. Keep the folder out of the repository (`edit/`
in `.gitignore`).

## Exactly

Each hunk applies at the line it names. Its context and removed lines must be the file's
bytes, line endings included: an upstream with CRLF stays CRLF. A build has no fuzz and no
offset. A hunk whose context stops at its change, as git writes one at a file's end,
applies only at the file's end, and one at line 0 (`@@ -0,0 …`) only to an empty file. A
file's only hunk that starts at line 1 with no context replaces the whole file, and is
refused once the file has more lines; a change of the first line alone needs its context
(git's default, not `-U0`). A patch cut short, inside a line too, is refused, and so is a
hunk git would not write.

When the pin moves, the series applies again or the build fails. It then names every hunk
that does not apply, in every patch: the patch, the file, the line that differs, and where the
lines the hunk expects stand now, if they do. A build never applies a hunk there: `edit` does, for
its maintainer to look at. Nothing of the tree is written unless the whole series applies.

A patch holds one commit, and each of its changes reads the tree as it was before the
patch. It modifies, creates, deletes, renames and copies files and links, and changes a file's
mode, as git writes each, names in git's quotes included. A directory whose last file a patch
deletes or moves goes with it, as git has it. A submodule is refused by name, and so is a path or
a link's target that leads out of the tree. A binary change is read from the data git writes with
it (`git format-patch`, `git diff --binary`), and held to the file's object ids before and after. The
files one patch makes that way are at most 1 GiB together.

The upstream's files, directories and links are copied with their bytes. A link whose target is
outside the tree is refused by name, and so is any other entry (a device, a socket).

A file of the tree is 0755 when it is executable and 0644 when it is not, whatever the umask. A
patch says which, with `old mode` and `new mode`, and a file it makes is 0644 unless its `new file
mode` is another. A file of the upstream no patch says it of goes by its first bytes (`#!`, a program's
magic number), as when Zig fetches a package.

Windows lets a user make links in Developer Mode or as an administrator. Without that a copy of
the file a link leads to stands for the link, and a link to a directory is refused by name.

## Scope

- It fetches nothing and reads no registry: Zig has the upstream by its hash, and `build.zig.zon` says which.
- It is no git: it reads and writes `git format-patch`'s patches, and no repository, index or history.
- It applies a patch where it says and nowhere else. Only `edit`, which its maintainer runs, puts a moved hunk back.
- It compiles nothing of the upstream: the build is given a tree of files, and says what to make of it.
- A series is for one upstream; a patch over two is two patches.

## Testing

Development runs through [bay](https://github.com/pedronaugusto/bay): `bay dev test` runs the suite and a
consumer's build through `patched`, and `bay test --fuzz` searches the patch reader under Zig's fuzzer. `bay ci`
is the gate.

## Licence

MIT

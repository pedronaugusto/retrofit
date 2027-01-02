# Changelog

## [Unreleased]

## [0.3.1] - 2027-01-02

### Changed

- Developed on preflight 0.28.0.

### Fixed

- `patched`, on Windows: several programs that take another build's directories out of one folder at once each end well. One that met what another was deleting, or had just deleted, ended with `error.Unexpected` or `error.DirNotEmpty`. Now it asks again until the name is free, for four seconds at most. One that is still being deleted then is `error.FileBusy`, and one that stands there and is refused for another reason is that error, each with its name.
- `patched`, on macOS: several programs that take the same directories of another build away at once each end well. In rare cases one that read a directory another had just deleted ended with `error.Unexpected`.
- `patched`, on Windows: a link of another build that leads to a directory is taken out of the patched tree.

## [0.3.0] - 2026-12-29

### Breaking

- `patched`: every file of the tree is 0644, or 0755 when it is executable, and every directory 0755, whatever the upstream's permissions and the user's umask. A file is executable when a patch says so, and else by its first bytes (`#!`, ELF, Mach-O), as Zig's own fetch has it. One that had the bit set by hand in a checkout needs a patch with `old mode` and `new mode`.
- `patched`: two files whose names differ in their case alone are refused where the file system takes them for one, and so is a link of the upstream whose target holds a backslash or begins with a drive's letter: a tree is the same on every system, or none.

### Added

- `editing` returns two steps, `edit` and `renew` of an `Editing`, that make a patch and renew one. `edit` lays out the upstream with the series applied up to a patch, in a folder of the package. `renew` writes that patch from what was made of the tree there, with its message kept, and renews the patches after it that the change moves. A hunk whose lines only moved, and stand at one other place in the file, is put there and printed; any other that does not apply is left out and printed. Renewed patches go into the series together: a `renew` that was stopped is finished by the next step. The same trees make the same patch on every system.
- A build that fails names every patch and hunk that does not apply, not the first alone. Each hunk of a file is held to the file on its own, with where the lines it expects do stand, and the patches after a failed one are held to what it would have left.
- A patch may change a file's mode, and may make, move, delete and change a link. A link's target has to be inside the tree. Where the system does not let its user make a link, as Windows without Developer Mode, a copy of the file it leads to stands for it, and one that leads to a directory is refused by name.
- Names in git's quotes are read.
- A binary change applies, as `git format-patch` and `git diff --binary` write one (`GIT binary patch`, a literal or a delta). The full object ids of its `index` line hold the file before and after it, and the hunk back has to make the first again. What one patch makes that way is at most 1 GiB.

### Changed

- Nothing of the patched tree is written before every patch applies.
- What a build prints of a patch has its control characters written as escapes.
- Pins aegis 0.7.0 and parallax 0.6.0.

### Fixed

- A link's target longer than Windows can hold (4,091 bytes), and a name longer than any file system has (255 bytes), are refused by name, not handed to the system.

## [0.2.1] - 2026-12-27

### Changed

- The README shows a whole `build.zig`, of a small program in `examples/greet` which the tests build and run.

### Fixed

- A build under `--fuzz` in which a package that patches an upstream is a dependency more than once, with other options, no longer fails with files of the patched tree gone. Zig then runs the same patch step several times at once, and each emptied the folder another's compile was reading. A patched tree is now made aside and each file that differs put in place whole; a file that is right already is not written again.
- Two series over one upstream, with as many patches each, no longer share one patched tree in a build under `--fuzz`.
- A patch that is refused leaves the tree an earlier build made as it was.

## [0.2.0] - 2026-12-25

### Breaking

- A patch that modifies, renames or deletes one file twice is refused by name: each change reads the tree as it was before its patch, so a patch holds one commit. Write several commits as one `.patch` each, as `git format-patch` does.
- A hunk `git apply` refuses is refused, naming the line: one that changes nothing, and one with a line led by a tab where a context line lost its space. A patch written by git holds neither.
- A file's only hunk that starts at line 1 with no context, as git writes the replacement of a whole file, is refused when the file goes on after it: an upstream file that has grown is no longer replaced in part. A `-U0` patch of a file's first lines alone looks the same: write it with context.

### Changed

- Pins aegis 0.6.0 and parallax 0.5.0.

### Fixed

- A file added to the patches directory, renamed or removed configures the build again, so the series applied is always the directory's; a directory that could not be read is looked for again by the next build.
- Every file of the upstream is an input of the step, by its content, and every link, by its target: an upstream edited in place (a path dependency, a `--fork` checkout) is patched again, and a patch that no longer applies to it fails the build.
- A patch whose hunk holds more lines than its `@@` counts is refused, naming the line, and so are a hunk that follows no file's `---` and `+++` and a `---` and `+++` with no hunk: every hunk a patch holds is applied, or the build fails.
- A hunk with fewer lines of context after its change than before it applies at the line it names, as `git format-patch -W` writes them. Only a hunk whose context ends with its change is held to the file's end.
- A hunk with no context and nothing removed is refused where the file does not reach the line it names, and one that fills an empty file where the file is no longer empty.
- A refused hunk's message says when the file goes on past the end the patch expects, and when a line differs in its newline alone.
- Every change of a patch reads the tree as it was before the patch, as git writes them: a copy of a file the same patch changes is of the file's earlier text, and two files can change names with each other.
- An upstream whose files are read-only is patched. A changed, renamed or copied file keeps its permissions, and one created with mode 100755 is executable.
- A directory whose last file a patch deletes or moves goes with it, as git has it, so a patch may replace a directory by a file of its name.
- A patch that makes a file in a directory that is a file or a link in the tree is refused naming the patch and the file, and so is one that changes a file where a directory has become a file, on every system. Any other failure to read, copy or write names the patch and the file it was at.
- An upstream that cannot be opened is refused naming its path, and so is a patched tree that cannot be made.
- A patch cut inside a line of a hunk, or of a file's header, is refused, naming the line, where the part of the line left was applied. One that has only lost its last newline there is refused too.
- A mail's message may quote a hunk: the message ends where `git am` ends it, at `---` or the diff's first line, and nothing before that is read as a change.
- A rename that changes only the case of a name applies on a file system that does not tell the two apart.
- An upstream may hold links: each is copied as a link when its target is inside the tree, and one out of the tree is refused by name. A file system that lists entries without their kind is asked for it.

## [0.1.1] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it.
- Pins aegis 0.5.1 and parallax 0.4.1.

## [0.1.0] - 2026-12-19

### Added

- `patched(b, upstream, patches)`: a package's own `git format-patch` series over a hash-pinned upstream, applied by its build into the tree it compiles. Every file in the patches directory is applied, in the byte order of the names; each hunk only at the line it names, its context and removed lines the file's bytes, line endings included, with no fuzz and no offset. Files are modified, created and deleted, and renamed or copied with their hunks. A mode change, a binary change, a link and a path out of the tree are refused by name, and a patch that does not apply fails the build naming the patch, the file, the hunk and the line. The step is one Run step of retrofit's program, whose inputs are the upstream and each patch, so Zig's cache reruns it only when one of them changes.

- A property for the README's promises over generated series: changes made exactly (files modified, created and deleted, LF or CRLF), every other file the upstream's, and one byte of the upstream changed under a hunk refusing it. It fails on each of three planted faults.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
- Pins aegis 0.5.0 and parallax 0.4.0, on it; development on preflight 0.21.0 and shakedown 0.8.0, and the workflow generated for that preflight's ci, release and nightly tiers.
- Pins aegis f52eabe, still 0.2.4, the one aegis the family builds on, and parallax 4d3c554, on it. retrofit builds on them unchanged. Development on preflight's ci-standard 158c176.
- Development on preflight's ci-standard f991816 and shakedown 327bc61, whose fuzz runner takes the options preflight passes it.
- Pins aegis dc3ed602, still 0.2.4; development on preflight's ci-standard 0990716 and glint 0.8, and shakedown ed5a873. The patches and the upstream's files are read in one input seam (`src/input.zig`).
- The README states retrofit's stability policy: 0.x, tracking Zig 0.17.x; a breaking change only in a minor release, with its CHANGELOG entry; a patch release never breaks.
- Pins aegis breaking-0.3 (a34e694), the 0.3.0 line the family is on, where it pinned aegis 0.2.3, and shakedown main (4979fa9) for the tests. retrofit builds on them unchanged.

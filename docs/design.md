# Design

retrofit applies a package's own patches over a pinned upstream, in the
package's build. The upstream (a C library, a set of headers) is a hash-pinned
`build.zig.zon` dependency, so Zig proves it is the upstream. The package's
changes are a `git format-patch` series in a directory of the package. The build
compiles only the tree retrofit makes from the two.

It is not part of bay: a package's consumers must not fetch a package manager,
or couple to its version, to build. bay depends on retrofit no more than
retrofit on bay; `bay outdated` only counts the series it finds in
`patches/<key>` beside a pin.

## Decisions

- **A series, ordered by its names.** Each patch is a mail: a message saying
  what it fixes and why, then the diff. `0001-`, `0002-` are the order, so
  there is no manifest to keep in step. The directory is listed when the build
  is configured, in byte order, and every entry must be a `.patch`, so nothing
  in it is left out unseen. The build declares the listing to Zig, which
  configures again when a name in the directory changes.
- **Exact apply is the proof, on every build.** Each hunk applies only at the
  line it names, its context and removed lines the file's bytes. There is no
  fuzz and no offset, and no line ending is translated: a CRLF upstream stays
  CRLF, and patches are kept `-text`. The tree exists only as the upstream plus
  exactly those patches, so there is no vendor check beside it: a moved pin
  applies again, or the build fails naming the patch, the file, the hunk and
  the line that differs.
- **The tree is made before it is written.** The upstream's names are listed, and
  the series is applied to that list in memory: a file is read when a patch
  changes it, and stays a name when none does. Only a series that applies whole
  is written, so a refused one leaves nothing half done, whatever it was refused
  for. A name is looked up as its bytes, so a patch means the same on a file
  system that takes two spellings for one; two names of a tree that such a system
  holds for one are refused as it is written. A directory's two spellings are one
  directory there, with the files of both.
- **One run says everything.** Every patch is read before one is applied, and each
  hunk of a file is held to the file on its own when one of them fails, so a moved
  pin is mended from one list. For the patches after a failed hunk to be held to
  what they were written for, the tree goes on as if it had applied: at the one
  place its lines stand, else at the line it names. That tree is never written.
  What rests on a file no text is known for is said to be not tried, and so are
  the patches after one that cannot be read. A failure names the lines the hunk
  expects and where they stand in the file, by a search with a bound; a build
  applies nothing there. What is printed of a patch has its control characters
  written as escapes.
- **Zig's Run-step cache, none of retrofit's own.** `patched(b, upstream,
  patches) LazyPath` adds one Run step of retrofit's program, built for the
  host. Its inputs are the upstream's files and links, walked when the build is
  configured, and each patch, so a changed patch or an upstream edited in place
  reruns the step and nothing else does.
- **The output folder is never emptied.** Under `--fuzz` Zig runs every step,
  asks no cache and takes no lock, so a package that is a dependency more than
  once, with other options, has its patches applied by several programs into one
  folder at the same time, beside the compiles that read it; and the folder,
  named then by the step's strings and directories and by no file, may hold an
  older tree. The tree is made whole in a folder of the program's own beside it,
  and moved in file by file: one that is right stays untouched, one that is
  missing is moved in unless another program was first, one that differs is
  replaced by a rename. What the tree does not hold goes before that, as a file
  may stand where the tree has a directory, and only as the kind it was seen as,
  as another program may have put the tree's own there by then. On Windows a name
  another program is deleting stays until that is done, and refuses every call
  on it: it is waited for, from the output folder and with no directory in it
  open, as one held open may be what the deleting waits for. One that is still
  there after four seconds fails by its name. macOS in rare cases refuses to read
  a directory that was deleted once it was open, where it else says that it is
  empty: the name is asked for again. So it is wherever a refusal may be of a
  deletion: each may be of another one, so it is time that ends the asking, the
  same four seconds, and not how often. The program's
  folder goes on every way out; one that is killed leaves it in the cache's
  folder for that output, which nothing reads. For the same reason the series is
  named to the program by its directory and its patches' names, which are in
  the folder's name, not by the files' paths, which are not.
- **A patch is one commit's.** Every change in it reads the tree as it was
  before the patch, as git's format means it, so a copy of a file the patch
  also changes is of the earlier text. All results are computed, then the files
  changed, moved or deleted are taken out, and with them the directories that
  leaves empty, then each result is put in, and may take the name of such a
  directory. A patch that changes one file twice is refused; a file that becomes a
  link is a deletion and a creation of one path, as git writes it.
- **What a patch may do is what git's can.** Modify, create, delete, rename and
  copy files and links, change a file's mode, and change bytes that are no text.
  Names are read from git's quotes. A submodule is a commit of another repository,
  and refused.
- **Two modes, by the bytes.** A tree's files are 0644 or 0755 and its directories
  0755, set after they are made, so no umask is in them. A patch says which a file
  has, and one it makes without a word of it is 0644; a file of the upstream no
  patch says it of is executable by its first bytes (`#!`, ELF,
  Mach-O), which is the rule Zig sets a fetched file's permissions by. The
  upstream's own permissions are not read: Zig's cache knows a file by its bytes
  alone, and an output that rests on more than that is another on the next
  machine. For the same reason a patch's `old mode` is not held against the file:
  the bit in a commit may be one Zig's fetch dropped. git warns of it and goes on.
  A link where the patch has a file, or the reverse, is refused.
- **A link is made last, and never followed.** Its target is held to the tree by
  its text, on every system by the same rule, whether it came with the upstream or
  with a patch; and no change reads or writes a path through one. Windows makes a
  link only for a user with the right to (Developer Mode, or an administrator).
  Without it a copy of the file the link leads to stands in its place, so a
  compile reads the same bytes; git writes the target's text there, which no
  compiler reads. A link to a directory, or to nothing, has no such copy and is
  refused by name with the setting it needs.
- **A binary change is held by its ids.** The full object ids of the `index` line
  are git's own check, and asked for: the file is hashed before and after, and the
  hunk back, which git writes for `git apply -R`, must make the file again. Sizes
  are refused before memory is taken for them: a few bytes of a delta may make any
  number, so what one patch's binary changes make is held to 1 GiB in all, as one
  file is. Inflating and hashing are std's.
- **Making a patch is laying one out and taking it back.** `edit` writes the tree
  with the series applied up to one patch, that one last, into a folder of the
  package; `renew` writes the patch as the difference between the tree before it
  and that folder. This is quilt's loop and `pnpm patch`'s, with the series' own
  format, and needs no git, no copy of the upstream's repository, and no list
  beside the series. The two are steps of the build that has the series, as only
  that build knows the upstream; `editing` gives them, and the build names them.
  They are a program of their own, compiled when one of them is asked for, so a
  build that only applies patches pays nothing for them.
- **What stands in the folder is somebody's work.** The record beside the tree
  holds the digest of the tree as it was laid out. `edit` replaces a tree only when
  it is still that, or is what was last renewed; `renew` refuses when the upstream
  or a patch before the one laid out has changed, as the difference would take
  their changes for the editor's.
- **A patch in the middle changes the ones after it.** Each later patch is first
  held to the new tree as it is, and kept byte for byte when it applies. Else its
  change is merged over the new tree with three sides: the old tree before it, the
  old one after it, and the new one, which needs no guess at a place; git rebases
  so. The first that conflicts stays as it was, and so do those after it: `renew`
  names it as the next to `edit`. With an old series that did not apply whole, as
  after a moved pin, there is no old tree: then a later patch is taken when each of
  its hunks applies or only moved, by the rule below, and is said to have.
- **A hunk that only moved is put where its lines stand, for a person to see.** The
  build applies it nowhere but at its line. `edit` and `renew` put it at another
  when there is no choice to make: its context and removed lines stand whole at that
  one place in the file and not where it says, it applies there by every other rule
  (the file's end, the last newline), and it stays in the order of the hunks around
  it. Each is printed, and the patch written has the new line, which the next build
  holds it to. No line of context is ever given up. Lines that stand at two places,
  or nowhere, are a person's to place: the hunk is left out of the tree and printed.
  A new pin most often moves lines and no more, and by hand each would be copied
  from the patch, which is where a slip comes in.
- **The same tree makes the same patch.** Files are in the order of their names,
  as git has them, with git's headers, its quotes, its default diff with three
  lines of context, ids of seven digits (whole ones for a binary change) and no
  date, name or version of retrofit's. The words around the diff are the
  maintainer's: everything above it and the signature below stay byte for byte,
  but for a diffstat, which would be the old diff's; `git am` does not read one and
  none is written. A rename or a copy the patch had stays one while both its names
  do; a file that went and came back whole under another name is a rename.
  A patch written is applied again, and must make the tree it was written from,
  before it takes the old one's place.
- **Renewed patches go in all or none.** A series half renewed is one no tree was
  made by, and the old tree that the rest would be merged by is gone with it. The
  patches and the new record are written into `renewing` in the folder, which is
  renamed to `renewed` once it holds them all; that rename is the one moment the
  renewing is done. Each is then moved over the old patch by a rename of its own. Both
  steps begin by moving what a `renewed` folder still holds and by dropping a
  `renewing` one, so a program that was stopped at any point is finished, or was
  never begun. A patch changed by hand between the two is written over, so the step is
  run again first. Nothing is flushed to the disk by force: what a machine that loses
  its power keeps is its file system's, and the repository has the old series.
- **parallax's diff, and nothing new.** It is a dependency already, for reading
  patches, and has git's diff, line for line, and git's merge. A diff of our own or
  another library would be fetched by every package that applies a patch.
  A delta is found by blocks of 16 bytes: a patch over an upstream seldom has one,
  and git reads it as any other.

## Parts

- `build.zig`: `patched`, which lists the series and wires the Run step, and
  `editing`, which gives the steps that lay out and renew a patch.
- `src/name.zig`: a path or a link's target inside the tree, and how a message shows
  one; git's quotes are parallax's, both ways. A path has at most 4096 bytes and 256 components of 255 bytes; a target
  4091 bytes, which is what std holds of one on Windows.
- `src/binary.zig`: git's binary patch both ways: base 85, literals and deltas,
  object ids.
- `src/series.zig`: one patch read as the changes it makes. parallax parses the
  unified diff (`parallax.patch.parse`) and keeps each file's git headers;
  retrofit reads those headers and refuses what they do not settle. parallax reads
  as GNU patch does, so each hunk is read again as `git apply` reads it, and what
  that refuses is refused, with any hunk line or hunk left out of a file's hunks
  and a patch cut inside a line. A mail's message is cut off first, by `git am`'s
  rule, so a hunk quoted in it is prose. A patch enters as
  `aegis.input.Untrusted`; limits: 64 MiB a patch, 65536 files.
- `src/hunks.zig`: a file's hunks over its text, and for `edit` and `renew` the text
  with those that moved. Each is matched where it says and nowhere else: `parallax.patch.apply` looks for a hunk as GNU patch does, which
  holds one with less context after its change than before it to the file's end.
  git's rule is retrofit's: only one with none left is. git holds every hunk with
  none left there, and has to be told of a `-U0` patch (`--unidiff-zero`); retrofit
  takes a hunk with no context for one of those, except a file's only hunk at
  line 1, which is how git writes a file replaced whole.
- `src/tree.zig`: a folder's tree by its names, a series applied to it, and the
  tree written. A file a patch changes is read up to 1 GiB.
- `src/place.zig`: the output folder brought to the tree, as above.
- `src/input.zig`: the one input seam; the patches and the upstream's files are
  read whole under their limits there, and the targets of its links, and a file
  of the output is compared with the tree's.
- `src/main.zig`: the program the Run step of `patched` runs.
- `src/edit.zig`: the program `editing` runs. `src/edit/session.zig` lays a patch
  out, renews it and those after it, and puts them in the series; `src/edit/write.zig`
  writes the difference of two trees as a patch.

## Tests

The tests run a consumer's build through `patched` (`test/consumer`, with a
stale patch it must refuse), build a copy of it again after each change over one
cache (`test/rebuild.zig`), build a project that has one package four times
over, with two series, twice under `--fuzz` (`test/twins.zig`: each part finds
its own series, and the second build writes no file again), edit and renew the
patches of a copy of the README's example (`test/edit.zig`), make one folder by
several programs at once while it is read, apply series to trees on shakedown's `FaultIo`
(a fault while copying or writing is returned, never a tree that is not the
upstream's), refuse moved hunks and changed context, stop a renewing between two
patches and finish it, keep a CRLF upstream's
carriage returns as bytes, refuse paths and links out of the tree, make links
where the system refuses them, and fuzz the patch reader. A patch git wrote with
every kind of change makes the tree git had, and is written again from the two
trees as git wrote it, but for the bytes deflate leaves open. Two properties are
held over generated trees: a series makes its changes exactly, every other file
the upstream's, and one byte of the upstream changed under a hunk refuses it; and
the difference of any two trees, written as a patch, makes the one of the other.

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
  configures again when a name in the directory changes. Maintainers refresh a
  series with git (`am`, edit, `format-patch`).
- **Exact apply is the proof, on every build.** Each hunk applies only at the
  line it names, its context and removed lines the file's bytes. There is no
  fuzz and no offset, and no line ending is translated: a CRLF upstream stays
  CRLF, and patches are kept `-text`. The tree exists only as the upstream plus
  exactly those patches, so there is no vendor check beside it: a moved pin
  applies again, or the build fails naming the patch, the file, the hunk and
  the line that differs.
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
  as another program may have put the tree's own there by then. The program's
  folder goes on every way out; one that is killed leaves it in the cache's
  folder for that output, which nothing reads. For the same reason the series is
  named to the program by its directory and its patches' names, which are in
  the folder's name, not by the files' paths, which are not.
- **A patch is one commit's.** Every change in it reads the tree as it was
  before the patch, as git's format means it, so a copy of a file the patch
  also changes is of the earlier text. All results are computed, then the files
  changed, moved or deleted are removed, and with them the directories that
  leaves empty, then each result is written as a new file, which may take the
  name of such a directory. A patch that changes one file twice is refused.
- **What a patch may do.** Modify, create and delete files. A rename or copy
  writes the new path with its hunks applied (and, for a rename, deletes the
  old one). A mode change, a binary change, a link and a path out of the tree
  are refused by name.

## Parts

- `build.zig`: `patched`, which lists the series and wires the Run step.
- `src/series.zig`: one patch read as the changes it makes. parallax parses the
  unified diff (`parallax.patch.parse`) and keeps each file's git headers;
  retrofit reads those headers (created, deleted, renamed, copied) and refuses
  what it does not apply. parallax reads as GNU patch does, so each hunk is read
  again as `git apply` reads it, and what that refuses is refused, with any hunk
  line or hunk left out of a file's hunks and a patch cut inside a line. A mail's
  message is cut off first, by `git am`'s rule, so a hunk quoted in it is prose. A
  patch enters as `aegis.input.Untrusted`; limits: 64 MiB a patch, 65536 files,
  4096-byte paths of at most 256 components.
- `src/tree.zig`: the upstream copied whole, its links as links when their
  targets are inside the tree, then each patch applied to the copy in order.
  Each hunk is matched where it says and nowhere else, so nothing searches for
  one: `parallax.patch.apply` looks for a hunk as GNU patch does, which holds
  one with less context after its change than before it to the file's end. git's
  rule is retrofit's: only one with none left is. git holds every hunk with none
  left there, and has to be told of a `-U0` patch (`--unidiff-zero`); retrofit
  takes a hunk with no context for one of those, except a file's only hunk at
  line 1, which is how git writes a file replaced whole. A file a patch changes
  is read up to 1 GiB.
- `src/place.zig`: the output folder brought to the tree, as above.
- `src/input.zig`: the one input seam; the patches and the upstream's files are
  read whole under their limits there, and the targets of its links, and a file
  of the output is compared with the tree's.
- `src/main.zig`: the program the Run step runs.

## Tests

The tests run a consumer's build through `patched` (`test/consumer`, with a
stale patch it must refuse), build a copy of it again after each change over one
cache (`test/rebuild.zig`), build a project that has one package four times
over, with two series, twice under `--fuzz` (`test/twins.zig`: each part finds
its own series, and the second build writes no file again), make one folder by
several programs at once while it is read, apply series to trees on shakedown's `FaultIo`
(a fault while copying or writing is returned, never a tree that is not the
upstream's), refuse moved hunks and changed context, keep a CRLF upstream's
carriage returns as bytes, refuse binary and mode changes and paths out of the
tree, copy the upstream's links and refuse one out of the tree, fuzz the patch
reader, and hold a property over generated series: changes made exactly, every
other file the upstream's, and one byte of the upstream changed under a hunk
refusing it.

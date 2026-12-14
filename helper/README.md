# `sshdrive-helper`, the tier 2 remote helper

One small static Rust binary that SSH Drive uploads to the server over the connection it
already has, runs on an exec channel under the heartbeat wrapper (`docs/design/security.md`),
and reads NDJSON events back from. It is what makes a remote change arrive in about a second
instead of at the next 60-second poll, and it is the only tier that reports a **rename** as a
rename, so the item keeps its identifier, its pin, its tags and its cached bytes.

It never listens on a socket, never runs detached, writes only to its own directory, and
exits when its stdin closes or the agent's pings stop, with or without sshd's help
(`docs/design/security.md`).

```
sshdrive-helper --version
sshdrive-helper watch --json --root <dir> [--roots-from-stdin]
                      [--shallow P]… [--recursive P]… [--exclude P]…
sshdrive-helper sweep --root <dir> [--since <epoch seconds>] [--shallow P]…
```

## What it does

| | |
|---|---|
| Linux | inotify, read directly, not `inotifywait` (`docs/design/change-detection.md`), which is not installed on a NAS and does not expose the rename cookie |
| FreeBSD, macOS | kqueue on **directories** plus its own `sweep` every 60 s. kqueue reports a content change only through a descriptor held open on each watched *file*, and a hundred thousand of those does not fit; `status` says `helper (kqueue + 60s sweep)` rather than claiming push latency. Each watched directory holds a descriptor, so the helper raises its soft descriptor limit at startup as far as the system allows (`kern.maxfilesperproc`; an ssh session on macOS starts at 256) and watches as many directories as that allows, less 32 (`SQ-092`) |
| Scope | the root set (`docs/design/root-set.md`), sent on stdin and applied live: `--shallow` roots are watched one level deep, `--recursive` roots all the way down, `--exclude` prunes a subtree out of the recursive root it sits in. A root at or under an exclusion is still watched as a root |
| Ignored | `.sshdrive-upload-*`, `.*.swp`, `*~`, `.#*`, `4913`. **`.git` is deliberately not on the list**: a repository browsed through the mount must show a current `.git` |
| Containment | symlinks are never followed (`IN_DONT_FOLLOW`, `O_NOFOLLOW`), so a directory swapped for a link to `/etc` yields the link and nothing under it (`docs/design/security.md`) |
| Coalescing | a burst on one path leaves the server as one line; a batch over 5,000 events becomes a single `overflow`, which the agent answers with a sweep |

## The protocol

NDJSON on stdout, one line per event, `\n`-framed, parsed as bytes:

```json
{"op":"ready","version":"0.1.0","os":"linux","arch":"aarch64","mechanism":"inotify","roots":3}
{"op":"create","path":"a/b.txt","type":"f","size":3,"mtime_ns":…,"inode":42,"mode":420,"uid":1000,"gid":1000}
{"op":"rename","from":"a/b.txt","path":"a/c.txt","type":"f",…}
{"op":"delete","path":"a/c.txt"}
{"op":"overflow","reason":"the kernel event queue overflowed"}
{"op":"root_gone","path":"work/projects/app"}
{"op":"rescan","path":"docs/sub"}
{"op":"heartbeat","t":1788538116}
```

Two of those lines carry no filesystem event. **`ready`** is there because the ladder settles
on "the first tier that starts successfully", and the agent needs one byte that says the
binary is running rather than that `sh` printed something. **`error`** is there so a helper
that cannot establish a watch says why.

**`root_gone`** says a root was deleted or renamed and only the root's own watch saw it go:
a directory's watch reports nothing of the directory itself leaving, so where nothing
watches the directory a root sat in, this line is the only report there is. It is never a
`delete`. The agent applies a `delete` at once, and answers `root_gone` by listing the
nearest directory the server still has, so the deletion goes through the mass-deletion
guard and a renamed root is found under its new name
(`docs/design/change-detection.md`).

**`rescan`** says the helper cannot tell what changed in a directory it watches, and the
agent lists the directory: a listing that fails keeps every row (`SQ-091` in
`docs/quirks/servers.md`). The kqueue build learns what changed by reading the directory
and comparing the reading with its last one, and a directory it cannot read in full - no
read or search permission, an error part-way through - would otherwise read as one whose
every entry was deleted. So it writes `rescan`, keeps its last complete reading for the
next comparison, and writes `rescan` too for the first complete reading of a directory it
could not read when its watch began. The inotify build writes it for a directory a
change arrived in while the account could not read or search it, and for a directory
that appeared inside a recursive root, or one under it, whose contents it could not
read, once the account can. Whether it can is found out by opening the directory and
looking a name up in it, its first entry or `.`, as the agent's listing will, and not
with `access(2)`, which can grant what the open refuses (`SQ-094` in
`docs/quirks/servers.md`). Both write it for a directory whose watch was refused for
want of permission, once the watch is in place, and for every directory under it the
watch then reaches, the inotify build once the account can search each as well. A
refused directory has no watch of its own, and a directory above a watched one
regaining search permission raises nothing on the watch below it, so every 15 s both
builds try again what they could not watch or read. A watch refused for want of watches
(inotify's `ENOSPC`) or of descriptors is tried again the same way (`SQ-092`).

The `sweep` subcommand, which the agent does not run (tier 1 is `find`), writes one walk
of the roots: `sweep_start` with the server's clock, a `modify` line with size, mtime
and inode for each entry whose ctime is at or after `--since`, or for every entry
without it, an **`unreadable`** line for each directory under which it looked at
nothing, and `sweep_end` with the number of entries:

```json
{"op":"sweep_start","server_time":1788538116}
{"op":"modify","path":"docs/a.txt","type":"f","size":3,"mtime_ns":…,"inode":42,"mode":420,"uid":1000,"gid":1000}
{"op":"unreadable","path":"docs/locked"}
{"op":"sweep_end","count":1}
```

A directory is `unreadable` when `readdir` refused it or its entries refused `lstat`,
and a root is when a directory above it refused a search. What is below either is
unknown, not unchanged (`SQ-093` in `docs/quirks/servers.md`).

Paths are **relative to `--root`** and are in server bytes. A name that is valid UTF-8
travels as `"path"`; one that is not travels as `"path_b64"`, base64 of the raw bytes,
because a JSON string is UTF-8 by definition and a server filename need not be
(`docs/design/names-and-attributes.md`). That is the one thing tier 1 cannot do: `set --` is
a String pipeline end to end (`docs/design/security.md`), so a non-UTF-8 root has to be
dropped from a sweep.

On **stdin** the agent sends `.` as a ping every 15 s and, when the root set changes,

```json
{"op":"roots","shallow":["a","b/c"],"recursive":["pin"],"excluded":["pin/big"]}
```

Its paths are spelled the way the events spell theirs: relative to `--root`, the root
itself `""`, never the `./name` a sweep root is spelled for `find`. A path that is not UTF-8
travels as `{"b64":…}`.

Sixty seconds without a line, or EOF, and the helper exits. That is a second, independent
kill switch beside the heartbeat wrapper.

**How stdin reaches it.** Background children never share the script's stdin: they are
started `</dev/null` so they cannot swallow the heartbeat lines (`docs/design/security.md`),
while the helper is fed its root set and its pings on stdin
(`docs/design/change-detection.md`). Both cannot be the channel's stdin, and only one process
may read a pipe. So the wrapper stays the only reader and **relays** every line it reads into
a FIFO in the helper's own directory, which the helper is given as its stdin
(`RemoteScript.stdinRelay`). A server where `mkfifo` fails runs the helper `</dev/null` with
its initial root set on its own argv; it then watches what it was started with, and the
wrapper is its only kill switch.

## `--version`, and how the agent verifies the binary

```
sshdrive-helper 0.1.0 linux/aarch64 sha256=bb78…e962
```

The digest is of the **running executable**, computed at startup. Verification is by SHA-256
against a hash embedded in the app where the server has `sha256sum` or `shasum`, and by size
plus this `--version` output otherwise; a constant compiled in could not be the hash of the
file that contains it, so the fallback path is a real check rather than a weaker one.

## Building

```sh
rustup target add aarch64-unknown-linux-musl        # once
scripts/build-helper.sh aarch64-unknown-linux-musl x86_64-unknown-linux-musl
```

`helper/.cargo/config.toml` links the musl targets with rustc's own `rust-lld` and its
bundled self-contained objects, so **no cross C toolchain is needed**: `rustup target add` is
the whole of the setup. The binaries and a `manifest.json` (version, sha256 and size per
target) land in `Resources/helper/`, which `scripts/mac-build.sh` copies into
`SSH Drive.app/Contents/Resources/helper/` after `xcodebuild` and before signing. Neither
directory is in git; an absent helper is not a build failure, and the agent then reports the
sweep tier with "this build ships no helper binaries" as the reason.

Release binaries come from `.github/workflows/helper.yml`: a Linux job for the three musl
targets (rust-lld) and `freebsd/x86_64` (`cross`, which needs Docker), feeding a macOS job
that builds `darwin/arm64` natively, ad-hoc signs it (arm64 macOS refuses to run unsigned
code even over ssh) and rewrites the manifest over all of them
(`docs/design/packaging.md`).

| Target | Built by | Verified |
|---|---|---|
| `x86_64-unknown-linux-musl` | rust-lld, self-contained | linked and run |
| `aarch64-unknown-linux-musl` | rust-lld, self-contained | linked and **run on the testbed** (glibc `deb` and musl `alp`) |
| `armv7-unknown-linux-musleabihf` | rust-lld, self-contained | linked only; no armv7 hardware here |
| `x86_64-unknown-freebsd` | `cross` in CI | `cargo check` only; the testbed has no BSD |
| `aarch64-apple-darwin` | native on the macOS runner | `cargo check` only from Linux |
| `aarch64-unknown-freebsd` | **not built** | tier 3 in Rust: no prebuilt `rust-std`, so it cannot be built or even checked without `-Z build-std` on nightly. The change-detection design page's target list stops at `freebsd/x86_64` |

## Tests

`cargo test` in this directory runs on Linux and on macOS, with no network and no
server. The tests cover the protocol's framing and escaping, the coalescer's merge table,
the sweep against a real temporary tree (depth, the ctime window, exclusions, the
ignore list, a symlinked directory, a fifo, the directories it cannot read and the
`unreadable` lines the subcommand writes for them), the check both watchers make before
writing `rescan`, the root set exactly as the agent sends it on stdin and on the argv,
the stdin control framing, the descriptor limit the helper raises at startup, SHA-256
against the published vectors, and the watcher against a real temporary tree. The
inotify watcher's tests cover create/modify/rename/delete, a `chmod`, a new
subdirectory under a recursive root, a burst coalescing to one line, a move out of the
watched set, a root inside an excluded subtree, a root deleted or renamed where nothing
watches its parent, a directory whose open Landlock refuses where `access(2)` grants it
and one that appears where it cannot be listed yet; both watchers' cover a directory
that loses read or search permission, one refused a watch or past the limit on watches
or descriptors, and what changed in it meanwhile.

The watcher's tests are per build: the inotify build's run on Linux, the kqueue build's on
macOS, and `.github/workflows/helper.yml` runs `cargo test` and `cargo clippy` on a runner of
each. No BSD runs them: the testbed is Linux containers and the build VM cannot host a BSD, so
the kqueue path has never run on a BSD; see `docs/design/future-work.md`.

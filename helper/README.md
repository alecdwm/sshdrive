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

On Linux it reads inotify directly rather than run `inotifywait`
(`docs/design/change-detection.md`), which is not installed on a NAS and does not expose the
rename cookie. On FreeBSD and macOS it uses kqueue on **directories** plus its own `sweep` every
60 s: kqueue reports a content change only through a descriptor held open on each watched
*file*, and a hundred thousand of those does not fit, so `status` says
`helper (kqueue + 60s sweep)` rather than claiming push latency. Each watched directory holds a
descriptor, and an ssh session on macOS starts at a soft limit of 256, so the helper raises the
limit at startup as far as the system allows and watches within it
([measured](../docs/quirks/servers.md#session-descriptor-limit-is-low)).

It watches the root set (`docs/design/root-set.md`), sent on stdin and applied live. Symlinks
are never followed, so a directory swapped for a link to `/etc` yields the link and nothing under
it (`docs/design/security.md`). A burst on one path leaves the server as one line, and a batch too
large to be worth writing line by line becomes a single `overflow`, which the agent answers with a
sweep. The ignore list, the batch ceiling and the descriptors kept back for reading directories
are constants in `src/paths.rs`, `src/main.rs` and `src/watch_kqueue.rs`; **`.git` is deliberately
not on the ignore list**, because a repository browsed through the mount must show a current
`.git`.

## The protocol

NDJSON on stdout, one event per line, and on stdin a ping and the root set from the agent.
The helper's lines are declared in `helper/src/proto.rs` and the agent's are read in
`helper/src/control.rs`. `docs/design/change-detection.md` describes both directions, with
the reason for each line that carries no filesystem event and for the path spelling the two
share.

The agent does not run the `sweep` subcommand: tier 1 is `find`. A server where `mkfifo`
fails runs the helper `</dev/null` with its initial root set on its own argv; it then
watches what it was started with.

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

`helper/.cargo/config.toml` links the musl targets with rustc's own `rust-lld`, so
`rustup target add` is the whole of the setup. `scripts/build-helper.sh` says what it writes to
`Resources/helper/` and `.github/workflows/helper.yml` how each release target is built.
`Resources/helper/` is not in git; an absent helper is not a build failure, and the agent then
reports the sweep tier with "this build ships no helper binaries" as the reason.

`x86_64-unknown-linux-musl` and `aarch64-unknown-linux-musl` have been run, the second on the
testbed (glibc `deb` and musl `alp`). `armv7-unknown-linux-musleabihf` and
`x86_64-unknown-freebsd` are linked and shipped without having run anywhere
(`docs/design/future-work.md`).

## Tests

`cargo test` in this directory runs on Linux and on macOS, with no network and no server. The
tests sit in each module under `src/`, and their names and comments say what each checks; the
sweep and the watchers run against a real temporary tree.

The watcher's tests are per build: the inotify build's run on Linux, the kqueue build's on
macOS, and `.github/workflows/helper.yml` runs `cargo test` and `cargo clippy` on a runner of
each. No BSD runs them: the testbed is Linux containers and the build VM cannot host a BSD, so
the kqueue path has never run on a BSD; see `docs/design/future-work.md`.

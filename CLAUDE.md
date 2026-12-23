# SSH Drive

A no-GUI macOS app that mounts remote SSH locations into Finder through Apple's File Provider
framework (like Mountain Duck / iCloud Drive). Files are dataless placeholders until opened; cached
content is TTL-evicted unless pinned; mounts survive reboot, sleep and network loss; auth is whatever
the user's own `ssh` already does. Everything is driven by the `sshdrive` CLI. The design lives in
`docs/design/`; this file is the map to it, not a replacement.

## Hard facts (do not get these wrong)

| Thing | Value |
|---|---|
| Team ID | `RWGDZAYBM8` |
| App bundle | `org.shirls.sshdrive` (`SSH Drive.app`, `LSUIElement = true`) |
| File Provider appex | `org.shirls.sshdrive.fileprovider` |
| Agent launchd label | `org.shirls.sshdrive.agent` |
| CLI / askpass signing ids | `org.shirls.sshdrive.cli`, `org.shirls.sshdrive.askpass` (explicit; a bare tool defaults to its product name and would fail the agent's code requirement) |
| App group = keychain access group | `RWGDZAYBM8.org.shirls.sshdrive` |
| XPC mach service | `RWGDZAYBM8.org.shirls.sshdrive.agent` (app-group prefixed so the sandboxed appex may connect) |
| `os.Logger` subsystem | `org.shirls.sshdrive`; categories `extension` `agent` `cli` `sftp` `ssh` |
| Group container | `~/Library/Group Containers/RWGDZAYBM8.org.shirls.sshdrive/` -> `config.json`, `domains/<location-id>/index.sqlite`, `capabilities.json`, `pins.json` |
| Repo / cask | `github.com/alecdwm/sshdrive`; cask `sshdrive` in tap `alecdwm/tap` (`alecdwm/homebrew-tap`). The cask **file** must be `Casks/sshdrive.rb`: Homebrew resolves the token to the basename |
| Version | one number for the whole product in `VERSION` at the repo root, stamped everywhere else by `scripts/set-version.sh` |
| Release signing | a Developer ID Application certificate, given to `release.sh` by its SHA-1 in `SIGN_IDENTITY`; the provisioning profile issued for it; notarization by an App Store Connect API key |
| `keychain-access-groups` | only satisfied when the embedded profile was issued for the signing certificate. `release.sh` compares the two and, if they disagree, drops the entitlement with a loud warning so the build still runs - without stored passwords or key passphrases, and `doctor` says so |
| Domain identifier | the location's UUID |

Platform facts a coder must respect (`docs/design/platform.md`): minimum macOS **14** (develop/test on
14/15). The appex is sandboxed, ephemeral, has **no network entitlement** and cannot reach `~/.ssh`,
`SSH_AUTH_SOCK` or spawn processes. `NSFileProviderReplicatedExtension`; one `NSFileProviderDomain`
per location, mounted under `~/Library/CloudStorage/`. `item(for:)` is called constantly and must be
answered from local state. `keychain-access-groups` is a restricted entitlement needing a
provisioning profile, which only a bundle can embed - so the agent (the bundle's main executable) is
the only process with keychain access. `evictItem` evicts a directory recursively and works on the
root container too (measured on macOS 26.4, 2026-09-04); the TTL loop still goes file by file because
a TTL is per file. SFTP v3 carries nine status codes and no errno.

## Processes and modules

- **Agent** (`Contents/MacOS/SSH Drive`, the host executable): `SMAppService` login agent, not
  sandboxed. Owns `ssh`, SFTP, the index (sole writer), change detection, eviction, domain lifecycle,
  keychain, and the XPC server. Everything of consequence lives here.
- **Extension** (`Contents/PlugIns/SSHDriveFileProvider.appex`): thin XPC client, no state, no
  sockets; reads `index.sqlite` read-only for `item(for:)` and the working set only.
- **CLI** (`Contents/MacOS/sshdrive`): pure XPC client; even `add` connects from the agent.
- **askpass** (`Contents/MacOS/sshdrive-askpass`): pure XPC client, holds nothing, relays `ssh` prompts.
- **helper**: static Rust binary shipped in `Contents/Resources/helper/`, uploaded to the server
  (tier 2 of `docs/design/change-detection.md`).

`Apps/FileProvider` and `Apps/Agent` are adapter files: they translate to and from Apple's types
and decide nothing. **No branch worth testing may live under `Apps/`** - a new rule belongs in
`ProviderCore` or `AgentRuntime` with a scenario beside it.

The package's modules are the targets of `Packages/SSHDriveCore/Package.swift`, which has a comment
on each saying what it holds. What the extension decides is in `ProviderCore`; what the agent
decides is in `AgentRuntime`, over the decision types of `AgentCore`, most of them pure and handed
the time they decide on. Both sit behind protocols that have an in-memory implementation, and
`SystemModel` and `ServerModel` are the simulated fileproviderd and the simulated server the
scenarios run against.

## Repo layout

`VERSION` · `project.yml` (xcodegen spec at root; `xcodegen generate`, then `xcodebuild`) ·
`Packages/SSHDriveCore/` · `Apps/Agent/` (host exe `SSH Drive`, plus `Assets.xcassets` with the app
icon) · `Apps/FileProvider/` (appex) · `Apps/CLI/` (`sshdrive`) · `Apps/Askpass/`
(`sshdrive-askpass`) · `Resources/LaunchAgents/org.shirls.sshdrive.agent.plist` (must land at
`Contents/Library/LaunchAgents/` in the bundle) · `Resources/icon/sshdrive.svg` (the source the icon
set is rendered from) · `helper/` (the `sshdrive-helper` Rust crate; `cargo test` runs on
Linux, `scripts/build-helper.sh` emits `Resources/helper/` which `mac-build.sh` copies into the bundle,
and neither is in git) · `scripts/` (`set-version.sh`, `render-icon.sh`, `build-helper.sh`,
`mac-build.sh`, `release.sh`, and `env.sh`, through which `mac-build.sh` and `release.sh` read
`.env`) · `.env.example` (the settings of the machine those two are started on; `.env` itself is
git-ignored) · `.github/workflows/` (`helper.yml` cross-compiles the helper,
`release.yml` builds and publishes a tag, `pages.yml` deploys the docs site) · `mkdocs.yml` and
`docs/` (`design/`, `quirks/`, `troubleshooting.md`, `release.md`, `assets/`; also the Pages site) ·
`packaging/cask/sshdrive.rb` (the tracked cask template; the release workflow stamps its version
and sha256 into the separate tap repo `alecdwm/homebrew-tap`, of which `packaging/homebrew-tap/` is
a git-ignored checkout) · `README.md` (the user-facing one) · `testbed/` · `dist/` (git-ignored:
`release.sh` writes `SSH-Drive-<version>.dmg` there and `mac-build.sh`'s `--delete` rsync wipes it
on the Mac).

## Working rules

- **The package builds and tests on Linux.** `swift build` and `swift test` in
  `Packages/SSHDriveCore` are the ordinary loop: every module, every scenario, with the
  testbed-gated tests skipped. What the Mac runs and Linux cannot is the handful of macOS-only
  assertions that check each mirrored constant and error code against Apple's own - the only thing
  that can drift silently. The seams that make it build: `Logging` behind a facade, the `@objc`
  NSXPC half in the macOS-only `XPCInterfaces` target that only the Apps link,
  `GroupContainerLocating` in `Config` (only the Apps look up the app group's own container, so a
  test names a directory of its own), a `CSQLite` system-library target for `Index`, `Security` and
  the keychain store behind `#if canImport(Security)` in `Secrets`, `sysctl` and `posix_spawn`
  branched (with `/proc` standing in) in `SSHProcess`, and `AgentCore` using the mirrored
  `ProviderCapabilities`/`ProviderFileSystemFlags` rather than `import FileProvider`. When you add a
  `#if`, put the existing code in the Darwin branch byte-for-byte, and never `sed` a rename across
  the file that defines it. `cargo test` for `helper/` runs on Linux too.
- **App bundles need a Mac.** `scripts/mac-build.sh` syncs the tree to `$MAC_HOST:~/sshdrive`,
  runs xcodegen, `swift test` and an ad-hoc signed `xcodebuild` (`app` or `test` argument to run one
  half). `MAC_HOST` and the other settings of the machine come from `.env` at the repo root, which
  is not in git; `.env.example` lists them. On Linux: edit code, then run the script.
- **The VM measures; the Linux suite proves.** A behaviour of macOS or of a server is measured on
  the VM (or on a real Mac, for anything Finder draws), written into `docs/quirks/macos.md` or
  `docs/quirks/servers.md` as a row with its version and date, taught to `SystemModel`/`ServerModel`
  as a rule keyed on that row's anchor (the `QuirkID` or `ServerQuirkID` constant whose value it
  is), and defended by a scenario named for what it checks. A new macOS release is a new column in
  the quirk table, not a new test. A VM session is finished when the Linux suite is green. What
  cannot be modelled at all - Finder's drawing, Gatekeeper/AMFI, LaunchServices, TCC, real timing,
  real key agents, servers we do not own - is listed in `docs/design/testing.md` and stays a
  manual check.
- **`docs/design/` is the source of truth.** When code and doc diverge, the doc wins unless the
  divergence was a deliberate decision; then change the design page that covers it, in place, so the
  page still describes one system.
- **The version comes from `VERSION`.** `scripts/set-version.sh <x.y.z>` writes it and stamps
  `project.yml`, `helper/Cargo.toml`, `Cargo.lock`, `Config/Version.swift` and the cask;
  `scripts/set-version.sh --check` names anything that disagrees and runs before every build. The
  Info.plists carry `$(MARKETING_VERSION)`/`$(CURRENT_PROJECT_VERSION)` and no literal.
  `CFBundleVersion` is the integer `major*10000 + minor*100 + patch` (0.1.4 is 104), because
  LaunchServices compares it as a number to choose between two copies of the bundle.
- **The CLI is silent by default.** A command that changes something prints nothing on success: the
  exit status is the answer. Prompts that need an answer, warnings and errors are printed whatever
  the flag says (warnings and errors on stderr). `-v`/`--verbose` restores the full report, including
  what the agent relays while the command runs. Reporting commands (`list`, `show`, `status`, `pins`,
  `doctor`, `logs`) print either way. The flag is an `@OptionGroup` per subcommand, so it is typed
  after the subcommand.
- **Delegate.** The top-level session orchestrates: it hands scoped briefs to Opus subagents for
  reading and coding, and uses Sonnet for mechanical work (renames, boilerplate, file moves, test
  scaffolding).
- **Write like the rest of the repo.** Plain, present tense, no preamble, no hype. Docs and comments
  describe what the thing does now, for someone reading it a year from now without the diff; they do
  not narrate changes, fixes or past defects. A date belongs to a measurement, never to a decision.
  A page does not repeat what a declaration states - a flag list, a schema, a table of protocols or
  identifiers - because the copy falls behind the code: it keeps the decision, the reason and the
  measured fact, and names the file that declares the rest.
- **Say the thing, not a label for it.** Comments, docs, test names and assertion messages say what
  they mean, or name a file in words: no id, number or letter that has to be looked up somewhere
  else, and no new scheme of them. A measured behaviour is cited from a page under `docs/` as a link
  to its row (`docs/quirks/macos.md#<anchor>`, relative to the page) and from code by saying what
  the behaviour is; an anchor appears in code only as the value of a `QuirkID` or `ServerQuirkID`
  constant. The list under "Things a coder gets wrong without the doc" has no numbers for the same
  reason: cite one of its items by saying what it says.
- **Do not run mutating git commands** (commit, push, checkout, branch, merge, rebase, reset, add, …)
  unless explicitly asked. Read-only git is fine.

## The testbed (`testbed/`)

Twelve real SSH servers: Debian and Alpine targets, every login-shell shape, an external
`sftp-server`, keyboard-interactive, `MaxSessions 2`, a busybox `find` without `-cmin`, a two-hop
`ProxyJump` chain, and a real Tailscale SSH node (`ts-ssh`: `tailscaled` serves SSH itself, so `none`
auth and a Go `pkg/sftp` subsystem). `docker compose up -d` in `testbed/`, on the Mac that hosts the
build VM. `testbed/.env` must exist first (`cp .env.example .env`, then a Tailscale auth key):
`TS_AUTHKEY` uses compose's `${VAR:?}` required form, so without it every `docker compose` command
in that directory fails, not just `ts-ssh`.

**Read `testbed/README.md` before using it.** The addresses, the account table, the keys and
passwords, the `~/.ssh/config` stanzas, the per-service smoke tests and the traps are there:
readiness is the SSH banner and not an open port, a `-J` chain needs the jump host's key in
`known_hosts` already, killing an `ssh` that used `-J` leaves its `-W` children alive, a published
port can be dead while the container is healthy, containers see every connection as coming from the
docker bridge gateway, and a re-seed needs `.testbed-seeded` deleted.

## Docs map

Everything under `docs/design/` is one page per subject. Read the page, not the whole directory.

| Page | What a coder finds |
|---|---|
| `docs/design/goals.md` | Goals and non-goals: SFTP only, no GUI, no trash, no multi-user; the auth promise and its exceptions |
| `docs/design/platform.md` | The File Provider, OpenSSH and launchd facts every other choice rests on, each with what it forces on us; minimum macOS 14 |
| `docs/design/components.md` | The four processes, why the agent owns everything, why each identifier and entitlement is what it is, the group-container layout |
| `docs/design/locations.md` | `config.json` field by field, and how a location reuses `~/.ssh/config` through `ssh -G` (attribution by diffing against `-F /dev/null`, the fixed override set) |
| `docs/design/secrets.md` | The askpass token protocol, the prompt classification table, keychain keying, the two-pass collect connection, touch-key refusal, the authentication deadline and its re-arm, and `known_hosts` handling |
| `docs/design/extension.md` | What the extension answers itself, the system-call to agent-action table, error mapping to `NSFileProviderError`, the XPC shape, FileHandle passing, the read-only WAL reader and the code requirement |
| `docs/design/item-index.md` | How the schema is applied, stored times, identifier rules, the content and metadata version formulas, one-transaction listings, anchors and the working set, no tombstones, backup + restore-into-live + reconcile |
| `docs/design/names-and-attributes.md` | Case and UTF-8 collisions, mode -> capabilities and `fileSystemFlags`, no trash and Finder's wording, local xattrs, Finder tags through `tagData`, `.DS_Store` |
| `docs/design/writes.md` | The temp+rename upload protocol, case-only renames, the post-upload `lstat`, the in-flight set, the conflict check and conflict copies, stale temp files, recursive delete |
| `docs/design/offline.md` | Situation -> behaviour table, the circuit breaker and its bounded waiting, the backoff as a reconnect schedule, `NWPathMonitor`, `ConnectTimeout=15`, when `disconnect(reason:)` is used |
| `docs/design/symlinks.md` | The lexical inside-the-root check under two root spellings, the relative rewrite, the `readlink` per link, what Finder draws, hidden-link collisions |
| `docs/design/ssh.md` | The exact `ssh` command lines, master and mux rules, orphan cleanup and its kill, exit classification, `ProxyJump` chain building, the login-shell env snapshot, the channel probe |
| `docs/design/sftp.md` | Wire-protocol scope, pipelining, the transfer scheduler and what the six-fetch ceiling bounds, per-request deadlines, why not a library |
| `docs/design/change-detection.md` | The three tiers and the ladder between them, scope and poll schedule, the sweep's two `find` invocations, the heartbeat wrapper, the helper's deployment and NDJSON protocol, the mass-deletion guard |
| `docs/design/root-set.md` | The `materialized`/`pinned`/`viewed` reasons, the 256 cap and the tier-0 rotation, no per-folder refresh, and where the eviction and pin timers live |
| `docs/design/eviction.md` | The 5-minute loop, what the TTL measures, TCC, the opaque eviction errors, `evict --all` and its fallback |
| `docs/design/pinning.md` | Markers versus the kept effect, the three invariants and the five-situation table for nested items, `contentPolicy`, the Finder context menu, the decoration badge |
| `docs/design/cli.md` | What each command decides beyond its `help` text, the verbosity rule, `logs` and its two-halved predicate, how `status` is built and the capability report it prints |
| `docs/design/security.md` | The security properties, the `RelativePath` chokepoint and canonical root, and how remote commands run (`sh -s`, the sentinel, quoting) |
| `docs/design/packaging.md` | Bundle layout, CI, the cask postflight/uninstall/zap, `KeepAlive` semantics, upgrade handover, the release flow, signing and notarization credentials |
| `docs/design/testing.md` | The testing principle, what a seam is and where the seams are declared, `SystemModel`/`ServerModel`, and what stays a manual check |
| `docs/design/future-work.md` | Explicitly out of v1, including the worked-out inotify tier design |

Beside them:

| Path | What it is |
|---|---|
| `docs/quirks/README.md` | The quirk catalog's rules: what a row must carry and how its anchor is named, how the models' constants tie to the rows, the macOS versions and servers a measurement can name |
| `docs/quirks/macos.md` | Every measured macOS behaviour, one row each under a word anchor, with the version and date it was measured on, the design page that acts on it and the scenarios that defend it |
| `docs/quirks/servers.md` | The same for servers; `ServerModel.ServerProfile` is built from these rows |
| `docs/troubleshooting.md` | User-facing: organised by what a `doctor` line says, and by what can look wrong when `doctor` is green |
| `docs/release.md` | The release procedure: what `release.sh` does, what Apple material it needs, what must be true first |
| `testbed/README.md` | The twelve services, accounts, `~/.ssh/config` stanzas, smoke tests and traps |
| `README.md` | The user-facing introduction |

## Things a coder gets wrong without the doc

A page name in brackets is a page of `docs/design/`.

- Transport is the system **`/usr/bin/ssh`**, spawned by absolute path with `argv[0]` set to it, plus our own SFTP v3 client in Swift: never a `PATH` lookup, never libssh2, Citadel or swift-nio-ssh (`ssh.md`, `sftp.md`).
- The master is `ssh -N` with `ControlPersist=no`, or `ssh` forks away and the agent loses its pid, stderr and exit. `ControlPath` is `$TMPDIR/sshdrive-<id8>`, never `%C`, which collides for two locations on one host and overruns the 104-byte socket limit (`ssh.md`).
- Mux clients run `-F /dev/null -o BatchMode=yes -o ProxyCommand=/usr/bin/false`, or a missing socket makes `ssh` open a *second, unsupervised* connection. A mux client that exits before its channel opened is "master lost", never an auth failure (`ssh.md`).
- **`ProxyJump` is never handed to `ssh`:** `ssh -G` resolves it, a location's own `sshOptions` included, and each hop becomes the agent's `ProxyCommand` with the master's overrides plus `ControlMaster=no` **and `ControlPath=none`**. Write `-o ProxyCommand=…` before `-o ProxyJump=none`, and double a nested hop's `%h`/`%p` once per level (`ssh.md`).
- A location that passed the collect connection's first pass runs `IdentityAgent=none` for good; only `agentDependent` locations ever consult a key agent (`secrets.md`, `ssh.md`).
- askpass holds nothing: it sends the agent a one-time `SSHDRIVE_ASKPASS_TOKEN`, the prompt, `SSH_ASKPASS_PROMPT` and its parent `ssh`'s argv. Keychain items are keyed from `ssh -G`, never the alias, and the **host-key question arrives with `SSH_ASKPASS_PROMPT` unset**, so it is classified by its own text (`secrets.md`).
- Authentication has a **60 s deadline from spawn**, which contains the 15 s `ConnectTimeout`. A refused password (`passwordRefused`) is never retried until the user acts, since retries lock the account; a refused key or host key gets the slow retry, a deadline stop only the presence re-arm (`secrets.md`, `offline.md`).
- Every remote path goes through the **`RelativePath` chokepoint**: the SFTP layer has no string-path API, zero components is the root, and system filenames, CLI paths, sweep output and helper events all pass the same constructor (`security.md`).
- **No tombstones.** A deleted row takes its pin marker, xattrs and `roots` rows with it, and a re-created path is a new item; a deletion that takes a marker rewrites `pins.json`, or a restore would pin whatever is created there next (`item-index.md`, `pinning.md`).
- `content_version` is `"\(size)-\(mtime)-\(generation)"` with whole-second mtime at **every tier**, so a tier change is invisible. `mtime_ns` and `inode` feed change detection only and are **reset to null after every upload of ours** (`item-index.md`, `writes.md`).
- The extension reads `index.sqlite` read-only in WAL mode; the agent is the sole writer. A reader that is not ready, any SQLite error, or `meta.reconciling` hands the call to the agent; **never `.noSuchItem`** - that deletes the user's file (`extension.md`, `item-index.md`).
- A row is a finished item: `capabilities`, `fs_flags`, `kept` and `link_target` are derived and stored by the agent. The extension never re-derives them and never walks ancestors (`extension.md`).
- Every exec channel runs exactly `sh -s` with the script on stdin and values single-quoted through `set --`. Each script prints a random 128-bit sentinel first and the agent discards everything before it, because rc files print on non-interactive startup (`security.md`).
- **Nothing on the server runs bare.** The heartbeat wrapper starts the sweep and the helper `< /dev/null` and kills what is left after 60 s without a 15 s heartbeat or on EOF; sshd reaps no background child whatever `ClientAliveInterval` says, so the wrapper is the only kill there is (`change-detection.md`).
- Sweep windows come from the **server's** clock (`date +%s`, stored only after the results are applied) and use `-cmin`, falling back to `-mmin` on **every** busybox, which has no `-cmin`: that fallback is the ordinary NAS path, not a legacy case (`change-detection.md`).
- The mass-deletion guard holds listing-derived deletions removing >= half a directory and >= 20 items (or emptying a non-empty root), re-checking at 5 and 30 min. Helper delete events apply at once. A fetch of a held item fails `.cannotSynchronize`, never `.noSuchItem` (`change-detection.md`).
- Uploads go to `.sshdrive-upload-<mac8>-<uuid>`, then a non-overwriting `rename` (create) or `posix-rename@openssh.com` (overwrite), `setstat` of the mode, and an `lstat` for the version. Never write in place (`writes.md`).
- A path with an upload in flight sits in the **in-flight set** and change detection skips it; otherwise our own writes come back as remote changes (`writes.md`).
- The conflict check compares size and mtime from a fresh `lstat` **and** `generation` from the row: the wire cannot carry generation, and without it a same-size same-second remote change is overwritten (`writes.md`).
- `allowsTrashing` is never set (no trash); xattrs and Finder tags stay local and hash into the metadata version; `.DS_Store` is a local-only row with its bytes in `local_content` (`names-and-attributes.md`).
- Symlinks are native items, **never followed**, shown only if a lexical check keeps the target inside the root under either spelling (canonical or as typed); absolute in-root targets are rewritten relative; failures are omitted from enumeration (`symlinks.md`).
- Pin markers (`pin_state`) live in the index, the sole authority. **A change to a path's explicit state first clears every explicit state beneath it, silently and from Finder too, then rewrites and anchors the changed row and every known descendant row**, because kept, the badge and capabilities are cached per item (`pinning.md`).
- What stops a kept item being evicted is its **eager `contentPolicy`**, not `allowsEvicting`, which the system reports from `isDownloaded` whatever we serve. An eviction that reaches a kept item anyway is **re-asserted**, not read as an unpin (`pinning.md`).
- The SFTP wire gives status classes, not errno: `ENOSPC`, `EEXIST`, `ENOTEMPTY` and `EXDEV` all arrive as bare `FAILURE`, so ask a second question (`lstat`, `statvfs`, `readdir`). OpenSSH's `SSH2_FXP_SYMLINK` takes its two paths in the **opposite order from the draft** (`sftp.md`).
- **A CLI `pin` on a path nothing has listed ends with `getUserVisibleURL` and one `lstat` of the replica:** the system ingests nothing from the working set alone, and that lookup is what makes it enumerate the chain (`pinning.md`).
- **Finder tags are the item's `tagData`, never an xattr,** an `NSKeyedArchiver` archive stored and served opaquely; an item that does not return it loses the tags on the next re-download. Only xattrs the system considers syncable reach us (`names-and-attributes.md`).
- A corrupt index is restored **into** the live database with `sqlite3_backup_init`, never by replacing the file (the `-wal`/`-shm` sidecars and the extension's reader belong to the old inode), then reconciled under `meta.reconciling` (`item-index.md`).
- The domain's `displayName` is the **bare nickname**: the system prepends the app name itself. `set nickname` is one `add(domain)` with the same identifier, which renames in place and keeps the cache and pending uploads (`platform.md`, `locations.md`).
- **A folder is enumerated once, ever.** Revisiting it in Finder, or a remote change landing while it is open, produces no container-enumerator call; everything after the first listing arrives through the working set (`root-set.md`).
- **The system believes whatever version a `modifyItem` reply carries,** so a conflict copy must `evictItem` the item, retrying with a doubling backoff from 0.25 s while the system refuses it as non-evictable, and signal the working set. **A `createItem` at a taken name is answered with an item, never an error:** `.filenameCollision` retries for ever, and the collision error renames the *server's* item (`writes.md`).
- A custom action's activation rule binds **`fileproviderItems`** (lower-case p) as a **key path**, not a `$` variable; either mistake drops the entry silently. `fileproviderctl evaluate <path>` checks it (`pinning.md`).
- Finder contributes only **"Download Now"** / **"Remove Download"**, and no "Keep Downloaded" for us. Our two actions land **at the bottom of the menu** and on the window background, **never on the sidebar row**, so a whole location is pinned only from the CLI (`pinning.md`).
- **Every sentinel's NUL is printed by a `printf` of its own,** or `printf` reads `\0` and the digits after it as one octal character and a sentinel beginning with a digit is never found (`ssh.md`, `security.md`).
- **Every `sh -s` script is one `{ … }` group ending in an `exit`,** so the shell reads it whole before any of it runs and the heartbeat reader cannot eat the script's tail off the same stdin (`security.md`).
- **The heartbeat wrapper's traps: heartbeats are read from a descriptor duplicated in the parent (`exec 7<&0`), every subshell clears the `EXIT` trap, and the stamp is `touch`ed, never `:`-redirected,** or it kills its own healthy child. The `sleep`-and-mtime watchdog is the ordinary Linux path: Debian's `sh` is dash (`change-detection.md`).
- **A `ForceCommand internal-sftp` account may answer an exec channel with a plain sentence,** `This service allows sftp connections only.`; the probe reports it, like SFTP framing, as "no shell access (ForceCommand)", never "shell output unusable" (`security.md`).
- **`limits@openssh.com` sizes the request, not the window:** the chunk size is the server's and the depth of sixteen is ours (`sftp.md`).
- **An SFTP channel is a mux client of the master** (`ssh $MUX -s <host> sftp`), read through the same `ByteStream` an exec channel hands over, defined in `SSHProcess`. `SFTPSubprocess`, which spawns an `ssh` of its own, is a test path only (`ssh.md`, `sftp.md`).
- **stderr distinguishes no key-agent state:** a missing, dead or locked agent and a refused key all end in a bare `Permission denied (publickey)`. The socket probe, before the spawn and again after the exit, decides; `agent refused operation` only corroborates (`ssh.md`).
- **SFTP `opendir` follows a symlink,** so every listing re-`lstat`s its own directory before `readdir`, or a directory swapped for a link to `/etc` is read straight through (`security.md`).
- **The six-fetch ceiling bounds an eager subtree, not the queue:** foreground opens arrive all at once, so a transfer past the ceiling is admitted and counted, never refused (`sftp.md`).
- **A directory listing is written in one transaction,** inside which the index's transaction helper nests as a `SAVEPOINT`; row by row, a 10,000-entry directory times out `ls` of the mount (`item-index.md`).
- **The `MaxSessions` probe asks "may I hold three channels at once"** and proves a channel open by completing the SFTP handshake, since `ssh` spawns whether or not the session was granted. The answer is cached per location, and only a full budget is taken from the cache on trust (`ssh.md`).
- **The collect connection of `add` runs to 300 s, not 60,** because a person is at the keyboard for it; the master `add` brings up afterwards carries the 60 s (`secrets.md`).
- **The CLI exports an object** for the collect connection's relayed prompts: the agent's listener gives a `sshdrive` peer the CLI callback interface and every other peer but askpass the extension's (`secrets.md`, `extension.md`).
- **The CLI's stdout is unbuffered:** the agent writes relayed prompts through the file descriptor, and a buffered `print` would land out of order behind them when stdout is a pipe (`cli.md`).
- **The xattr hash is what makes a change the agent makes to the stored blob, such as a restore, reach the system.** It prevents no retry loop: the system never re-offers a tag change (`names-and-attributes.md`, `item-index.md`).
- **A `.DS_Store` written into the mount never reaches the extension;** the local-only path exists for other writers (`names-and-attributes.md`).
- **A local-only row survives a listing that does not mention it,** or the first listing after the create takes the user's file (`item-index.md`, `names-and-attributes.md`).
- **Every symlink a listing reports costs a `readlink`.** One the server refuses hides that link alone; one the connection fails fails the whole listing, or Finder drops the link until the directory is listed again (`symlinks.md`, `sftp.md`).
- **A refused `ln -s` is a sync error, not a message:** the create succeeds locally and comes back as the item's `uploadingError`. Only `sshdrive debug calls` prints our sentence (`symlinks.md`).
- **`launchctl kill` plus `open -g` does not reinstall the agent** - launchd brings the old binary back first. Copy the bundle in, then `sshdrive agent restart -v`, and check the `interfaceVersion` it prints (`packaging.md`).
- **macOS asks for Local Network access in the app's name on first connect** to a LAN address, which every NAS is; nothing suppresses it, so the docs say to expect it (`platform.md`, `packaging.md`).
- **`signalErrorResolved(.serverUnreachable)` is the only thing that flushes a queued write;** neither `signalEnumerator` nor the connection coming back does (`offline.md`).
- **The system re-offers a queued write on a doubling backoff and never re-issues a failed `fetchContents`,** so the agent reconnects on the breaker's backoff unprompted and retries a read that meets a dead connection once through the breaker; never a write (`offline.md`).
- **The system does not time out an `enumerateItems` held the full 60 s** the breaker may hold a call for; Finder draws a static progress ring for the wait, with no alert (`offline.md`).
- **`disconnect(reason:options:)` works from inside the extension.** It passes `.temporary`, which keeps Finder's "Delete" button off the reason, and the replica listing and queued writes survive until the agent lifts it (`offline.md`, `extension.md`).
- **From `fetchContents`, `.noSuchItem` and `.cannotSynchronize` both leave the item in place;** the "never `.noSuchItem`" rule is about `item(for:)` alone (`change-detection.md`, `extension.md`).
- **A pending edit on an item reported deleted comes back as a `createItem`** at a path the server still holds, so the save lands as a conflict copy under a new identifier: the mass-deletion guard must hold deletions of pending items (`change-detection.md`, `writes.md`).
- **Sleep and wake are IOKit, and the constants do not import:** the messages are spelled out (`0xE0000280` / `0xE0000270` / `0xE0000300`), the presence read is `CGEventType(rawValue: ~0)`, and will-sleep must be acknowledged with `IOAllowPowerChange` (`ssh.md`).
- **`launchctl setenv` does not reach a launchd agent on macOS 26,** so an override for the agent is a file in the group container (`secrets.md`).
- **`scripts/mac-build.sh` rsyncs with `--delete`, wiping the Mac's `build/` every run,** so run `signed` last (the comment at its rsync says why).
- **The local-attributes blob is encoded with `JSONEncoder` and `.sortedKeys` is load-bearing:** without it the blob's hash moves within one process and the system re-reads every item (`item-index.md`, `names-and-attributes.md`).
- **The power notifications are delivered on a dispatch queue, never the main run loop:** the agent parks in `dispatchMain()`, so a source on `CFRunLoopGetMain()` is never called. The build VM cannot sleep, so only a real Mac's sleep moving `sshdrive debug power`'s counters shows delivery works (`ssh.md`).
- **`-cmin` and `-printf` each cost a `stat` per entry, and that is what a sweep spends;** the incremental sweep of a million-file tree is under a second, which is what the 60 s cadence is sized against (`change-detection.md`).
- **Every sweep root is spelled `./name`:** `find` has no portable `--`, and a directory named `-name` would be read as an option. The prefix is stripped before the `RelativePath` constructor (`change-detection.md`).
- **A sweep root whose bytes are not valid UTF-8 never reaches `find`** (`set --` is a String pipeline); it is listed at tier 0 in the same cycle instead (`change-detection.md`, `security.md`).
- **busybox `find --version` prints an error and exits 0,** so the flavour probe reads the `busybox` banner and the `-cmin` answer, and `SweepPlan` refuses `-cmin`/`-printf` on busybox whatever the probe claims (`cli.md`, `change-detection.md`).
- **The sweep's server timestamp is stored only after its results are applied;** a truncated sweep, or one with a hit whose listing the connection failed (`LocationRuntime.isConnectionFailure`), stores nothing, or the change is outside every later window. A directory's own listing failure does not hold the window (`change-detection.md`).
- **A directory rename rewrites `held.dir` as well as `held.path`,** or the guard's re-checks re-list a name that no longer exists and never resolve (`item-index.md`, `change-detection.md`).
- **The reconcile walk runs after `add(domain)`, never inside `start()`,** because it reads the replica; a walk that hits its deadline or item cap still clears `meta.reconciling`, or the domain stalls for ever (`item-index.md`).
- **A CLI command naming a location is a touch:** a folder is enumerated once ever, so a user working from a terminal makes no File Provider request and the location would otherwise sit at the 10-minute cadence (`change-detection.md`, `root-set.md`).
- **The working set asks the agent while its reader is not ready, and never answers an empty change set** (the system reads it as "up to date" and drops the change). `.serverUnreachable` is only for an unreachable agent, because fileproviderd throttles it (`item-index.md`, `extension.md`).
- **The orphan control-socket sweep matches on the socket type, not the name:** `$TMPDIR` is shared and `sshdrive-` is not ours alone, so each candidate is `lstat`ed and only `S_IFSOCK` counts (`ssh.md`).
- **atime is not in the TTL's `max`:** the system advances it on its own minutes after a fetch. It is read and logged; `last_fetch` and the later of the replica's and the row's mtime decide (`eviction.md`).
- **A decoration's Info.plist keys are the bare `Identifier`, `BadgeImageType`, `Label` and `Category`,** and `BadgeImageType` is a **UTI conforming to `com.apple.icon-decoration.badge`**, never an asset name; every mistake is silent (`pinning.md`).
- **`evict --all` is one call on the root container only while nothing is *or has just been* pinned;** otherwise it fails as a whole and falls back to walking the materialized set per file with the write path's backoff (`eviction.md`, `pinning.md`).
- **The helper cannot be started `< /dev/null` *and* fed on its stdin:** the wrapper stays the only reader of the pipe and relays each line into a FIFO (`RemoteScript.stdinRelay`). The relay fragment already ends in `;`, and a `;;` is a dash syntax error (`change-detection.md`, `security.md`).
- **A hash the build embeds in a binary is not the hash of that binary:** `--version` prints the SHA-256 the helper computes of its own executable, so the size-plus-`--version` fallback is the same check as `sha256sum` (`change-detection.md`, `security.md`).
- **Tier 2 needs an exec channel it can *hold*, not merely open,** so at `MaxSessions 2`, where the probe and the sweep share the one spare channel, the helper is refused (`ChannelBudget.allowsPersistentExecChannel`) (`ssh.md`, `change-detection.md`).
- **The helper's `ready` line is what the ladder settles on,** never the channel opening, since `sh` may print anything. A non-UTF-8 path travels as `path_b64` (`change-detection.md`).
- **The helper's deployment is the one exception to the `RelativePath` chokepoint:** `SFTP` exposes `HelperDirectory`/`HelperFile`, a probe-chosen absolute directory plus one filename component, and nothing on the File Provider path can build one (`security.md`, `change-detection.md`).
- **The helper is uploaded to a temp name and renamed,** because writing over a running executable fails `ETXTBSY` on Linux and kills it on macOS; and a `SIGKILL`ed wrapper runs no `EXIT` trap, so the next deployment sweeps its relay FIFO (`change-detection.md`, `writes.md`).
- **`aarch64-unknown-freebsd` has no prebuilt `rust-std`,** so the helper's FreeBSD target is x86_64 only; the musl targets link with `rust-lld` and need no `cross` (`packaging.md`).
- **A provisioning profile only authorises the certificate it was issued for:** signed with another certificate, every restricted entitlement fails and the agent is killed at exec, though it notarizes and staples. `scripts/release.sh` compares the two and drops the entitlement (`packaging.md`, `components.md`).
- **`xcrun notarytool store-credentials` cannot run over ssh,** so a headless release notarizes with an App Store Connect API key; a read-only key notarizes but **cannot create a provisioning profile** (`packaging.md`).
- **`SMAppService.unregister()` returns before launchd has dropped the job,** and a `register()` too soon leaves the old bundle's launch constraint, killing every spawn. The `unregister` role polls `launchctl print` and then waits a 5 s grace; `AgentLifecycle.registerAndVerify` pings and repairs (`packaging.md`).
- **The agent handles SIGTERM itself** and exits 0: death by signal is an unsuccessful exit, which `KeepAlive` restarts at once, mid-upgrade from the old bundle (`packaging.md`).
- **`add(domain)` can report `NSCocoaErrorDomain 4099` after the call has landed,** so `addDomain` re-reads `NSFileProviderManager.domains()` before believing the error (`locations.md`).
- **`sshdrive logs` reads fileproviderd's lines too,** always passes `--info`, and spells `/usr/bin/log` absolutely because zsh has a `log` builtin (`cli.md`).
- **A pending upload survives a bundle replacement and can be re-offered after it,** so the same write can arrive twice; the conflict check turns the second into a conflict copy, not a loss (`packaging.md`, `writes.md`).
- **A zsh harness must spell `${=K}`.** zsh does not word-split an unquoted parameter, so `ssh $K …` passes every option as one argument and fails with `keyword batchmode extra arguments at end of line`, while a latency run "passes" its checks for absence (`docs/quirks/servers.md`).
- **LaunchServices registers no plugin of a quarantined bundle nobody has launched,** and the agent runs anyway, so the install looks finished. The cask's postflight assesses, then strips `com.apple.quarantine` before it unregisters and opens; `doctor` checks it (`packaging.md`).
- **A remote script never signals `kill … 0`:** Tailscale SSH puts every session in `tailscaled`'s process group, so that kills the account's other sessions and their connections. The wrapper signals `-$$` and the child by pid (`change-detection.md`).
- **The one `ssh` that can read the server's identification string is the collect connection,** run at `DEBUG1` with the `debug` lines stripped before classification; the SFTP extension set is the second evidence. "Not OpenSSH" and "not identified" stay different answers (`cli.md`, `ssh.md`).
- **`ssh` ends every stderr log line with CRLF, and in Swift `"\r\n"` is one `Character`,** so `split(separator: "\n")` finds nothing; normalise line endings on **unicode scalars** before splitting (`cli.md`).
- **The helper's stream is per connection, so re-opening it is a step of `ReconnectSequence`, after the SFTP channels,** not left to the next cycle. `DomainManager` runs one sequence at a time per location, each step checking its connection's generation, and starts the stream without awaiting it (`change-detection.md`, `offline.md`).
- **A tier failure is permanent only for the typed server facts the design lists, and only for the connection** (at most 30 min on one that stays up); `ChangeDetector.permanence(of:)` answers transient for anything else, since the helper's stream dies with every connection. A sweep failure costs only its cycle (`change-detection.md`).
- **"helper upload failed" is two verdicts** (`HelperDeployment.uploadFailureIsPermanent(after:)`): a hash that came back and disagreed is permanent; a size match nothing could vouch for is transient, or a location parks at sweep against a server that is fine (`change-detection.md`).
- **A channel that did not open says nothing about `MaxSessions` unless the master is alive.** `ChannelProbeVerdict` caches only `ssh`'s own refusal on a live master; a dying connection records nothing, and anything else is inconclusive, used for that connection and asked again (`ssh.md`, `cli.md`).
- **A LaunchServices record for a second copy of the app (the DMG's) answers every registration of the installed one,** and no appex registers. The postflight and the app launch run `lsregister -u` on every other record path before forcing; `doctor` lists them (`packaging.md`).
- **The cask's postflight is a legacy `postflight do` block, because `postflight_steps` runs sandboxed** away from LaunchServices, where nothing registers and retrying does nothing; the caveats give `open -a "SSH Drive"` (`packaging.md`).
- **Two network path changes can overlap, and the older must not finish last:** changes arrive in order through one stream, every gate records a change before any acts on it, and a change stops once a newer one has started (`networkPathChanged`); otherwise a stale "down" leaves locations with no path, which fail every call and schedule no retry (`offline.md`).
- **Every `ssh` that authenticates runs `-o UseKeychain=no`,** or Apple's `ssh` takes a key's passphrase from the login keychain, `add` never stores it, and every reconnect behind a locked screen fails. Mux clients do not carry it, and only Apple's `ssh` accepts the keyword (`secrets.md`, `ssh.md`, `cli.md`).
- **A wake or a path change behind the locked screen makes no early attempt on an auth or host-key stop; the unlock makes it** (`retryStopNow` answers `deferredToUnlock`). An unlock is never merged into a locked attempt, and `refusalBudget` allows four in any ten minutes (`offline.md`, `secrets.md`).
- **A sweep's closing marker is its opening marker, so only the sweep's reader may consume it:** `ExecChannelOpening` takes the opening sentinel and pushes the rest of that read back, and `SentinelParser` looks for a second marker only with `expectsAClosingSentinel` (`security.md`, `change-detection.md`).
- **The heartbeat wrapper ends when its child has:** it runs `kill -0` on the child once per heartbeat, or a crashed child leaves the channel open until the agent's deadline, and ignores `SIGPIPE` from the fork onward, so a relay write to an exited child cannot end the wrapper before its kill (`change-detection.md`, `security.md`).
- **A helper death the Mac's sleep explains is not a tier failure:** when the clock that counts sleep ran >= 45 s past uptime between the agent's heartbeats (`ChangeDetectionLadder.sleepMayOutlastWrapper`), never the wall clock or the helper's last byte, it costs no hold or note (`change-detection.md`, `cli.md`).
- **Every root is a directory, and a pinned file is never one:** a pin gives the directory it sits in the `holdsPin` reason. Neither pin reason is stored; `RootSet(stored:markers:directoryPins:)` reads them from the markers. A root that has gone is listed through `reconcileNearest` (`root-set.md`, `pinning.md`, `change-detection.md`).
- **Every child `Spawn.run` starts has an empty signal mask and every signal at its default action** (`POSIX_SPAWN_SETSIGMASK`, `POSIX_SPAWN_SETSIGDEF`), or it inherits a libdispatch worker's blocked signals and the agent's ignored SIGTERM, and `Spawn.terminate`'s TERM reaches no `ssh` (`ssh.md`).
- **`enumeratorForPendingItems()` lists downloads as well as uploads, both `isUploaded` false;** `PendingItem.awaitsUpload` leaves out an item downloading and not uploading, or a held deletion strands its download for ever (`change-detection.md`, `item-index.md`).
- **The helper's root set is spelled the index's way (`media/raw`), never the sweep's (`./media/raw`):** the helper compares bytes, and a sweep-spelled exclusion matches nothing. `excludedSweepPaths()` is tier 1's alone; an exclusion prunes only the walk of its own recursive root (`change-detection.md`).
- **A root that has gone is never a `delete`:** the sweep's `gone` record and the helper's `root_gone` make the agent list the root and then the nearest surviving directory (`reconcileNearest`), so the guard applies and a rename is found (`change-detection.md`, `root-set.md`).
- **A sleep with no power message is noticed on the clocks, on a timer that counts sleep:** every 15 s `DomainManager` runs the wake path when the clock that counts sleep ran 45 s past uptime, and `WakeWatch` makes one sleep run it once (`offline.md`, `ssh.md`).
- **A location's `secrets` is not the list of items it can use, so `remove` reads `ssh -G` as well** (`KeychainCleanup`): an item goes only when no remaining location names it, in `secrets` or `secretsInQuestion`, or can use it (`cli.md`, `locations.md`, `secrets.md`).
- **The system never retries a `.cannotSynchronize` on its own;** only `signalErrorResolved(.cannotSynchronize)` does, so `CannotSynchronizeRetry` sends it while the pending set may hold one: after a reconnect, after a cycle that changed the item or its directory, and every 30 minutes (`change-detection.md`).
- **A cycle takes the full-sweep requests before it lists, not when it ends,** or a request that arrives mid-listing is lost until the 30-minute insurance pass. A request after the take runs the next cycle at once, unless the gate holds no connection (`change-detection.md`, `cli.md`).
- **A sleep stops uptime and nothing else, in the harness as on the Mac** (`ResilienceHarness.passTimeAsleep`). The breaker's 60 s debounce and four-in-ten-minutes window count sleep (`continuousNow`); its backoff, wait bound and slow retry stay on uptime (`offline.md`, `testing.md`).
- **No interval the agent decides on is on the wall clock.** Time the server and the user live through is on `continuousTime()`, time awake on uptime; the wall clock is for times of day (`last_fetch`, the TTL), and `StoredTime` carries a moment across a restart (`change-detection.md`, `item-index.md`, `offline.md`, `secrets.md`, `root-set.md`).
- **The login-shell snapshot runs in a session of its own** (`Spawn.run(newSession:)`, `POSIX_SPAWN_SETSID`, never with `POSIX_SPAWN_SETPGROUP`), or an interactive shell started on a terminal stops on `SIGTTOU` until the timeout (`ssh.md`).
- **A `set` that re-keys a location and an `add` that rolls back settle keychain items by `remove`'s rule,** and `set` lets go of the old items only once the change has gone through (`KeychainCleanup`) (`cli.md`, `secrets.md`).
- **`remove` takes the helper off a server by the account `ssh -G` resolves, never by what was typed** (`HelperCleanup`), sharing one `ssh -G` per command line with the keychain step (`cli.md`).
- **The catch-up sweep lists what a full tier 0 cycle lists, not just the root set:** both read `tier0Paths(fullSweep:)`, which adds every known directory under a pin (`pinnedSubtreeDirectories`) (`change-detection.md`).
- **A clock that starts at boot has no "long ago":** something that has not happened yet is nil, never zero, and readings from two boots are never subtracted (`StoredTime` checks `bootIdentifier()`) (`change-detection.md`, `item-index.md`).
- **Every location start writes into the location root** (`probeRenameSemantics`), so a scenario that shows a change being missed makes that change under a root of its own, or the probe's listing finds it (`writes.md`).
- **A read's deadline counts sleep and carries its clock:** `ByteStream.read` takes a `ReadDeadline`, an instant together with the `TimeSource` it is on, so a read the Mac slept through gives up at the wake (`offline.md`, `change-detection.md`, `testing.md`).
- **`set option` is a connection change when `ssh -G` says it is** (`OptionChange`): it then runs the collect connection before saving, as `set host` does. Only the fixed override set and a short safe list are exempt; an unclassified keyword counts (`cli.md`).
- **`ssh -G` prints only the last `ProxyJump` hop normalised,** so `JumpHop.parse` reads every hop, URI or plain, as `ssh` does, and refuses with the hop named one it cannot read rather than guess (`ssh.md`).
- **A `createItem` with `.mayAlreadyExist` is the system offering back what it holds on disk, and an answer of no item deletes it.** `ReimportMatch` decides from an `lstat`; `ProviderService` fails every other create answered with nothing as `.serverUnreachable` (`writes.md`).
- **A File Provider manager keeps the domain object it was made from,** so one made from the identifier alone renames the mount to `SSHDrive-<UUID>` on a disconnect. `FileProviderReplica.manager` takes the domain from `NSFileProviderManager.domains()` (`locations.md`).
- **No module of the package looks up the app group's container, so no test can reach the installed app's.** `containerURL(forSecurityApplicationGroupIdentifier:)` is called in `Apps/` alone, everything else is handed its container, and only a locator creates one (`CreatingGroupContainerLocator`); `GroupContainerTests` fails on any other call (`testing.md`).
- **A `set` re-creates the domain only when the server or the account moves** (`OptionChange.movesServer`), behind `remote-path`'s pending-upload guard; a new key or login option keeps the domain, its cache and its pending uploads (`cli.md`).
- **A command saves `config.json` before anything it cannot undo,** so a save that fails leaves the location, its domain, runtime, helper and keychain items as they were (`cli.md`).
- **A domain is disconnected `.temporary`, and only for a refused password, a host key that changed or is not in `known_hosts`, or a moved root.** The disconnect outlives the agent, so the agent reconnects in `ReconnectSequence` before `signalErrorResolved`, whenever a runtime starts or exits (`offline.md`).
- **A content change without contents is refused `.serverUnreachable`, never uploaded:** nil contents would replace the server's file with nothing (`writes.md`, `extension.md`).
- **Every log line about a location starts with its identifier, written `privacy: .public`,** or `sshdrive logs <name>` drops it; a type that logs for one location takes the identifier (`cli.md`).
- **A kqueue reading the helper could not make in full is a `rescan`, never an emptied directory:** a failed `readdir` or an `lstat` failing with anything but `ENOENT` keeps the last complete reading, since an empty one deletes every entry past the guard (`change-detection.md`).
- **`sftp-server` lists a directory the account cannot search as empty, with no error,** so an empty listing of a directory the index holds names in `lstat`s one of them, and any failure but `NO_SUCH_FILE` fails the listing (`change-detection.md`, `sftp.md`).
- **Nothing tells the helper that a mode has come back,** so every 15 s (`RETRY_INTERVAL`) it retries refused watches and unreadable directories and writes `rescan` for each once it can (`change-detection.md`).
- **The kqueue build holds a descriptor per watched directory,** so the helper raises its soft `RLIMIT_NOFILE` at startup (on macOS and FreeBSD only to `kern.maxfilesperproc`) and refuses, complains once and retries a directory past it (`change-detection.md`).
- **A directory a sweep cannot read is named (`unreadable`), kept in the index's `unreadable` table and listed once a sweep no longer names it; the window is never held,** and `find`'s stderr is never parsed (`change-detection.md`, `item-index.md`).
- **The helper reports a directory `rescan` only once `walk::can_list` says the account can list it,** an open plus a lookup, never `access(2)`, which Landlock can contradict; an inotify watch needs only read permission, so a watch is not a listing (`change-detection.md`).
- **Age never prunes the newest anchor:** a table age has emptied answers a held anchor with an empty change set, which the system reads as "up to date" (`item-index.md`).
- **A restore, or an emptied index, starts its anchor sequence past every anchor the replaced database issued** (2^40 past when that cannot be read), or a held anchor reads new rows as changes already seen (`item-index.md`).
- **The backup is written to `index.sqlite.bak.partial`, fsynced and renamed over, off the runtime's actor** through a read-only connection of its own (`item-index.md`).
- **The reconcile walk and the recovery at start take `isolation: isolated (any Actor)? = #isolation`,** so they run on the runtime: its `IndexWriter` must never be used from two threads at once (`item-index.md`).
- **The root set is ordered by a count, never a clock:** `roots.seen_order` and `listed_order` come from `IndexWriter.nextRootOrder`, so a step of the wall clock cannot reorder the viewed cap or the tier 0 rotation (`root-set.md`).
- **The detector's loop reads its schedule and starts its sleep in one turn on its actor, and a cancelled loop starts no sleep:** `nudge()` ends only a sleep that exists, and the sleep's own task inherits no cancellation, so the wait hands it on with `withTaskCancellationHandler` (`change-detection.md`).
- **The resilience harness turns work it cannot see into model time.** `settle()` steps the clock whenever its counters stop moving, and its wait is bounded by a count of looks, never real time. Anything a fake computes per request must be cheap or kept, and a short deadline needs short steps, or a scenario's `within:` measures the machine's load (`testing.md`).
- **Change detection waits for the reconcile walk,** and the release applies the waiting helper events before the full sweep; a cycle during the walk would have its deletions written back from the replica (`item-index.md`, `change-detection.md`).
- **An anchor expiry anchors every row again** (`anchorEveryRow`), and `meta.reanchored_rows` keeps the row cap from pruning the fresh anchor (`item-index.md`).
- **The index is closed before it is emptied:** `recoverIfNeeded` closes the runtime's writer, because one process's connections share a lock record and the `-shm` mapping (`item-index.md`).
- **The reconcile walk puts the folders the replica has listed back in the `viewed` set,** since a folder is enumerated once ever (`item-index.md`, `root-set.md`).
- **A helper stream is sent the root set again when it comes up,** since a cycle sends a new set only to a running stream and the set can change before `ready` (`change-detection.md`).
- **The walk a recovery owes is written to `index.sqlite.reconciling` before the recovery touches the database,** or a start that dies mid-way leaves an index without the flag that answers every row `.noSuchItem` (`item-index.md`).
- **The flag goes in with the backup's rows:** the restore copies the backup to `index.sqlite.bak.restoring` and sets `meta.reconciling` there first, because the extension's reader stays open (`item-index.md`).
- **A dropped runtime closes its index** (`dropRuntime`, `shutdownAll`), or it keeps the lock and `-shm` mapping the next runtime's truncate needs (`item-index.md`).
- **Only `SQLITE_NOTADB` and `SQLITE_CORRUPT` from the open make the start rebuild the index** (`IndexWriter(unopenedAt:)`); any other failed open does not start the location (`item-index.md`).
- **A scenario that counts the driven clock's sleepers counts every timer the agent parks there,** the index upkeep loop's and `DomainManager`'s 30-minute recheck among them: count with `sleeperCount(until:)`, or call `stopIndexUpkeep` and wait for `recheckIsScheduled` to answer false first (`testing.md`).
- **`meta.reconciling` is the debt:** only a walk that ends clears it (one cut off by its deadline or item cap included), and a walk that cannot resolve the mount runs nothing and leaves it set for the next start or `sshdrive debug reconcile` (`item-index.md`).
- **A walk's end and `debug reconcile --force` take turns per location** (`inReconcileTurn`): the walk's check and release come wholly before the command's hold or wholly after its flag, or the forced walk runs beside cycles and helper events (`item-index.md`).
- **A row the reconcile walk writes for a file the system reports materialized takes the walk's time as its last fetch,** or the first eviction pass takes every old cached file (`item-index.md`, `eviction.md`).
- **An anchor expiry walks the mount for deletions the system never read,** anchoring every identifier with no row, and leaves alone `.DS_Store` and every item the pending set lists (`item-index.md`).
- **A listing error is the directory's only when the connection did not cause it** (`LocationRuntime.isConnectionFailure`); it stays in `listing_errors` until a listing succeeds, the row goes, or `RootSet.watches` says the set no longer watches it, checked only on a rebuild from the materialized set (`change-detection.md`, `cli.md`).
- **An exit is classified on what the stderr pipe holds, not on what its reader thread has read:** `StderrCollector.text` takes what is left in the pipe first, or the line `ssh` wrote just before exiting, the one the class rests on, is lost (`ssh.md`).
- **A child of `Spawn.run` holds its own stdin, stdout and stderr and no other descriptor of the agent's** (`POSIX_SPAWN_CLOEXEC_DEFAULT` on Darwin), or a pipe end leaked into an unrelated child holds that pipe's end of file until the child exits (`ssh.md`).
- **A helper removal `set helper off` cannot make is owed, not dropped:** `helperRemovalOwed` is saved with `helper: false`, attempted at the end of the next reconnect sequence from what `config.json` says, and cleared after that attempt whatever it decides, or by `helper on` (`change-detection.md`, `cli.md`).
- **Only a location that runs the helper keeps it on a shared account** (`HelperCleanup.runsHelper`), or two locations that both turned it off each keep it for the other (`change-detection.md`).
- **`unmount` drops what is not uploaded,** so it refuses while `unsentChanges` is non-zero unless `--force` (`cli.md`).
- **A `pins.json` write that fails has to be seen and made again** (`pinsSidecarFailure`): a restore takes its markers from that file. `status` shows it, and every eviction pass and the next marker change retry (`pinning.md`).
- **A server move keeps the pin markers and nothing else of the old server's** (`IndexWriter.forgetServer`): each marker row waits for its path as `hidden = 4` until a listing names it (`item-index.md`, `pinning.md`).
- **At tier 2 a listing the connection failed asks for a full sweep at once** while the gate holds the connection: a missed request deadline drops only its channel, and nothing else would reconnect before the 30-minute insurance pass (`change-detection.md`).
- **A listing rewrites its directory's own row only when what the directory grants has changed** (`RowBuilder.accessChanged`), or every save of ours re-anchors the directory (`item-index.md`, `change-detection.md`).
- **A create answered with no item and no error removes the item from disk,** and `SystemModel` settles `CreatedItem` the same way (`writes.md`, `testing.md`).
- **A connection is checked against the root its index recorded before anything uses it** (`meta.remote_root`, `RootCheck`): SFTP `realpath` follows links, so a moved root is the `rootChanged` stop, never retried, while a root that does not resolve is an ordinary failed attempt (`security.md`).
- **A disconnect the extension makes is the agent's to lift:** the system starts no extension for a disconnected domain, so the agent reads `NSFileProviderManager.domains()` once a minute and settles every location. An instance reconnects only a disconnect it made itself (`offline.md`, `extension.md`).
- **A server move forgets what the old server answered:** `CapabilityCache.forgetServer` keeps only the server version the move's own collect connection read, so the first connection probes the new server instead of trusting the old one's full channel budget (`ssh.md`, `cli.md`).
- **A helper removal is owed to one server:** a `set` that moves the location clears `helperRemovalOwed` in the same save, making the removal first over a connection to the old server that is still up (`cli.md`, `change-detection.md`).
- **The server probe leaves nothing on the server:** only a location that runs the helper tests the directory, and removes what it made; the deployment makes it (`helperMkdir`), and a removal reads the directory a probe named (`knownHelperDirectory`) (`change-detection.md`, `cli.md`).
- **`pins` counts nothing for a marker that waits for its path,** since the waiting row keeps the old server's type and size (`StatusIndexReader.pinEntry`) (`cli.md`, `pinning.md`).
- **A conflict copy's path is in the in-flight set from before the rename that places it until its row is written** (`RemoteWriter`, `LocationRuntime.recordConflictCopy`), or a listing gives it a row first and the save fails (`writes.md`).
- **A sweep's hit on a directory lists it only where a listing is owed** (`listsOnAHit`): a root, under a pin, contents already in the index, or a kept listing error. Any other has never been opened, so only its own row changes; rows for its contents are anchors the system reads and drops (`change-detection.md`).
- **A cycle at tier 2 waits for the helper's stream before it takes the full-sweep requests** (`bringUpHelper`, 10 s at most once a connection is up), or a wake, its reconnect and the stream's start each cost a sweep (`change-detection.md`).
- **The helper reports a link as `f`,** so evidence never rewrites a link's row, nor one whose kind it contradicts; the directory it is in is listed instead (`change-detection.md`).
- **The system lists a link as materialized and never evicts it,** so no eviction route offers one and no total counts it (`eviction.md`).

## Glossary

- **root set** - the bounded directory set every tier watches: `materialized` + `pinned` directories (recursive) + `holdsPin`, the directory each pin sits in (one level deep) + `viewed` (least recently enumerated evicted past 256; kept across agent restarts). The two pin reasons are read from the pin markers and never stored, and every root is a directory. Nothing else is polled (`root-set.md`).
- **working set** - the File Provider change stream. Only ever a change stream, never a listing; `enumerateItems` on it returns nothing (`item-index.md`).
- **anchor** - an `anchors` row (sequence number + changed identifier + kind) replayed by the working-set enumerator; expiry answers `.syncAnchorExpired` and triggers a full sweep, a re-anchor of every row and a walk of the mount for deletions the system never read (`item-index.md`).
- **reconcile** - rebuilding the index from the system's replica by walking the mount and calling `getIdentifierForUserVisibleFile(at:)`, under `meta.reconciling`, which stalls all service (`item-index.md`).
- **pin / excluded / kept** - `pinned`/`excluded` are markers on a path; **kept** is the effect at an item (nearest marker at or above it is a pin). Kept is what everything acts on (`pinning.md`).
- **tier 0 / 1 / 2** - poll (SFTP `readdir`) / sweep (`find` over exec) / helper (our Rust binary, push ~1 s, real renames). `watchMode: auto` tries top down and degrades (`change-detection.md`). Tier 2 latency measured at 76-903 ms against tier 1's 60 s.
- **helper** - `sshdrive-helper`, the Rust crate in `helper/`. Uploaded to `~/.cache/sshdrive` over SFTP, hash-verified against `Contents/Resources/helper/manifest.json`, run on one held exec channel under the heartbeat wrapper, and speaking NDJSON back. `helper on|off` per location; `HelperDeployer` puts it there, `HelperStream` reads it (`change-detection.md`).
- **sweep** - one exec-channel `find` pass over the root set within a window from the **server's** clock; also the 30-min insurance pass. **full sweep** = window opened to the last recorded server timestamp, run on reconnect and on fresh anchors (`change-detection.md`, `item-index.md`).
- **metadata version** - content version + mode/uid/gid + derived `capabilities`/`fs_flags` + effective `kept` + xattr hash. The system re-reads an item only when this moves (`item-index.md`).
- **generation** - per-row counter bumped when ns-mtime or inode evidence shows a change size+second-mtime cannot; it is what moves the content version (`item-index.md`).
- **breaker** - per-location circuit breaker, 2 s doubling to 60 s (300 s for a key agent that is not ready), failing calls fast; calls **wait** for an attempt already in progress, bounded by that attempt's own remaining 60 s. The backoff is also a **reconnect schedule**: the agent attempts unprompted when it expires. Auth and host-key failures stop the backoff and get a slow retry instead (5 min doubling to 30, and one attempt at once on wake, a path change or a screen unlock, which with the screen locked a wake or a path change leaves to the unlock); `auth`, a `set` change, `agent restart` or `debug breaker <name> --connect` retries at once. A deadline stop gets no timer, only the presence-gated re-arm (`offline.md`).
- **collect connection** - the verification connection the *agent* makes during `add`, `auth`, `set host|user|port|identity` and a `set option` that changes what `ssh -G` resolves (apart from the fixed override set and a short safe list), prompts relayed to the CLI; twice at most, `IdentityAgent=none` first (`secrets.md`).
- **in-flight set** - paths with an upload in progress; change detection skips them so our own writes never look like remote changes (`writes.md`).

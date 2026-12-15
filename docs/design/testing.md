# Testing

The whole suite runs on Linux, against models of macOS and of servers that encode every behaviour
measured so far. The Mac VM only measures: it seeds the models, and a green Linux suite is what
proves a change.

## The principle

In the owner's words:

> "I would like as much of the testing as possible to be done in a way that encodes mocks
> measured/known macOS behaviour and then exercises the codebase against all known issues
> identified in the past. If future macOS releases cause breakage, we can then add their
> behaviour into the encoded mocks and thereby unit test across all supported macOS versions
> (and each one's quirks) without needing to spin up VMs and such. The tests should be able to
> run 100% isolated on a Linux box. We should only use the VM to seed the macOS mocks into the
> tests."

## Running the suite

On Linux, where the suite is the gate:

```sh
cd Packages/SSHDriveCore
swift test
cd ../../helper && cargo test && cargo clippy -- -D warnings
```

No Mac, no VM, no network, no testbed, no `docker compose`. The testbed-backed tests in
`SFTPTests` and `SSHProcessTests` are gated on `SSHDRIVE_TESTBED=1` and skip: the testbed answers
the build VM and nothing else. So does the real keychain round trip, which Linux does not have.

Rows that need busybox skip by name on a box without it. `SSHDRIVE_TEST_BUSYBOX` names a busybox
binary to use instead: Alpine's static build (the `busybox-static` apk) runs on any x86_64 Linux.

### On a Mac

The same `swift test` must be green on a Mac too. It is the same scenarios against a different
box, not a second suite:

- Extra tests: the mirrored-constant assertions, which need Apple's frameworks (see
  [the extension's seams](#the-extensions-providercore)).
- Extra skips: rows whose premise a Mac cannot hold, each skipping by name
  (see [the box is a seam too](#the-box-is-a-seam-too)).
- macOS has no `timeout` and none of the shells some rows want, so start a long run detached and
  poll it.

```sh
scripts/mac-build.sh test     # sync, xcodegen, swift build + swift test on the Mac
scripts/mac-build.sh app      # sync, xcodegen, xcodebuild, ad-hoc sign
```

The Mac is `MAC_HOST`, from `.env` at the repository root (`.env.example`).

`Apps/` needs a Mac only to compile and sign.

!!! warning "Run `signed` last"
    `scripts/mac-build.sh` rsyncs the tree to the Mac with `--delete`, and there is no `build/` on
    the Linux side, so every run wipes the Mac's build directory.

### The testbed and CI

The testbed is twelve real SSH servers in Docker Compose, run **on the Mac that hosts the build
VM**. It exists to seed the rows of [servers.md](../quirks/servers.md) and to answer questions
the model cannot; no ordinary run needs it. `testbed/README.md` has the account table, the
`~/.ssh/config` stanzas and the per-service smoke tests.

`.github/workflows/helper.yml` builds and tests the Rust crate and cross-compiles its targets.
The tests run on a Linux and a macOS runner, since the inotify watcher builds only on Linux and
the kqueue watcher only on macOS and the BSDs.

## No decision under `Apps/`

`Apps/` is adapters: Apple types in, package types out, package types in, Apple calls out. A
reviewer should be able to read any file there in one sitting and find no branch worth testing.

| Target | What is in it |
|---|---|
| `Apps/Agent` | the three roles, the XPC listener and services, the IOKit/`NWPathMonitor`/`CGEventSource`/`SMAppService`/`launchctl` adapters, `ReplicaControlling` over `NSFileProviderManager` |
| `Apps/FileProvider` | [the extension](extension.md): `NSFileProviderReplicatedExtension`, the enumerator and observer adapters, `NSFileProviderItem` over an `ItemView`, the `NSXPCConnection` half |
| `Apps/CLI` | argument parsing, output formatting, the XPC client |
| `Apps/Askpass` | one prompt relayed to the agent |

A new rule the extension follows belongs in `ProviderCore` with a scenario. A new rule the agent
follows belongs in `AgentRuntime` with a scenario. Nowhere else.

Every module of `Packages/SSHDriveCore` builds and tests on Linux. `XPCInterfaces` (the `@objc`
NSXPC protocols and the configured `NSXPCInterface` whitelists, linked only by the four app
targets) has `#if canImport(Darwin)` file bodies and compiles to nothing off Darwin.

## The seams

A seam is a protocol in the package that stands in front of the platform. Its Darwin
implementation is an adapter under `Apps/` with no branch worth testing, its double needs no Mac,
and so every decision above it runs on Linux. Under `Packages/SSHDriveCore/Sources/`, the
extension's protocols are declared in `ProviderCore/` and the agent's in
`AgentRuntime/Seams.swift`, with their doubles in `AgentRuntimeTestSupport/`, apart from the
double of the keychain diagnostics, which is in `AgentRuntime/NullSeams.swift`. Three more seams
are declared in `Secrets/`, each with its double beside it: the keychain store, the
process-ancestry check and the `ssh -G` resolver.

### The extension's (`ProviderCore`)

Everything `Apps/FileProvider` would otherwise decide is in `ProviderCore`: the two enumerators,
the working-set change path and its fallback, the reader store and its readiness rule, item
construction, the trash contract, error selection and the two Finder actions. Every rule about
*which error* the extension answers is a rule about `ProviderFailure`.

Apple's identifiers, capability bits, `fileSystemFlags` bits, `changedFields` bits, content policy
and error codes are mirrored in the package, so `AgentCore` and `ProviderCore` need no
`import FileProvider`.

A mirror that drifted would be silent: the adapter keeps compiling and the Linux suite keeps
passing. `Tests/ProviderCoreTests/MirroredProviderConstantsTests.swift` and
`Tests/AgentRuntimeTests/MirroredAgentConstantsTests.swift` are one assert per constant against
Apple's own, compiled only where Apple's frameworks exist. They are the reason the suite also runs
on the Mac.

### The agent's (`AgentRuntime`)

Everything `Apps/Agent` would otherwise decide is in `AgentRuntime`. The seams are one value,
`AgentEnvironment`, and `DomainManager` is constructed with it rather than reading singletons.
That is what lets one process run two agents.

`AgentEnvironment.container` is the group container the agent keeps `config.json` and every
location's files in: the app group's own in the agent, and a temporary directory of the harness's
own in a scenario. The extension hands `IndexReaderStore` its container the same way. Only
`Apps/` looks the app group's own up, so no test can reach the installed app's container.
`controlSocketDirectory` is the only directory the orphan sweep and the stray-master sweep act on.
`AgentHarness` gives each harness a directory inside its own container, because those sweeps kill
`ssh` processes by the control path on their command line, and the real `$TMPDIR` holds the
masters of an installed agent and of every suite running alongside.

`AgentHarness` gives a scenario an `AgentEnvironment` it can drive, a `DomainManager` on it, a
real SQLite index and its own container, and a harness's agent works in that container and in no
other, a task a finished test left parked included. The container goes when the test that made it
ends, not when the harness is released, because a harness a closure or a parked task still holds
is never released. A task that outlives its container looks it up, finds none and fails. Nothing
it writes can bring the container back, because only a locator creates one: a `config.json` save
or a new domain directory fails once the container has gone.

The harness's `configWritable` stops every save of `config.json`, as on a full disk, while reads
answer what was last saved. A read-only container would not do: the release workflow runs the
suite as root, which writes into one anyway.

`AgentEndpoint.terminate(status:)` does not return `Never`: the real one calls `exit`, the harness
records the status, and `terminationShutsEveryMasterAndExitsZero`
(`AgentRuntimeTests/LifecycleScenarios`) asserts that SIGTERM exits 0.

On the driven clock (`VirtualAgentClock`) a sleep on `continuousTime()` that a sleep has passed
goes off at the next move of the clock, the wake. It is never in `requestedSleeps` and
`autoAdvance` never moves the clock for it, because the agent's look at its clocks re-arms one for
as long as it runs and every read with a deadline arms one (`ReadDeadline`).

## `SystemModel`

A simulated fileproviderd, Finder and launchd. It drives `ProviderCore` through the protocols
above exactly as the real one drives `Apps/FileProvider`, and behaves the way macOS was measured
to behave, with the version's quirk table deciding every difference.

The agent on the other side is `ModelAgent`: a scripted `AgentChannel` whose answers come from a
real `IndexWriter` on a real SQLite file. "An index with rows the replica lacks" means real rows,
and the extension's reader reads the same file. What is scripted is whether the agent is
reachable, what it answers to `indexReady`, and any answer a scenario is about in place of the
index's: a create's, a modification's or a reimported item's reply, or a listing or a fetch that
fails.

```swift
let harness = try ScenarioHarness(macOS: .v26_4)
try harness.serverCreates("note.txt")
let domain = try harness.addDomain()   // fileproviderd creates it and launches a provider
domain.openFolder()                    // one enumerateItems, ever
harness.clock.advance(60)              // the driven clock; nothing sleeps
XCTAssertEqual(harness.finderListing(), ["note.txt"])
```

| Part | What it simulates |
|---|---|
| `FileProviderD` | the replica (a tree of items with `isDownloaded`, size, versions, xattrs, `tagData`, content policy and pending state), the domain list, the working-set change stream, the sync-anchor bookkeeping, the pending-operation queue with its retry schedules, the operations it holds after `.cannotSynchronize`, `reimportItems(below:)`, the error throttler, the download scheduler with its concurrency ceiling, and the trash node. It calls `ProviderCore` exactly as fileproviderd calls the extension, including launching a fresh provider instance for every working-set signal |
| `Finder` | the user: `open`, `read`, `openAtOnce`, `create`, `symlink`, `duplicate`, `save` (the atomic-save shape), `rename`, `chmod`, `tag`, `setExtendedAttribute`, `delete`, a `walk` answered from the replica that never reaches the extension, and `contextMenu(for:)`, which evaluates an action's activation rule the way `fileproviderctl evaluate` does |
| `Launchd` | the agent job, `RunAtLoad`, `KeepAlive`/`SuccessfulExit`, SIGTERM, the login-item record, `unregister`'s asynchrony and the launch-constraint window, bundle replacement, quarantine and the plugin registration that depends on it |

`VirtualClock` is the only clock in the model. `advance` moves time, releases whatever the
simulated schedulers owe, and returns when everything queued has run. There is no real sleeping
in the suite.

### Quirks and versions

Every behaviour the model implements is keyed to a row of [the macOS quirk
catalogue](../quirks/macos.md), by the row's anchor; a version whose table says otherwise gets
the other behaviour.

```swift
public struct Quirk {
    public let id: QuirkID   // "failing-change-enumeration-is-throttled": the row's anchor
    public let statement: String
    public let measurements: [QuirkMeasurement]   // versions, value, source
}
```

`QuirkTable(for:)` resolves each row to the value measured nearest that version and **refuses to
resolve a row with no measurement covering it**. A scenario that depends on an unmeasured quirk on
a supported version fails loudly with the row's anchor rather than quietly taking someone's guess.

`MacOSVersion` has two columns, `26.4` and `26.6`, identical unless a quirk says otherwise. macOS
14 and 15 are the supported minimum and nothing has been measured on either. Every empty cell in
the catalogue is that work item, and a scenario reaching for one of those columns fails rather
than guesses. The rows on [the hold after
`.cannotSynchronize`](../quirks/macos.md#cannot-synchronize-is-held-until-signalled), [a held
listing in the pending set](../quirks/macos.md#held-listing-is-a-pending-download) and [what a
reimport offers](../quirks/macos.md#reimport-offers-each-item-as-a-create) were measured on 27.2
alone, which has no column: the model carries them on both, and `QuirkCatalogueTests` fails a row
like them that is carried without a `confidence:` note.

Where a value was taken once, bracketed rather than measured, or carried onto a column nobody
measured, the rule that reads it and the catalogue row both carry a `confidence:` note. Eight do:

- the window in which an eviction straight after a `modifyItem` reply is refused
  ([measured](../quirks/macos.md#evict-after-a-modify-is-refused))
- the single deferred atime advance ([measured](../quirks/macos.md#atime-is-advanced-deferred))
- the reading that the dividing line between [what the working set ingests and what it does
  not](../quirks/macos.md#ancestors-are-not-ingested-from-the-working-set) is a new container
  rather than a new item
- the unpin settle window ([measured](../quirks/macos.md#unpin-settle-window))
- the length of the window `unregister()` leaves open
  ([measured](../quirks/macos.md#unregister-returns-before-launchd-drops))
- the hold on an operation that failed `.cannotSynchronize`
  ([measured](../quirks/macos.md#cannot-synchronize-is-held-until-signalled))
- a held listing in the pending set, and the 15-66 ms before a signal's retry, of which the model
  takes the slowest ([measured](../quirks/macos.md#held-listing-is-a-pending-download))
- what a reimport offers and how each reply settles an item
  ([measured](../quirks/macos.md#reimport-offers-each-item-as-a-create))

## `ServerModel`

The remote half: a whole SSH/SFTP server universe in process, plus the parts that are honest to
run for real on Linux.

### `ServerProfile`

One value describing a server: `sftp` implementation, the advertised extension list in order,
`findFlavour`, `loginShell`, `forceCommand`, `maxSessions`, `sessionGrouping`,
`clientAliveInterval`, `reapsOrphans`, `clockOffset`, `umask`, `caseInsensitive`,
`renameOverwrites`, `hasSHA256Sum`, `hasMkfifo`, `unameSM`, `identificationString`, `auth`, and
the `quirks` list naming the rows of [servers.md](../quirks/servers.md) it carries.

There are twenty-one constants:

- the twelve testbed services
- five account variants of them that behave differently: `debianPassword`,
  `debianKeyOrPassword`, `debianBackgroundHolder`, `debianForceCommand`, `debianExternalSFTPQuiet`
- two servers measured in the field, `fieldDebian` and `fieldTailscale`
- two we have no access to and model anyway, `freeBSD` and `synologyDSM`

The extension sets are exact, because `sshdrive status` reads them. Go `pkg/sftp` advertises
exactly `hardlink@openssh.com`, `posix-rename@openssh.com` and `statvfs@openssh.com`; OpenSSH's
own server adds `fsync`, `lsetstat`, `limits`, `expand-path`, `copy-data`, `home-directory` and
`users-groups-by-id`.

### The three stand-ins

`FakeSFTPServer` and `FakeExecChannel` speak the same `SSHProcess.ByteStream` a mux client's stdio
does, so `SFTPClient`, `RemoteScript`, the sweep script, the sentinel, the heartbeat wrapper and
the helper's NDJSON reader all run unmodified.

**`FakeSFTPServer`** is a real SFTP v3 wire server over a `ByteStream` pair. It speaks the
protocol, not a mock of it:

- `SSH_FXP_VERSION` with the profile's extension list
- status classes and no errno, so `ENOSPC`/`EEXIST`/`ENOTEMPTY`/`EXDEV` all arrive as a bare
  `FAILURE`
- OpenSSH's reversed `SSH2_FXP_SYMLINK` argument order
- an `opendir` that follows a symlink, and a `readdir` carrying attributes but no link target
- `limits@openssh.com` values, `posix-rename` present or absent, and a plain `rename` that does or
  does not overwrite
- `ETXTBSY` on a write over a running executable, `mkdir` attributes filtered by the umask, and
  case folding

The server answers each request inside the client's own `write`, so a reply can reach the client
before the client has sent everything it meant to have in flight. A scenario about pipelining
depth sets `FakeSFTPStream.readdirWindow`, which holds `readdir` replies until a whole window has
arrived, as a link with any latency does. A read on the stream gives up on its deadline's clock
(`ReadDeadline`), and a read that ends first, answered or at the end of the stream, takes its
timer with it, so a scenario on the driven clock counts only the reads still waiting.

`SFTP.FakeTransport` remains the fast in-memory double for tests that do not care about the wire.

**`FakeExecChannel`** is an exec channel whose remote end is **a real POSIX shell on the box
running the tests**. It picks the profile's shell, prepends the profile's rc-file noise, applies
the `ForceCommand` refusal sentence where the profile has one, enforces `MaxSessions`, and models
the session's process-group policy with a real `setsid` or a shared pgid, so `kill -TERM 0` really
does or does not reach a bystander. The login shell replaces itself with `sh -s` or forks it as the
measured shell does, so `sh -s` leads the session's group exactly where it would on a server
([measured](../quirks/servers.md#wrapper-kills-itself-where-it-leads-its-group)). A scenario
needing a shell the box does not have (`fish`, `tcsh`, `zsh`) skips with a named reason. Each fake
server gives its shells a `$TMPDIR` inside its own directory, so what a killed wrapper leaves
behind - its stamp and mark files - stays on that server and goes with it.

The shell scripts are tested against real shells because three of the worst bugs this project has
had lived there: the `;;` dash rejects, the `{ … }` group the heartbeat reader would otherwise eat
off its own stdin, and the `printf "\0<sentinel>"` that ate its own sentinel.

**`FakeSSH`** is a small executable the package builds, installed at `SSHProcess.sshBinaryPath` as
the `TransportLauncher`'s "ssh", so `SSHInvocation`'s argv assembly, the spawn,
`ExitClassification` and `ControlSocket` run for real. It:

- binds a real `ControlPath` socket and answers `-O check` and `-O exit`
- honours or ignores `ControlPersist`
- prints the measured stderr sentences with CRLF line endings, and `remote software version …`
  only at `DEBUG1` and above
- invokes `SSH_ASKPASS` with the measured prompt strings, trailing spaces included
- applies OpenSSH's readconf first-setting-wins rule, and percent-expands a `ProxyCommand` before
  handing it to `/bin/sh`
- exits 255 with nothing on stderr when its remote command was killed by a signal
- makes each session the leader of a session and process group of its own, as sshd does, with
  Perl's `setsid`, which Linux and macOS both ship; a profile whose sessions share a group runs
  them in the stub's, where they lead none

### The box is a seam too

`ServerModel.HostTools` measures once per process what the machine running the suite can do. A
scenario that meets one of those bounds skips with the sentence it returns: a skip naming the
platform fact, never a silent `#if`. Three bounds apply:

| Bound | Rule |
|---|---|
| the local `find` | probed by what it accepts, not what it prints, because [macOS's `find` is BSD's](../quirks/servers.md#macos-find-is-bsd), as a server's is probed because [busybox `find --version` exits 0](../quirks/servers.md#busybox-find-version-exits-zero). A row needing *a* `-cmin` runs against GNU findutils on Linux and BSD `find` on a Mac; only a busybox profile is shimmed |
| non-UTF-8 names | the filesystem is asked whether it will hold one ([measured](../quirks/servers.md#apfs-refuses-non-utf8-names)). APFS will not, so the real-`find` half of the scenario that drops a non-UTF-8 sweep root from `find`'s argv (`SweepScenarios`) is Linux-only; its `partitionRoots` and SFTP-wire halves run everywhere |
| `PATH_MAX` and `sockaddr_un.sun_path` | read from the box, not written out ([measured](../quirks/servers.md#host-path-limits)). A harness tree deep enough to outrun a channel's 4 MB buffer is over the Darwin limit at Linux's dimensions, and every `open` then fails silently |

`FakeSSH` also tells `ControlSocket` what the kernel will call a running stub. The stub is a shell
script named `ssh`; Linux takes a process's short name from the script and XNU from the
interpreter binary, and macOS launch constraints `SIGKILL` a copy of any system shell, so there is
no binary to point a shebang at
([measured](../quirks/servers.md#process-name-comes-from-the-interpreter)).
`ControlSocket.masterProcessName` is the seam, and `install()` sets it to a name measured from a
probe script that prints before it sleeps.

The harness suppresses one artifact rather than asserting around it. A shell prints
`Killed`/`Terminated` on its own stderr when a foreground child dies by a signal, and dash writes
it to the *command's* redirected stderr
([measured](../quirks/servers.md#shells-report-a-signalled-child)), while a signal-killed remote
command [prints nothing at all](../quirks/servers.md#signal-kill-is-255-with-no-stderr).
`FakeSSH` hands the session its real stderr on fd 4 and points its own at `/dev/null`.

### Process-wide state in a concurrent suite

`swift test` runs the swift-testing suites concurrently with XCTest in one process, so anything
installed process-wide is shared. Two rules follow:

- A scenario that sweeps or kills by prefix passes the directory it acts on.
  `ControlSocket.sweepOrphans(in:)`, `liveMasterPIDs(in:)` and `killStrayMasters(in:)` default to
  the real `$TMPDIR`, which is the blast radius `agent stop` needs; a test passes one of its own.
- A suite that installs `SSHProcess.sshBinaryPath` (which decides which stub every `ssh` in the
  process is) is `.serialized`, and its bed stops its agent before putting the path back.
  Otherwise a `DomainManager` handed to a detached task outlives its bed, goes on reconnecting on
  the breaker's schedule and dials the next scenario's stub.

## The resilience suite

A location is meant to be added once and then forgotten: whatever the laptop, the network or
the server does in the meantime, once it is over the location is connected again, at the best
change-detection tier the server supports, with an index that agrees with the server. The
resilience suite holds the agent to that. It drives one location through an adverse sequence in
virtual time, lifts the fault, waits the shortest quiet period the recovery policy allows, and
then checks convergence.

**`ServerModel.FakeRemoteHost`** is one in-process server. Its SFTP side is `FakeSFTPServer`
on the real wire, and its exec side answers each script the agent sends - the server probe, the
helper's interrogation, `date +%s`, the sweep's `find`, the helper's `watch --json` - in the
format the agent parses, from the same tree. A file a scenario changes on the server is seen by
an SFTP listing, by the sweep's window and by the helper's event stream alike, and the helper the
agent uploads is the file the interrogation hashes. The host's master conforms to
`SSHProcess.RemoteMaster`, and `AgentRuntimeTestSupport.FakeHostLauncher` hands it to
`SSHBackedTransport.establish`, so everything after authentication is the shipping code: channel
1, the root check, the channel probe and its cache, the server probe, the deployment, the stream.

Faults are set on the host and reach the agent the way real ones do, with the stderr real `ssh`
prints and the real `SSHExitClassifier` deciding what it means: a link that is unreachable or
black-holed, sshd refusing or never sending its banner, refused keys, refused passwords and changed
host keys for N attempts, a severed or half-open connection (with `ServerAliveInterval`'s 45 s
death), exec channels refused, `MaxSessions` changed at runtime, a stalled probe or `find`, an SFTP
request that is never answered, a helper that is slow to say `ready`, never says it, goes silent,
walks a new root set in silence, writes an `error` or `overflow` line or is killed, a wiped cache
directory, a missing root, a full disk. A refused password goes through the agent's own askpass
broker as a prompt, so the classification reads the same record of it that it reads on a Mac.
`ResilienceHarness` adds the Mac's side: the network path, sleep with and without the will-sleep
message, time asleep, a sleep with no power message at all, a jump of the wall clock, an agent
restart over the same group container, and a reboot: the restart with the Mac off in between,
uptime and the clock that counts sleep started again from 30 s under a new boot identifier. Time
asleep is a sleep as macOS has one: uptime stands still while the wall clock and the clock that
counts sleep run on, so no timer on uptime goes off during it and the agent's look at its clocks
finds it at the wake.

`ResilienceHarness.converged()` returns the violations, not a Bool. Each is a sentence that
begins with the name of the check that failed:

| Check | What converged means |
|---|---|
| `connection:` | the gate is connected and the breaker is not stopped |
| `tier:` | the tier is the best the server supports, with no permanent downgrade in force |
| `helper:` | exactly one helper runs, and a file written on the server reaches the index through a helper event within 3 s, with no sweep |
| `index:` | every change made on the server during the fault is in the index |
| `resolved signal:` | `signalErrorResolved` was sent after the last connect |
| `capabilities:` | `capabilities.json` holds the server's true channel budget and probe |
| `sessions:` | one master, holding the SFTP sessions its budget allows and one exec session for the helper, and never two helpers on one connection. A helper left behind on a half-open connection runs until its wrapper's 60 s heartbeat timeout, as it does on a real server |
| `effort:` | connect attempts stayed within the effort bound, and none were made once connected |

The scenarios are in `Tests/AgentRuntimeTests/ResilienceScenarios*.swift`,
`DetectionResilienceScenarios.swift` and `ConnectionResilienceScenarios.swift`, one per adverse
sequence. `ResilienceFuzzer.swift` builds a reproducible random sequence of faults, server
changes and user touches from each seed (SplitMix64, never the system generator), lifts
everything and checks convergence. `SSHDRIVE_RESILIENCE_SEEDS=<n>` runs seeds 1 to n,
`SSHDRIVE_RESILIENCE_SEED=<n>` replays one, and a failure prints its seed and step list.
`SSHDRIVE_RESILIENCE_LOG=debug` prints the agent's whole log with a failure. The breaker's
jitter is not seeded, so a replay follows the same steps but not always the same backoffs.

The harness advances the clock to each next deadline and lets the agent's tasks settle in between. A
settle looks at the agent's counters, pausing a millisecond each time, until three looks in a row
find nothing moved, and nothing in a run reads real time: a step still moving after 2,000 looks is
counted as a hot loop, which `converged()` reports under `effort:`, and a run that takes more looks
than its budget throws. A machine that stalls takes no looks while it stalls, and in a starved test
process the looks slow down with the agent's work, which then spans no more of them than on an idle
machine, so neither fails a scenario. The build VM has stalled the test process for 19.2 s while
`dasd` started background work (macOS 27.2, 2026-12-15). "Settled" includes the agent's log and SQL
activity, and the group container lives in `/dev/shm` where there is one: on a slow disk an atomic
write takes long enough that virtual time would run ahead of work still in flight and fire deadlines
the agent never really missed. The fake host computes each file's SHA-256 once for the same reason:
the hash is pure Swift, takes milliseconds in a debug build and more on a loaded machine, and every
restart of the helper asks for three. Nor can a settle see a task waiting for a processor, and one
that ends during such a wait moves the clock a step towards deadlines the agent would meet. So the
harness brings a location up in steps of a second and waits for the helper check's probe file in
steps of a quarter: it takes ten or twelve such settles in a row to reach the channel probe's
ten-second handshake or the helper check's three seconds, where five-second steps take two and one.

## The quirk catalogue

`docs/quirks/` is the inventory of measured behaviour: [macos.md](../quirks/macos.md)
and [servers.md](../quirks/servers.md). [The catalog's README](../quirks/README.md) has the
row format and the steps that turn a measurement into a model rule and a scenario.

Rows of macos.md are keyed to a macOS version. Rows of servers.md are keyed to a testbed service
or a real server, not to an OS version, so a new testbed image is the same kind of work as a new
macOS and wants the same walk.

The models name the rows they read, by their anchors: `SystemModel`'s `Quirks.swift` and
`QuirkCatalogue.swift`, `ServerModel`'s `ServerQuirks.swift`. Two tests keep the halves
from drifting:

- `QuirkCatalogueTests` asserts that every constant the macOS model resolves is a row of
  [macos.md](../quirks/macos.md), that every one resolves on both columns, that a row whose
  `26.4` cell is empty carries a `confidence:` note wherever the model uses it, and that the
  delays it takes from the rows on [a held
  listing](../quirks/macos.md#held-listing-is-a-pending-download) and [a
  reimport](../quirks/macos.md#reimport-offers-each-item-as-a-create) are the rows' values.
- `ServerProfileScenarios` asserts that every constant `ServerModel` implements is a row of
  [servers.md](../quirks/servers.md) and that every profile cites only implemented constants.

**The VM measures; it never proves.** A VM session that ends without a catalogue row, a model rule
and a green Linux suite has not finished.

### Adding a macOS version

1. Add the version to `MacOSVersion`.
2. Measure on a VM of that version against the testbed.
3. Walk **every** row of [macos.md](../quirks/macos.md) and record a value: confirmed, changed, or
   not measured. Not-measured is a legitimate answer and shows as an empty cell.
4. Walk every row of [servers.md](../quirks/servers.md) too where the session touched a server.
5. For each changed value, add a measurement and let the model branch on it.
6. Mark any value taken once, or bracketed, with a `confidence:` note in both the row and the rule
   that reads it.
7. `swift test --filter QuirkCatalogueTests` checks that no constant is in the model and missing
   from the catalogue.
8. `swift test` on Linux, green.
9. Update [the catalog README](../quirks/README.md)'s supported-versions table, and
   [the platform page](platform.md) if the minimum moved.

## Scenarios

A scenario is a regression test: a setup, an action and an assertion, named after the failure it
defends against. Its statement is the doc comment on its test function, which says what went
wrong or could go wrong and what the test holds the code to. A scenario is never deleted without
a reason, and the last cell of each quirk row names the files whose scenarios defend it.

Scenarios live beside the module they exercise:

| Where | What |
|---|---|
| `Tests/SystemModelTests` | the ones that need a simulated macOS |
| `Tests/AgentRuntimeTests` | the agent's own decisions |
| `Tests/ServerModelTests` | the wire and the shells |
| the module's own suite | the rest |

Some of the helper's scenarios are Rust tests in the helper crate. The resilience suite's are
named after the fault they apply.

| Covers | Mostly in | Design |
|---|---|---|
| the working set, anchors and enumeration | `WorkingSetScenarios` | [the extension](extension.md), [the index](item-index.md) |
| trash and symlinks as the system sees them | `TrashAndSymlinkScenarios` | [names and attributes](names-and-attributes.md), [symlinks](symlinks.md) |
| extension lifecycle, packaging and launchd | `LifecycleScenarios` | [the extension](extension.md), [packaging](packaging.md) |
| writes, conflicts, atomicity | `WriteScenarios`, `GuardScenarios` | [writes](writes.md) |
| the index | `IndexUpkeepScenarios`, `ListingScenarios`, `LargeListingScenarios` | [the index](item-index.md) |
| offline, the breaker, reconnection | `ReconnectScenarios`, `DisconnectScenarios`, `SeamScenarios` | [offline behaviour](offline.md) |
| eviction and pinning | `EvictionAndPinScenarios`, `EvictionAndPinningScenarios` | [eviction](eviction.md), [pinning](pinning.md) |
| change detection | `DetectionScenarios`, `SweepScenarios`, `DetectionResilienceScenarios` | [change detection](change-detection.md), [the root set](root-set.md) |
| remote execution and the helper | `ShellScenarios`, `HeartbeatScenarios`, `HelperShellScenarios`, the helper crate's tests | [security](security.md), [change detection](change-detection.md) |
| transport and `ssh` | `TransportScenarios`, `MasterScenarios`, `ProbeScenarios` | [SSH process management](ssh.md) |
| paths, names and attributes | `AttributeScenarios`, `NamesAndAttributesScenarios`, `RootCheckScenarios` | [names and attributes](names-and-attributes.md), [security](security.md) |
| the capability report and probes | `CapabilityScenarios` | [the CLI](cli.md) |
| `add`, `auth`, `set`, `remove`, askpass and the collect connection | `AddFlowScenarios` | [secrets and host keys](secrets.md), [the location model](locations.md) |
| resilience: an adverse sequence, then convergence ([the resilience suite](#the-resilience-suite)) | `ResilienceScenarios*`, `ConnectionResilienceScenarios`, `DetectionResilienceScenarios` | [offline behaviour](offline.md), [change detection](change-detection.md) |

`LifecycleScenarios`, `WriteScenarios` and `DisconnectScenarios` are each two files, one in
`Tests/SystemModelTests` and one in `Tests/AgentRuntimeTests`.

The packaging and lifecycle scenarios are the ones whose ground truth is a Mac: each asserts the
state machine on Linux, and the fact behind it is a runbook item.

### Not written yet

These behaviours have no scenario of their own. Unit tests not named for them cover several.

- the listener picks the interface by peer
- a stranger is dropped
- an agent error survives the trip
- a stalled replica call must not wedge the agent
- the conflict check reads `generation`
- a pending upload survives a bundle replacement
- nested transactions
- a local-only row survives
- the reconcile always clears its flag
- `held.dir` follows a rename
- a dead connection is retried once
- a pin change rewrites descendants
- a passphrase prompt truncates
- `RelativePath` refuses escapes
- the lexical containment check
- the profile names the signing certificate

## What stays a manual check

These stay VM runbook items. They are listed so that nobody mistakes a green Linux suite for proof
of them.

| Area | What only a Mac can show |
|---|---|
| Drawing | what Finder puts on the screen: the contextual menu's entries and their order, the badge's position, the dataless cloud badge, the static progress ring, the absence of a cancel control, the sidebar's composed label, the "downloaded from the Internet" dialog. The model evaluates activation rules and declarations; it cannot see pixels |
| Code signing, Gatekeeper, AMFI, notarization | that a provisioning profile must name the certificate the bundle is signed with; that an ad-hoc signature carrying `keychain-access-groups` is killed at exec; that `com.apple.application-identifier` on the agent makes launchd refuse it; that a stapled but unsigned DMG is rejected on the download path; that `notarytool store-credentials` cannot be run over ssh |
| LaunchServices, PlugInKit, `SMAppService`, launchd | the model reproduces the state machine, because that is what our code reasons about. Whether LaunchServices really declines to register a quarantined bundle's plugins, and whether a fresh user really needs no visit to System Settings, are measurements |
| TCC | that an agent's `stat` of its own domain's mount is allowed as `kTCCServiceFileProviderDomain` and draws no prompt |
| The real keychain and key agents | the data-protection keychain under an access group, 1Password and Secretive behind `IdentityAgent`, that `UseKeychain=no` sends a passphrase the login keychain holds to the askpass with the screen locked or not, a FIDO key's user-presence notice and PIN prompt, and the 60 s deadline firing against a touch |
| Local Network privacy | the prompt itself |
| Timing, throughput and scale | the model reproduces the shape - that the rotation bounds a cycle, that `-cmin` costs a `stat` per entry - never the milliseconds |
| The system's own schedulers | that the background-download scheduler takes 8-90 s to start an eager fetch on an idle headless Mac, and that a headless Mac throttles the working-set fetch at all. The model runs them instantly; a latency claim needs a Mac somebody is using |
| IOKit power delivery | `IORegisterForSystemPower` registers on the VM, but the VM refuses `pmset sleepnow`. A source on the main run loop was measured to receive nothing on a real Mac ([measured](../quirks/macos.md#main-run-loop-source-is-never-serviced-under-dispatch-main)); that the dispatch-queue delivery does is shown only by a real sleep moving the `willSleep`/`didWake` counters `sshdrive debug power` prints |
| The look at the clocks | that a `ContinuousClock` sleep goes off at a dark wake rather than up to 15 s later, and that the agent runs in a dark wake at all. A night on a real Mac shows it: `sshdrive debug power`'s `wake.sleepsSeenOnClocks` and `wake.runs` move once for each `DarkWake` line in `pmset -g log` that follows a sleep of 45 s or more, and for the `DarkWake to FullWake` line after one only `wake.messagesAlreadyAnswered` moves |
| Filesystem semantics | APFS's `relatime` behaviour, case-insensitive comparison of NFC against NFD, `XATTR_FLAG_SYNCABLE` at the kernel level, and whatever advances a materialized file's atime minutes after a fetch. The model encodes the observation, not the mechanism |
| Servers we do not have | a BSD *server*: FreeBSD's `sh`, FreeBSD kqueue and the helper's FreeBSD target (`aarch64-unknown-freebsd` cannot even be `cargo check`ed). A real Synology DSM box, its `sh` and its `max_user_watches`. armv7 hardware. The field Tailscale server: a behaviour that reproduces on the testbed's `ts-ssh` is evidence about Tailscale SSH, not about that machine |
| Real Finder-driven saves | by Pages, Numbers, Keynote, Microsoft Office and Xcode, none of which are on the VM |

A real BSD `find` is not on this list: macOS's `/usr/bin/find` is one, and the sweep-window and
non-UTF-8-root scenarios of `SweepScenarios` exercise the `.bsd` flavour against it when the
suite runs on the Mac.

# Components and identifiers

SSH Drive is four executables in one app bundle plus a helper binary uploaded to servers. The
background agent owns everything of consequence; the extension, the CLI and askpass are thin XPC
clients of it.

Two words are used strictly on these pages. **The agent** is SSH Drive's own background process. A
**key agent** is `ssh-agent`, 1Password, Secretive, or anything else that answers on
`SSH_AUTH_SOCK`; the literal `ssh` message `agent refused operation` refers to one of those.

## Bundle layout

```
SSH Drive.app                          (LSUIElement agent app, Developer ID signed, notarized)
├── Contents/MacOS/SSH Drive           host process: the background agent (SSH, SFTP, index,
│                                      change detection, eviction, XPC server)
├── Contents/MacOS/sshdrive            the CLI (symlinked into PATH by the Homebrew cask)
├── Contents/MacOS/sshdrive-askpass    SSH_ASKPASS program: relays ssh's prompts to the agent
│                                      (secrets.md)
├── Contents/PlugIns/SSHDriveFileProvider.appex
│                                      File Provider extension: a thin XPC client of the agent
├── Contents/Resources/helper/sshdrive-helper-<ver>-<os>-<arch>
│                                      static remote helper binaries + sha256 manifest
│                                      (change-detection.md, tier 2)
└── Contents/Library/LaunchAgents/org.shirls.sshdrive.agent.plist
                                       registered via SMAppService.agent
```

## The shared package

Everything the executables share is one Swift package, `SSHDriveCore`; its modules and what each
holds are in `Packages/SSHDriveCore/Package.swift`.

The four executables are adapters. They translate between Apple's types and the package and hold
no branch worth testing; a new rule belongs in `ProviderCore` or `AgentRuntime` with a scenario
([testing](testing.md)).

## What each process does

### Extension

Mandatory, sandboxed, ephemeral.

- Answers `item(for:)` and the working-set change stream from the domain's index, which it opens
  read-only ([the extension](extension.md)).
- Translates every other system call (list, fetch, create, modify, delete) into one XPC call to the
  agent and passes the reply back.
- Holds no state, opens no sockets, never writes the index.
- Its only other file I/O: the temp file the system gives it for fetched content, whose handle it
  passes to the agent to fill, and `domains/<id>/reader-state.json`, where it records the state of
  its index reader for `sshdrive doctor` ([the index](item-index.md)).
- Calls `disconnect(reason:options:)` on its own domain when the agent cannot be reached, and
  `reconnect()` when the same instance reaches it again ([the extension](extension.md)). This is
  the one case where a process other than the agent changes domain state, because the agent is
  not there to do it. Its other uses of
  `NSFileProviderManager` (the temp directory, `signalEnumerator`) change nothing.

### Agent

An invisible `SMAppService` login agent.

- Its plist sets `RunAtLoad` and `KeepAlive` with `SuccessfulExit` false: it runs from login rather
  than from the first mach lookup, comes back after a crash, and stays down after a deliberate exit
  until the next lookup ([packaging and install](packaging.md)). Running from login matters because
  the poll schedule, the eviction loop, the kept-subtree refresh and the wake handler are its own
  timers and would otherwise not run until Finder touched a domain.
- Owns the `ssh` processes, the SFTP sessions, the per-domain index, the change detection streams,
  the eviction loop, and the domain lifecycle (`add`, `remove`, `disconnect`, `reconnect`,
  `signalEnumerator`, `evictItem`). It disconnects a domain while its location is stopped on
  something only the user can end, and reconnects any domain the system holds disconnected once
  that is over ([offline](offline.md#when-disconnectreason-is-used)).
- Is the only writer of the index and, apart from the extension's `disconnect`/`reconnect` above,
  the only process that changes domain state through `NSFileProviderManager`.

### CLI

The only user interface, and a pure XPC client: every command is a request to the agent, so the CLI
never touches the network, the keychain or File Provider, and can be invoked through any path,
including the Homebrew symlink. Even `sshdrive add` does not run `ssh`: the agent makes the
verification connection in its own environment and the CLI only relays prompts to the terminal
([secrets](secrets.md)).

### askpass

The program `ssh` calls for every prompt. A pure XPC client that reads nothing itself: it forwards
the prompt to the agent with a one-time token and prints the agent's answer
([secrets](secrets.md)).

### Why the agent owns everything

- The agent is not sandboxed, so `ssh` reads `~/.ssh/config`, talks to `ssh-agent`, runs
  `ProxyCommand` and uses FIDO keys exactly as in a terminal. That is what makes the auth promise
  of [goals and non-goals](goals.md) true.
- The long-running watch streams ([change detection](change-detection.md)) live in the one process
  allowed to be long-running.
- The index has a single writer.

The cost is that the mount depends on the login agent being enabled ([the extension](extension.md)).

## Shared state

The app-group container is `~/Library/Group Containers/RWGDZAYBM8.org.shirls.sshdrive/`:

```
config.json                  schema version, the install's macId (writes.md), locations (no secrets)
domains/<location-id>/
    index.sqlite             path <-> identifier map, versions, last-fetch times, pins, xattrs
                             (written only by the agent; read by the agent and the extension,
                             extension.md)
    index.sqlite.bak         the agent's periodic backup of the index, restored into the live
                             database when the index is corrupt (item-index.md)
    index.sqlite.reconciling while a restore or a rebuild is under way: the reconcile walk it
                             owes, until the index's own flag holds that (item-index.md)
    index.sqlite.bak.restoring
                             during a restore: the copy of the backup that goes in, with the
                             reconcile flag set (item-index.md)
    pins.json                write-only copy of the pin markers, read only to restore them
                             after a rebuild (pinning.md, item-index.md)
    reader-state.json        the extension's last word on its read-only reader; the one file
                             the extension writes here (extension.md)
    capabilities.json        cached server probe (cli.md)
```

A `domains/<location-id>/` directory whose id `config.json` no longer names is deleted when the
agent starts: `remove --keep-files` leaves it behind, and so does a stranded domain the agent
removes at start ([packaging](packaging.md)).

Secrets (passwords, key passphrases) are never in `config.json`. They go in the keychain under
access group `RWGDZAYBM8.org.shirls.sshdrive`, keyed `password:<user>@<hostname>:<port>` or
`passphrase:<keypath>`, shared by every location that names the same item, and read and written
only by the agent ([secrets](secrets.md)).

## Identifiers

The fixed identifiers are declared in
`Packages/SSHDriveCore/Sources/XPCProtocols/Identifiers.swift`. The entitlements, the Info.plists,
the launchd plist and `project.yml` carry the same strings and are edited together with it.

macOS app groups are Team-ID prefixed, and the keychain access group is the same string as the app
group. The XPC mach service that the extension and the CLI connect to carries the app-group prefix
so that the sandboxed extension may connect to it. The `os.Logger` subsystem is the app's bundle
identifier; it and the log categories are declared in
`Packages/SSHDriveCore/Sources/Logging/Log.swift`.

The CLI and askpass are signed as part of the app with explicit signing identifiers. A bare tool's
default identifier is its product name, which would fail the agent's code requirement
([the extension](extension.md)).

A domain identifier is the location's UUID ([the location model](locations.md)). The system mounts
each domain under `~/Library/CloudStorage/` and derives the directory name itself
([platform facts](platform.md)).

## Entitlements

Every executable is signed with the hardened runtime.

The agent is not sandboxed ([security](security.md)). `keychain-access-groups`, which it carries, is
restricted and needs a Developer ID provisioning profile, which only a bundle can embed; the bundle
carries one, so the agent, as its main executable, is the only process with keychain access.

The extension is sandboxed. It carries the app group, which it needs to connect to the
group-prefixed mach service, and no network entitlement: it never opens a socket. Its File Provider
testing-mode entitlement is in debug builds only.

The CLI and askpass carry no entitlement. Bare executables in `Contents/MacOS` cannot embed a
profile, and these two need none: both are pure XPC clients of the agent ([secrets](secrets.md)).

!!! warning "A profile only authorises its own certificate"
    Signed with a different Developer ID Application certificate than the profile names, every
    restricted entitlement is unsatisfied: `amfid` answers `-413 "No matching profile found"` and
    the agent is SIGKILLed at exec, after notarizing and stapling perfectly
    ([packaging and install](packaging.md); gotcha 91).

# The CLI

`sshdrive` is the only user interface. Every command except `logs` is one XPC request to the agent
and its reply; the CLI runs no `ssh`, touches no keychain and calls no File Provider API. A
command that changes something prints nothing when it works.

## Conventions

- **Starting the agent.** If the agent is not running, the mach lookup starts it. If the lookup
  fails because no login item is registered yet (a fresh install whose postflight did not run),
  the CLI launches the bundle it lives in with `open -g` once, as the postflight does
  ([packaging](packaging.md)), waits for the service and retries. A registered but disabled
  item gets the Login Items instruction from [the extension page](extension.md) instead.
- **Prompts.** Every prompt is a hidden tty read. A script avoids them with flags: `--no-password`
  and `--trust-first` for `add`, `-y` for `remove`.
- **Verbosity.** A command that changes state prints only prompts, warnings and errors on
  success. `-v` / `--verbose` restores the full report: the `ssh -G` resolution, the attribution
  of each value against `~/.ssh/config` and, for `add`, the capability report. The flag belongs
  to each subcommand and is typed after it (`sshdrive add -v nas alec@nas`). The reporting
  commands - `list`, `show`, `status`, `pins`, `logs`, `doctor` - print either way.
- **`<name>`** matches a display name (`nickname ?? host`, what `list` prints), then a host,
  then a prefix of the location id. The first stage with any match decides, so `nas` names the
  location added as `nas` even when a nicknamed location also has host `nas`. A stage matching
  several locations is an error that names them. Display names are unique: `add` and `set`
  refuse one that is taken.
- **A command naming a location is a touch** for the change-detection cadence (gotcha 77).
- **A new host key** is accepted with `auth`. After a host-key stop `status` prints
  `sshdrive auth <name>`, preceded for a changed key by the `ssh-keygen -R` line that removes the
  old entry ([host keys](secrets.md#host-keys)).
- **A stop is named.** A command whose connection meets a stop of the location it names - `set`
  and `mount` list the root on the connection they start, and `auth` reconnects - fails with the
  location's name and the stop's sentence rather than "The server is unreachable.": the sentence
  the domain is disconnected with ([offline](offline.md)), or for a stop that leaves the domain
  connected what `status` says of it, as in "nas: the passphrase for ~/.ssh/id_nas is not stored;
  run `sshdrive auth nas`". `set` has saved its change by then, and `set` and `mount` have added
  the domain, as the agent does at its start for a location it cannot reach.

```
sshdrive <command> [args] [-v|--verbose]
```

## Commands

| Command | What it does |
|---|---|
| `add` | Create a location: resolve, connect once, probe, add the domain |
| `list [--json]` | Table: name, host, secrets, mounted, TTL, state |
| `show <name> [--json]` | Full detail of one location |
| `remove <name>` / `remove --all` | Remove the domain, config and the keychain items only it names |
| `mount <name>` / `unmount <name>` | Add or remove the File Provider domain without forgetting the location |
| `set <name> <key> <value>` | Change one setting |
| `auth <name>` | Ask for the password or passphrase a location needs, store it and reconnect |
| `status [<name>]` | Per-location state and the capability report |
| `evict <name> [path]` | Drop cached content |
| `accept-deletions <name> [path]` | Apply deletions the mass-deletion guard is holding |
| `pin` / `unpin` / `pins` | Keep paths downloaded; list the pin tree |
| `logs [<name>]` | The unified log for us and for fileproviderd about us |
| `doctor [--json]` | Check the install |
| `agent start`, `stop`, `restart` | Control the agent process |
| `debug ...` | Test and diagnosis hooks |

### `add`

```
sshdrive add [user@]host-or-alias[:port] [--nickname NAME] [--remote-path PATH]
             [--user USER] [--port N] [--identity PATH] [-o SSHOPTION]...
             [--jump HOP[,HOP]...] [--permissions mode|none] [--no-password]
             [--cache-ttl 1h] [--trust-first]
sshdrive add <nickname> [user@]host-or-alias[:port] [same flags]
```

The second form is the same command: a second positional argument makes the first the nickname,
because `sshdrive add nas alec@nas` is what people write.

| Flag | Effect |
|---|---|
| `--nickname NAME` | Name for the location and the Finder sidebar; defaults to the host |
| `--remote-path PATH` (also `--path`) | Directory to mount; defaults to the account's home |
| `--user`, `--port` | Used when the destination does not give them |
| `--identity PATH` | Key file to authenticate with; implies `IdentitiesOnly=yes` |
| `-o SSHOPTION` (also `--ssh-option`) | Extra `KEYWORD=VALUE` ssh option; repeatable |
| `--jump HOP[,HOP]...` | `ProxyJump` chain, `[user@]host[:port]` or `ssh://[user@]host[:port]`, comma separated |
| `--permissions mode` or `none` | Whether server mode bits become Finder capabilities |
| `--cache-ttl` | `15m`, `1h`, `12h`, `1d`, `1w`, `1mo` or `never` |
| `--trust-first` | Accept an unknown host key without asking (`StrictHostKeyChecking=accept-new`) |
| `--no-password` | Answer every password prompt with the skip ([secrets](secrets.md)): the location is key-only or is not created |

In order, `add`:

1. Has the agent run `ssh -G`. Under `-v` the resolution and its attribution against
   `~/.ssh/config` are printed ([locations](locations.md)).
2. Warns, at any verbosity, when the terminal's `PATH` or `SSH_AUTH_SOCK` differs from the login
   shell snapshot the agent will use ([secrets](secrets.md)), and when the resolved
   `proxycommand` is a hand-written `ssh` ([ssh](ssh.md)).
3. Has the agent connect once with the command it will use later, in its own environment (the
   collect connection, [secrets](secrets.md), [ssh](ssh.md)). The host-key question and any
   password or passphrase prompt are relayed to the terminal and stored on success.
4. Refuses a location that needs a touch or a one-time code on every connection, naming the key
   that asked for the touch and the `--identity` that avoids it ([secrets](secrets.md)).
5. Records the location, probes the server and adds the File Provider domain. Under `-v` the
   capability report is printed. It says so if the helper will be deployed
   ([change detection](change-detection.md), tier 2).

An `add` that fails at step 5, on a `--remote-path` the server does not have for one, removes the
domain, the config entry and the domain directory again, and the keychain items its collect
connection used are decided as [`remove`](#remove) decides a removed location's: an item no
location names or can use is deleted, and one a location can or might use stays and is recorded on
that location. `-v` prints the items deleted, and each item kept with the reason.

### `list`, `show`

`list [--json]` prints one row per location: name, host, secrets, mounted, TTL, state. The secrets
column is the location's `secrets`. The items it has in question, which it might use and may never
have used ([`remove`](#remove)), are left out of the table, where another host's password would
read as this location's; `--json` carries them as `secretsInQuestion`, as `show --json` and
`status --json` do, so a script that audits the keychain sees every item a location keeps.

`show <name> [--json]` prints the `ssh` binary and version, the `ssh -G` resolution, the
environment snapshot ([ssh](ssh.md)), whether the location runs with `IdentityAgent=none` or
through the key agent ([ssh](ssh.md)), the `ProxyJump` chain the agent built, the mount path and
the last error. Its `Auth` line prints the location's `secrets`, and a `Might use` line under it
the items it has in question, with one reason for all of them: `ssh -G` could not show whether
the location uses them. The cause for each item is in the `-v` output of the command that kept it
and in the log; a reason stored with the item would describe a configuration the user may since
have changed. `--json` carries the two lists as `secrets` and `secretsInQuestion`.

### `remove`

```
sshdrive remove <name> [--keep-files] [--force] [-y|--yes]
sshdrive remove --all
```

- Removes the domain and the config entry.
- Removes each keychain item the location names, in `secrets` or `secretsInQuestion`, that no
  remaining location can use. Items are keyed on what `ssh -G` resolves, never on a location
  ([secrets](secrets.md#keychain-keys)), and a location can use an item it does not name. So an
  item is kept when a remaining location names it in either list, and also when `ssh -G` of a
  remaining location, or of a hop it reaches its server through, resolves to the item's account
  or to the key file the item is the passphrase of. A kept item of the second kind is added to
  that location's `secrets`, so it goes with the last location that uses it.
- Keeps every item still in question when `ssh -G` fails for a remaining location or one of its
  hops, or when a remaining location reaches its server through a hand-written `ProxyCommand`
  that runs `ssh`, and adds those items to that location's `secretsInQuestion`, since it might
  use any of them. A passphrase is in question the same way on a remaining location with an
  identity file whose `%` tokens or `${…}` variables could expand to the item's path: `ssh -G`
  prints the file before `ssh` expands it. An item in question goes with the last location that
  might use it. A remaining location is resolved only while an item is undecided, so a `remove`
  whose items the remaining locations name, or that leaves no location, resolves none for the
  keychain.
- On the location's last connection, removes the helper binary and its directory from the server
  when no other location of this Mac that runs the helper logs in to the same `user@hostname:port`,
  as `ssh -G` resolves it: an alias and the hostname it stands for are one server. A location with
  `helper off`, or with `watchMode` `poll` or `sweep`, never starts the helper, so it does not
  count; changed back, it uploads its own. When `ssh -G` fails for the location or for another one
  that runs the helper, the helper stays, and so it does when the location is not connected, since
  nothing reaches the server then. A helper that stays is left in the directory its deployment chose
  ([change detection](change-detection.md#deployment)), usually `~/.cache/sshdrive`. The next
  location of this Mac on that account uses it if it is the same build and verifies, and otherwise
  uploads its own; a copy of another version is removed once it is seven days old. Another Mac's
  helper running from there keeps its inode, and that Mac uploads it again on its next connection.
- Runs `ssh -G` at most once for each command line and each hop, shared by the keychain decision
  and the helper check.
- Refuses while uploads are pending unless `--force`: an upload the agent has in flight, or a
  change in the domain's pending set, which the system offers again on its own schedule
  ([offline](offline.md)). Removing the domain cancels both. A plain `remove` loses the changes
  with them; under `--keep-files` the changed files stay on the Mac with the downloaded ones and
  the server never gets them. The refusal says which.
- Saves `config.json` before it removes anything. A save that fails leaves the location, its
  domain, its helper and its keychain items as they were. A domain or an index directory that
  outlives a saved `remove` belongs to no location, and the agent's next start removes it.
- `--keep-files` uses the system's preserve-downloaded-data removal mode. The system moves every
  downloaded file, with its extended attributes, and every change not uploaded yet, new files and
  folders included, into a plain folder beside the mounts in `~/Library/CloudStorage`. The folder
  is named after the mount directory and the date and time of the removal, such as
  `SSHDrive-photos (9-12-2026 12:00 pm)`, and its path is printed with or without `-v`. A file
  that was never downloaded is not in it, and neither is a folder that was never listed (MQ-096).
- `--all` removes every location. Run it before `brew uninstall` ([packaging](packaging.md)).
- `-v` prints the locations removed, the keychain items deleted, each item kept with the reason, the
  helper files removed, and each location whose helper stays with the reason: another location that
  runs the helper and logs in to the same account, an `ssh -G` that failed, or no connection.

Replacing a stored password or passphrase is [`auth`](#auth).

### `set`

```
sshdrive set <name> <key> <value> [--force]
sshdrive set <name> option add|remove <SSHOPTION>
```

Every change restarts the location's connection, which also clears a stopped breaker
([offline](offline.md)). A mounted location is back before the command returns, with its change
detection and eviction running.

`option add|remove` edits the extra `-o` list. `ssh -G` resolves the location with the list as it
is and as it will be, and an edit that changes anything it resolves is checked as a `set` of the
host, port, user or identity is: the collect connection runs before anything is saved, nothing
changes if it does not authenticate, the domain is re-created if the server or the account moves
(below), and the keychain items the old settings used are settled as below. A keyword counts
whether it names the account, the key or the route (`User`, `HostName`, `Port`, `IdentityFile`,
`ProxyJump`, `ProxyCommand`) or decides whether the server lets the location in
(`PreferredAuthentications`, `PubkeyAuthentication`, `CertificateFile`, `HostKeyAlias`, `Ciphers`,
`KexAlgorithms` and the like), and so does a keyword nobody has classified. Two kinds do not count:

- The fixed override set ([ssh](ssh.md#command-lines)). The agent writes these on every command
  line that authenticates, ahead of the location's own options, so a value the location gives one
  of them never reaches `ssh`: `ServerAliveInterval=15` is saved without connecting and asks for
  nothing. `IdentityAgent` is one of them for a location that runs `IdentityAgent=none`, and
  counts for one that authenticates through the key agent.
- A short list of keywords that cannot change where or how the location logs in: `TCPKeepAlive`
  and `IPQoS` act on a connection that is already up, `Compression` always leaves the server the
  choice of none, and `SetEnv` and `SendEnv` reach only a session, which opens after the login.

An `ssh -G` that fails, with the list as it is or as it will be, counts as a change. An edit that
leaves the list as it was changes nothing, and the CLI says so.

| Key | Values | Effect |
|---|---|---|
| `nickname` | text | Renames the domain in place: one `add(domain)` on the identifier the system already holds renames the mount directory under `~/Library/CloudStorage` and the sidebar entry, keeps every cached file and leaves a pending upload pending (gotcha 28). Never refused, drops nothing |
| `cache-ttl` | as for `add` | The eviction TTL ([eviction](eviction.md)) |
| `remote-path` | path | Re-creates the domain, since a new root invalidates every path in the index, and the new index records the root at the first connection. Refused while uploads are pending (unless `--force`); otherwise warns that the cache is dropped. The index and `pins.json` go with it, pins included. While the location is stopped because its root resolves somewhere other than the path recorded for it (`rootChanged`), the path it already has counts as a change, which is how the root is taken as it now resolves ([security](security.md#the-root-is-canonical-and-verified)) |
| `host`, `port`, `user`, `identity` | as for `add` | These change what stored secrets are keyed on or which key is offered, so the collect connection runs again, as in `add` ([secrets](secrets.md)), before the change is saved; once it has gone through, the keychain items the old settings used are settled, as below. The domain is re-created only when the server or the account moves, as below, and the pins are kept |
| `watch-mode` | `auto`, `poll`, `sweep`, `helper` | Change-detection tier ([change detection](change-detection.md)) |
| `helper` | `on`, `off` | Allow the remote helper (default `on`). `off` stops it and takes the binary and its directory off the server as [`remove`](#remove) does, only when no other location of this Mac that runs the helper logs in to the same `user@hostname:port` as `ssh -G` resolves it: over the location's connection, or, when it has none, over its next one. `config.json` records the removal until it is made (`helperRemovalOwed`), so an agent restart does not lose it, and it is made once. The helper stays when another location that runs it logs in there, or when `ssh -G` fails for the location or for another one that runs it. `-v` prints the files removed, why the helper stays, or that the removal waits for the next connection |
| `permissions` | `mode`, `none` | Map server mode bits to Finder capabilities ([names and attributes](names-and-attributes.md)) |
| `create-check` | `auto`, `lstat` | `lstat` forces the preflight before every create and rename regardless of the probe ([writes](writes.md)) |

A `set` that runs the collect connection compares what `ssh -G` resolves before and after the
change. When the user, hostname, port, `ProxyJump` or `ProxyCommand` differ, the location may now
reach another server or account, where the paths in its domain name other files, so the domain is
re-created as for `remote-path`: refused while uploads are pending (unless `--force`), and otherwise
warning that the cache is dropped, and with `--force` that the pending uploads are lost. Unlike
`remote-path` it keeps the pins: the index drops every row of the old server but the ones that carry
a pin marker, and each marker waits for a listing to find its path on the new server ([item
index](item-index.md#a-server-move), [pinning](pinning.md#where-markers-live)). `capabilities.json`
keeps nothing the old server answered - the channel budget, the probe and the free space - and the
server's version only as the move's own collect connection read it ([ssh](ssh.md#the-cache)), so
the first connection probes the new server. A helper removal a `helper off` still owes the old
server (`helperRemovalOwed`) is made over the location's connection to it when one is up, and is
cleared in the same save as the move either way, so the new server is never asked to remove anything
for the old one. Without a connection the old server keeps the helper, as `remove` leaves it for a
location that is not connected, and `-v` says on which account and in which directory. An `ssh -G`
that fails before or after counts as such a change. Any other change, a new key or another way to
log in, reaches the same files: the domain, its cache and its pending uploads are kept, and only the
connection restarts.

A `set` of the host, port, user or identity, or of an option that runs the collect connection,
can leave the location's old account or key behind, and with it keychain items the location
named. Each item it named before the change that the new collect connection did not use is decided
as [`remove`](#remove) decides a removed location's, with the location, under its new settings,
asked first among the locations that may still use it:

- An item no location names or can use is deleted.
- An item another location names, in either list, stays, and the location stops naming it.
- An item a location can use stays and is recorded on that location, this one included: a
  `set host` that keeps the same `ProxyJump` keeps the bastion's password.
- An item a location might use stays and is recorded in that location's `secretsInQuestion`.

The items the location had in question are decided with them, since they were in question under
its old settings, except one the new collect connection used, which moves to its `secrets`.

This happens only once the change has gone through: the new settings are saved and, for a mounted
location, its domain is back. Until then the location names what both connections used, so a
`set` that fails after the save leaves every item named. `-v` prints the items deleted, and each
item kept with the reason.

Every `set` saves the change before it touches the location's connection, domain or index, none of
which could be put back afterwards. A `set` whose save fails leaves the location as it was: its
settings and `secrets`, its domain and cache, its connection. The items its collect connection
stored that the location did not name are decided as for an [`add`](#add) that fails, and `-v`
prints them the same way.

### `auth`

```
sshdrive auth <name> [-v]
```

Runs the collect connection `add` makes, for a location that exists
([secrets](secrets.md#sshdrive-auth)): the host-key question and any password or passphrase prompt
are relayed to the terminal, and what the connection used is stored once it authenticates. A
stored password the server refused on the location's last attempt is not offered again: its prompt
is relayed the first time `ssh` asks, after a line saying so. Any other stored answer the server
refuses is asked for again. If it does not authenticate nothing is stored, and the command fails
with `ssh`'s words.

- The domain and the cache are left alone.
- The location records the stored items in its `secrets`, taking any it had in question out of
  `secretsInQuestion`, and the pass that authenticated in `agentDependent`, and connects at once,
  clearing a stopped breaker. That connection answers from what is stored and checks the root, so
  it can meet a stop the collect connection did not; the command then fails with the stop's
  sentence.
- Any other location stopped by a refusal that the stored items answer connects at once too,
  unless it was refused a stored password that this `auth` did not replace.
- A save of `config.json` that fails leaves the location as it was, its connection included. Each
  item the connection stored that the location did not name is decided as [`remove`](#remove)
  decides a removed location's, with this location left out, since it cannot record what it keeps:
  an item no other location names or can use is deleted. `-v` prints them as `remove` does.
- Prints nothing on success. `-v` prints what was stored, a change of `agentDependent`, and the
  locations that are reconnecting.

It is the fix `status` names when a prompt found nothing stored ("the passphrase for ~/.ssh/id_den
is not stored; run `sshdrive auth workshop`"), the one for a refused password, which nothing
retries on its own ([offline](offline.md) rule 6), and the one for a host-key stop: an unknown
key's fingerprint question is relayed, and a yes reconnects the location at once. A changed key
raises no question, so `auth` fails naming the `ssh-keygen -R` line to run first
([host keys](secrets.md#host-keys)).

### `mount`, `unmount`

```
sshdrive mount <name>
sshdrive unmount <name> [--force]
```

`mount <name>` / `unmount <name>` add or remove the File Provider domain without forgetting the
location. Each saves `mounted` in `config.json` first, so a save that fails leaves the location as
it was: `unmount` leaves the domain, its cache and the connection, and `mount` starts nothing. A
domain that outlives a saved `unmount` is removed by the next one.

`unmount` removes the domain in the system's remove-all mode, which takes every cached file and
every change not uploaded yet with it. So it refuses while uploads are pending, unless `--force`,
as `remote-path` does ([`set`](#set)): an upload the agent has in flight, or a change in the
domain's pending set, which the system offers again on its own schedule ([offline](offline.md)).
A forced `unmount` prints how many changes were lost, with no `-v`.

### `status`

```
sshdrive status [<name>] [--json] [--probe]
```

Per-location state, the last connection error, held deletions, hidden names and the
[capability report](#capability-report). After a refusal that followed a prompt with nothing
stored, the last error names the item and the `sshdrive auth` that stores it
([secrets](secrets.md#prompts-with-no-stored-answer)). `--probe` re-runs the server probe instead
of using the cached result. Upload and sync errors are not listed. `--json` carries each
location's keychain items as `secrets` and `secretsInQuestion`, as [`list --json`](#list-show)
does. How it is built is under [How `status` is built](#how-status-is-built).

### `evict`, `accept-deletions`

```
sshdrive evict <name> [path] [--all] [--unpin-all] [--json]
sshdrive accept-deletions <name> [path]
```

`evict` with no path runs the TTL pass; with a path it drops that path now; `--all` drops
everything the location has cached ([eviction](eviction.md)). `accept-deletions` applies the
deletions the mass-deletion guard is holding ([change detection](change-detection.md)): with no
path, all of them; with one, that path and its subtree.

### `pin`, `unpin`, `pins`

```
sshdrive pin <name> <remote-path> [--json]
sshdrive unpin <name> <remote-path> [--json]
sshdrive pins <name> [--export | --import FILE] [--json]
```

- `pin` keeps a folder or file fully offline ([pinning](pinning.md)), the same effect as the
  Finder context-menu action. `/` or `.` pins the whole location.
- `unpin` clears an explicit pin, or excludes the path if it inherits a pin from a folder above.
- `pins` prints the tree of pins and exclusions with cached size and file counts. A marker kept
  through a move to another server, for a path the new server has not been seen to have, reads
  "(waiting for its path on the server)" and counts nothing, and `--json` carries it as
  `awaitingPath` ([pinning](pinning.md#where-markers-live)). `--export` prints the markers as
  JSON; `--import FILE` reads them back.

### `logs`

```
sshdrive logs [<name>] [-f|--follow] [--last 1h] [--debug] [--print-command]
```

`logs` execs `/usr/bin/log show` (or `log stream` for `--follow`) with a subsystem predicate,
because `OSLogStore`'s local store is not open to a standard user. `/usr/bin/log` is spelled
absolutely because zsh has a `log` builtin. Ctrl-C ends a `--follow`.

- **The predicate has two halves:** `subsystem == "org.shirls.sshdrive"`, or a fileproviderd
  line naming us. Everything the system decides about a domain is logged by fileproviderd under
  Apple's subsystem and never reaches ours.
- **A `<name>` narrows our half and leaves fileproviderd's whole.** Every line of ours about a
  location carries its identifier, the agent's and the extension's alike, and a named query
  matches the identifier. The display name is not matched on its own, since `CONTAINS[c]` finds
  it inside other words and a one-letter nickname is in nearly every line. It is matched only in
  `extension instance for <name> started`, which before 0.1.19 was the one line that named a
  location by its display name alone. fileproviderd prints domain identifiers obfuscated
  (`uuid:63...0B`), so a predicate naming one matches none of its lines. Lines about the agent as
  a whole - its start and exit, the login item, sleep and wake, the network path, `doctor` - name
  no location and appear only without a `<name>`.
- **`--info` is always passed**, because `log show` hides the info level and most of the
  transport's detail is there. `--debug` adds the debug level. `--last` takes `log show`
  syntax (`1h`, `30m`, `2d`).
- `--print-command` prints the `log` command and its predicate instead of running it.
- `logs` asks the agent only which location a `<name>` means, and falls back to matching the
  text when the agent is not running - which is exactly when someone wants the log. The text is
  then matched anywhere in a line, as the CLI says, so a short one matches most lines.

### `doctor`

`doctor [--json]` prints one line per check, in this order:

1. agent reachable, and CLI on `PATH`. The CLI checks these two itself; an agent that accepts
   the connection but does not answer in time is reported as that, not as unreachable.
2. app in `/Applications`.
3. macOS version, 14 or newer.
4. login item enabled.
5. app group container writable.
6. quarantine attribute stripped ([packaging](packaging.md)).
7. launch services records: no record for another copy of the app ([packaging](packaging.md)).
   `lsregister -dump` takes seconds, so it is read only when PlugInKit does not know the
   extension; with the extension registered the line passes as "not checked".
8. extension registered (`pluginkit`).
9. index reader, one line per mounted location: the state the extension last wrote to
   `reader-state.json` ([the index](item-index.md#reader-readiness)). `ready` passes, and so does
   `exited`, an instance the system tore down. `closed` (a restore that never reopened the
   reader), `not-ready`, `failed`, `schema-too-new`, `unknown` and a file never written warn:
   every read then goes to the agent, which is slower but works.
10. `ssh`: `/usr/bin/ssh -V` runs.
11. `~/.ssh/config` parses: `ssh -G` against a name nothing matches ([locations](locations.md)).
12. control sockets: none left without a location ([ssh](ssh.md)). Reported, never swept.
13. keychain reachable from the agent ([secrets](secrets.md)).
14. login shell snapshot obtained ([ssh](ssh.md)).
15. file provider domains: the domains the system holds for us.

It ends with a note that `remove --all` must precede `brew uninstall` ([packaging](packaging.md)).
Only a `fail` makes the exit status non-zero.

The agent times every check. `--json` carries `elapsedMs` on each check and on the report as a
whole. A check's time runs from the end of the one before it, except the PlugInKit and
LaunchServices checks, which time their own call. `-v` appends each check's time to its line and
prints the total. The agent logs each time at info (`sshdrive logs --info`) and the total at
notice.

### `agent`

```
sshdrive agent start|stop|restart
```

- **`stop` is a pause, not a disable.** The agent exits cleanly and launchd leaves it down until
  the next mach lookup, which any CLI command or extension call causes ([packaging](packaging.md)).
  Disabling is the Login Items switch in System Settings.
- **`stop` shuts every location's master and mux clients down first,** as `remove` does per
  location. Exiting without that leaves an `ssh -N` per location holding a connection, with a
  control socket the next start unlinks out from under it, and the sweep then has nothing to ask
  ([ssh](ssh.md)).
- The reply is sent before the shutdown, because the CLI is waiting on it and `-O exit` against
  an unreachable server takes seconds. A 20 s backstop exits anyway.
- A TERM from the cask's `uninstall` stanza takes the same path and exits 0
  ([packaging](packaging.md)).
- `restart` also clears every stopped breaker, since the breaker lives in the agent's memory.

### `debug`

Test and diagnosis hooks, grouped under `sshdrive debug` so they stay off the real commands.
The one a user may be told to run: `debug breaker <name> --connect` clears a stopped breaker and
attempts once ([offline](offline.md)). `debug power` prints the IOKit counters beside the wake
path's own: how often it ran, how many sleeps the clocks saw, how many did-wake messages found it
already run, and the last run's trigger ([offline](offline.md#a-sleep-with-no-power-message)).
`debug policy <name> <path> eager-keep|lazy|inherit` writes a raw marker and does to the subtree
what `pin` and `unpin` do. Like them it changes a marker that waits for its path after a server
move without asking the server, and its report says so (`awaitingPath`).

## How `status` is built

`status` is what a user runs because something looks wrong, so it must never queue behind
whatever is wrong. Two rules guarantee it.

**It reads the index through its own read-only reader, never through the location's writer.**
`LocationRuntime` is an actor because the index has a single writer
([components](components.md)), and a listing writes its rows in one synchronous SQLite
transaction ([the index](item-index.md)). A hop onto that actor waits for a whole listing, and a
status row needs about eighteen reads: hidden names, held deletions, the root set, one read per
materialized file, the pin tree. So `status` opens `index.sqlite` read-only in WAL mode, as the
extension does ([the extension](extension.md)): a WAL reader neither blocks nor delays the
writer and sees a consistent snapshot (for a listing in flight, the state before it).

What is left on the runtime is taken in **one** entry: the channel budget, the identity, the
transfer counters, the last error, the hidden-name sentences, the last change-detection cycle and
the free-space figure.

- While `meta.reconciling` is set the row says the index is being rebuilt and prints the rest,
  rather than zeroes that read as facts about the server.
- After a start that restored the index or emptied it, or that found a recovery an earlier start
  had not finished, and after a reconcile walk, an `index` line says what was done, until the
  location next starts: `restored from its backup when the location started; reconciled against
  the replica: 412 entries walked, 3 rows created, 0 identifiers adopted`. The walk's report sits
  beside the start's, so the restore is still named once the walk has cleared the flag
  ([the index](item-index.md#restore)).
- A location that has never started has no index file. That is the same kind of answer, not an
  error.
- A mounted location whose last start failed - an index the agent could not recover, a container
  it could not write - reads `not started`, and the start's error is its last error. The next
  request or command naming it starts it again; a start that succeeds clears both, and so do
  `unmount`, `remove` and a `set` that restarts the location.

**Each location's section is bounded, and sections run concurrently.** With no `<name>`, all
locations are built at once and printed in `config.json` order. Each section runs under a 20 s
deadline on the agent's clock - the bound the File Provider calls carry, and well inside the
CLI's own timeout. A location that has stopped answering gets a `did not answer within 20 s` note
on its own row; the others are reported in full.

**It does not re-walk the materialized set.** The root set ([root set](root-set.md)) and the TTL
pass ([eviction](eviction.md)) take that set on their own schedules and publish it, and every
change to it arrives as `materializedItemsDidChange`, so an entry taken within five minutes is
the current set. `status` drains `enumeratorForMaterializedItems()` itself only when there is no
such entry.

**It never measures free space or connection state.** Both would be wire calls through the
connection gate ([offline](offline.md)): on a location mid-connect they wait up to the 60 s
authentication deadline, and on an idle one they *start* a connection the user has not asked
for. See [free space](#server-free-space) for where the figure comes from. The `online` /
`offline (<reason>)` word comes from the connection gate and the breaker, never from
`ssh -O check`, which spawns a process and waits up to ten seconds inside the master's actor.
The reason is the breaker's own sentence: `no network path`, `backing off for 8 s after 3
failure(s)`, or for a stopped location the classification and, where a slow retry is due, when -
`stopped: authenticationFailed; next attempt in 5 min` ([offline](offline.md) rule 6). A deadline
stop, a refused password and a moved root have no next attempt and say only
`stopped: authenticationDeadline`, `stopped: passwordRefused` or `stopped: rootChanged`.
`debug breaker` prints the same as `nextAttemptSeconds`.

### Layout

`status` prints one section per location; `status <name>` prints only that one, in the same
form. The first line is name, destination, mounted, state word and cache TTL. Below it, in order:

1. transfer counters
2. identity mode, with the `permissions` and `watch-mode` settings
3. channel budget
4. the identity the probe found
5. names not shown
6. change-detection tier with cadence, cycle and root counts, its last cycle, the directories it
   cannot list, and those a sweep cannot read
7. cache and the next eviction pass
8. pins, with a `note:` under them while `pins.json` cannot be written
   ([pinning](pinning.md#where-markers-live)), which `status --json` carries as `pinsCopy`: the
   error and the time of the first failure
9. held deletions
10. last connection error, or why the location did not start
11. host-key advice: `sshdrive auth <name>`, after `ssh-keygen -R` for a changed key
12. the capability report

A line with nothing to say is left out, except held deletions, which reads `0 held deletions`.
Held deletions are one line per directory and per what releases them, as the agent groups them:
`14 deletion(s) held in Photos, re-check at 14:32`, `re-check at the next cycle` once the time
booked for the re-check has passed, and `waiting for an upload to finish` for the deletions held
because an edit under them has not been uploaded
([change detection](change-detection.md#mass-deletion-guard)).
The transfer, identity-probe, cache and pin lines need the location's runtime and are absent
until it has started. Pending uploads and conflicts are not part of the report.

The change-detection line carries a `note:` for each entry in the ladder's downgrade history
([change detection](change-detection.md#tiers-and-the-ladder)), oldest first:
`note: dropped from helper to sweep - <reason>`, then `(temporary)` for a transient downgrade and
`(no longer in force)` for a permanent one since lifted. The same failure met several times in a
row is one entry, and its note says how often and when it last happened:
`(temporary, 14 times, last 2h ago)`. The agent does the counting and the CLI prints its `count`
and the age of `at`. `count` and `firstAt` sit beside the entry's other keys and `at` keeps its
meaning, so a CLI that does not know them prints the entry once, as a failure at its last time.

The last cycle line says `full sweep` for a full one and names what asked for it - a reconnect, a
wake, the 30-minute insurance pass - in brackets: every request since the previous full sweep, in
the order they came and each once, separated by semicolons:
`last full sweep 2m ago (wake from a 612 s sleep, seen on the clocks; reconnect): 4 changed, ...`.

A cycle that was to sweep and listed its roots over SFTP instead says why on a `note:` line under
the last cycle line, the cycle's `note` in `status --json`: the sweep could not run, the full sweep
could not run and the listing stood in for it, or sweeps have timed out and the location polls
until their backoff ends ([change detection](change-detection.md#tiers-and-the-ladder)):
`note: 2 sweep(s) in a row timed out; polling for another 240 s`.

What the cycle could not do follows, one `error:` line each: a listing the connection failed, an
error the helper reported, a helper event it could not apply
([change detection](change-detection.md#what-every-tier-produces)). A directory that could not be
listed is not counted in `listed`. The agent keeps the first three errors in the order the cycle
met them, and a last line counts the rest. `status --json` carries the three as the cycle's
`errors` and the total as `errorCount`. A batch of helper events that changed nothing and met an
error is reported like a cycle, so the error is not lost behind it.

```
         last cycle 3s ago: 2 changed, 0 deleted, 0 held, 3 listed, 0.12s
           error: could not list Media: The server is unreachable.
           error: could not list Media/Photos: The server is unreachable.
           error: could not list Media/Video: The server is unreachable.
           and 6 more error(s)
```

A directory whose listing failed for a reason of its own - permission denied, a failure status -
is not one of the cycle's errors. It has a `cannot list` line of its own, with how long ago its
listing first failed and what the last failed listing met, and keeps it, across cycles and agent
restarts, until a listing of it succeeds, it is deleted, or the root set no longer watches it
([change detection](change-detection.md#what-every-tier-produces)). The agent sends the first five
in path order, and a last line counts the rest. `status --json` carries them as
`watch.listingErrors`, each with its `path`, its `error` and `firstFailed`, a time of day, and the
total as `watch.listingErrorCount`.

A directory a sweep could not read has a `sweep cannot read` line, with how long ago a sweep first
named it, until the agent has listed it after a sweep can read it again; a change made in it
meanwhile is found then and not before
([change detection](change-detection.md#a-directory-the-sweep-cannot-read)). These are the
index's `unreadable` entries, so they too survive an agent restart. The agent sends the first five
in path order, and a last line counts the rest. `status --json` carries them as
`watch.unreadable`, each with its `path` and `firstSeen`, a time of day, and the total as
`watch.unreadableCount`. One directory can have both lines: a `chmod 000` is a change the sweep
finds, whose listing then fails, and the directory is one the sweep names from then on.

```
         last cycle 12s ago: 0 changed, 0 deleted, 0 held, 41 listed, 0.48s
         cannot list Media/private (first failed 3h ago): Permission denied.
         cannot list Projects/old (first failed 2d ago): Failure
         sweep cannot read Media/private (first seen 3h ago)
         sweep cannot read Media/scans (first seen 20m ago)
```

```
$ sshdrive status
nas   alec@nas.example.net   mounted   online   TTL 1h
       transfers 0 running, 0 waiting, 0 admitted
       identity IdentityAgent=none   permissions mode   watch-mode auto
       channels 3 at a time, bulk channel, shell
       server sees us as uid=1000(alec) gid=1000 groups=27,100,1000
       not shown  lib/current (a symbolic link whose target is outside this location)
       watch helper   every 60s (active)   212 cycle(s)   9 root(s)
         last full sweep 41s ago (30-minute insurance sweep): 0 changed, 0 deleted, 0 held, 9 listed, 900.38s
           note: the full sweep (30-minute insurance sweep) could not run: the sweep did not finish within 900s
       cache 1.2 GB materialized (312 files), 480 MB kept   TTL 1h   next eviction pass in 3m
       pins  Documents/thesis   (a leading ! is an exclusion; sshdrive pins nas shows the tree)
       0 held deletions
       Capabilities  8/8 optimal   probed 3m ago
         server software  OpenSSH_9.2p1 Debian-2+deb12u3   SFTP: OpenSSH sftp-server
       ● change detection     helper 0.1.4 at /home/alec/.cache/sshdrive (push, ~1s)
             note: ignores: .sshdrive-upload-*  .*.swp  *~  .#*  4913
       ● rename detection     helper move events
       ● change evidence      ns-mtime + inode
       ● permissions          mapped (uid=1000(alec) gid=1000 groups=27,100,1000)
       ● atomic overwrite     posix-rename@openssh.com
       ● durable writes       fsync@openssh.com
       ● transfer sizing      limits@openssh.com
       ● collision-safe create server-enforced
       Server free space  1.8 TB of 4.0 TB

work   backup@files.example.org   mounted   online   TTL 1h
       transfers 0 running, 0 waiting, 0 admitted
       identity IdentityAgent=none   permissions mode   watch-mode auto
       channels 3 at a time, bulk channel, shell
       watch poll   every 60s (active)   38 cycle(s)   4 root(s)
         note: the server cannot run the remote helper; the account has no shell access
         last cycle 22s ago: 0 changed, 0 deleted, 0 held, 4 listed, 0.31s
       cache 210 MB materialized (48 files)   TTL 1h   next eviction pass in 3m
       0 held deletions
       Capabilities  4/8 optimal   probed 2h ago
         server software  OpenSSH_8.9p1 Ubuntu-3ubuntu0.10   SFTP: OpenSSH sftp-server
       ◐ change detection     poll (SFTP readdir every 60s while active)
             note: the server cannot run the remote helper
             upgrade: shell access on the server enables the helper (push); plain shell access enables remote sweep
       ◐ rename detection     delete + create (identifiers not preserved on remote renames)
             upgrade: the helper, which needs shell access
       ◐ change evidence      size + mtime (same-second rewrites of equal size are missed)
             upgrade: shell access
       ◐ permissions          everything shown writable; permission errors appear after upload
             upgrade: shell access
       ● atomic overwrite     posix-rename@openssh.com
       ● durable writes       fsync@openssh.com
       ● transfer sizing      limits@openssh.com
       ● collision-safe create server-enforced
       Server free space  610 GB of 2 TB (as of 2h ago)
```

## Capability report

Several features run at a level that depends on what the server offers. The report says which
level each is at and what would raise it.

### The probe

The probe runs on every connection and on `status --probe`. Its result is cached in
`domains/<id>/capabilities.json` with a timestamp and the server banner. It records:

- the SFTP `extensions` list from the init reply, and whether that reply arrived clean or behind
  rc-file output ([remote command execution](security.md#remote-command-execution))
- whether an exec channel opens and delivers its sentinel
- from one shell script: `uname -sm`; `id -u` and `id -G` (two commands, because POSIX `id`
  accepts only one of `-u`, `-g`, `-G` per invocation); `$HOME` as the account spells it; the
  `find` flavour and whether it takes `-cmin`; whether `sha256sum`/`shasum` exist; the helper's
  directory, and for a location that runs the helper whether a program written there runs. The
  test removes whatever it made, so the probe leaves nothing on the server; the deployment makes
  the directory ([change detection](change-detection.md#deployment)).

The `find` flavour comes from the `busybox` banner and the `-cmin` answer, never from an exit
status: busybox `find --version` exits 0 (SQ-002).

Only an answer is recorded. "No shell access" is the server's answer - a `ForceCommand` sentence or
SFTP framing on the exec channel ([security](security.md)) - and is cached like any other. A probe
that got no answer - the script stalled past its deadline, the channel was refused or died with
the master, the output stopped short - is not: the last answer stays in `capabilities.json` and in
force, and the probe is asked again on the live connection ([offline](offline.md#after-a-connection-comes-up)).
A location that has never had an answer stores the unanswered one marked as such, so an offline
`status` has something to print and nothing reads it as a verdict.

The report always renders the extension set recorded with the probe, including on the cached
path, never an empty default. A line saying the server does not advertise an extension has to
come from what the server said.

### Server software

Several lines are claims about the server, so the report names its software when it can. Two
pieces of evidence exist:

- **The identification string.** `ssh` prints `remote software version <x>` only at `DEBUG1` and
  above (SQ-036). Masters run at `LogLevel=ERROR` and mux clients never speak to the server
  ([ssh](ssh.md)), so only the collect connection ([secrets](secrets.md)) - a fresh `ssh` made
  once per `add`, `auth` or `set` that checks the connection - can read it. That connection alone
  runs at `DEBUG1`; the version is taken from its stderr and the `debug1:`/`debug2:`/`debug3:`
  lines are stripped before the exit classifier or `add`'s message sees them, so the higher level
  changes no decision. The string is kept in `capabilities.json` beside the probe.
- **The SFTP extension fingerprint**, free on every connection. OpenSSH's `sftp-server`
  advertises a long list including `fsync@openssh.com` and `lsetstat@openssh.com` (SQ-025).
  Go's `pkg/sftp`, which is what a Tailscale SSH node answers with, advertises exactly
  `hardlink@openssh.com`, `posix-rename@openssh.com` and `statvfs@openssh.com` (SQ-024).

`status` prints what the two can say on a `server software` line (`Tailscale   SFTP: Go
pkg/sftp`), and no line at all when they can say nothing, rather than "unknown". "Not OpenSSH"
and "not identified" stay apart: only the first changes any wording, because an unidentified
server may well be an old OpenSSH.

### Features

| Feature | Levels (best first) | What unlocks the next level |
|---|---|---|
| Change detection | helper · sweep · poll | shell access plus a writable, executable directory and a supported OS/arch for the helper; plain shell access for the sweep |
| Rename detection | rename events (helper) · delete+create | the helper |
| Change evidence | ns-mtime + inode (helper or GNU sweep) · size + mtime | shell access |
| Permissions | mapped to Finder capabilities (`id` available) · everything writable | shell access; `permissions none` turns the mapping off where ACLs make mode bits misleading ([names and attributes](names-and-attributes.md)) |
| Atomic overwrite | `posix-rename@openssh.com` · remove+rename | OpenSSH ≥ 4.9 or a server that offers the extension |
| Durable writes | `fsync@openssh.com` · none | OpenSSH ≥ 6.3 |
| Transfer sizing | `limits@openssh.com` · conservative 32 KB requests | OpenSSH ≥ 8.5 |
| Collision-safe create | server-enforced (non-overwriting `rename` fails on an existing name) · `lstat` preflight, one extra round trip per create/rename | a server whose plain `rename` refuses to overwrite, as OpenSSH does |

### Server free space

`statvfs@openssh.com` is probed and shown as "Server free space". Finder cannot display it for a
third-party domain, so it is not a capability level.

It is measured where a connection already exists and a round trip is already being spent: on
every connection, beside the `realpath` and `lstat` that bring a location up, and on
`status --probe`, the one form of `status` that asks the server anything. `status` itself never
measures it (see [How `status` is built](#how-status-is-built)).

- The figure and the wall-clock time it was taken go in `capabilities.json` beside the probe.
- A figure older than an hour is printed with its age: `1.8 TB of 4.0 TB (as of 3h ago)`.
- A location that has never connected shows `unknown`. A `capabilities.json` without the field
  is one of those, not an error.

### Line format

Every line has the same shape: a level glyph, the feature name, the level in use and, whenever
that is not the best level, an indented `upgrade:` line naming the concrete requirement. A
summary counts how many features are at `●`.

| Glyph | Meaning |
|---|---|
| `●` | best available level |
| `◐` | a fallback is in use |
| `○` | the feature is off entirely |

Rules that keep the format stable:

- **Runtime downgrade** (for example the helper's stream died with an error that was not the
  network's and the location fell back to sweep): `◐`, the level in use, a `note:` with the
  reason and time, and the `upgrade:` line.
- **User-forced `watch-mode`** below the best available: `◐` with `note: forced by watch-mode
  <x>` and no `upgrade:` line, since the user chose it.
- **`permissions none`**: `◐`, level `everything shown writable`, `note: forced by permissions
  none`, no `upgrade:` line. `set create-check lstat` does the same to the collision-safe-create
  line (`note: forced by create-check lstat`).
- **Helper being deployed** - the tier is chosen and the binary is still going up the wire,
  which is where `add` writes its one report: the sweep level with ``note: the helper is being
  deployed on this connection; `sshdrive status` shows it once it is up`` and no `upgrade:`
  line. There is nothing for the user to do, and the note a server that cannot run the helper
  would carry is not true yet. `add` waits a bounded few seconds for the first attempt to settle
  before printing, so this state is rare.
- **Helper not active on a server with shell access**: the change-detection line carries a
  `note:` saying why, and `upgrade: the remote helper (push events, real renames)`. The note is
  whatever the deployment said, verbatim, not its category. The cases:
    - `helper off (user setting)`, followed by the `sshdrive set <name> helper on` that turns it
      back on
    - `helper unsupported: <uname -sm>`
    - `no writable directory for helper`
    - `cache directory is noexec`
    - `helper upload failed: <reason>`
    - `the server will not give the helper a channel of its own (MaxSessions 2)`
- **`fsync@openssh.com` and `limits@openssh.com` on a server known not to be OpenSSH** are stated
  as server facts, not upgrades. They are OpenSSH's own extensions and no version of Go's
  `pkg/sftp` advertises either (SQ-024), so `upgrade: fsync@openssh.com (OpenSSH >= 6.3)` would
  ask the user to replace their SSH server. The line keeps its `◐` and level and carries `note:
  fsync@openssh.com is an OpenSSH extension and <server> does not implement it`, with no
  `upgrade:` line. Where the software is unknown nothing changes.
- **Runtime not up**: the report shows the probe cached in `capabilities.json`, marked `probed
  <age> (cached)`, and guesses nothing about what changed since.

### `--json`

`--json` emits the same data: an array of `{feature, level, best, glyph, upgrade, note}` objects,
the probe timestamp, the optimal and total counts, whether the probe was cached, the server
software, and `sftpExtensions`. `sftpExtensions` is **every** name the server advertised in
`SSH_FXP_VERSION`, in the order sent, not only the five the levels depend on - so a line saying
the server did not advertise `fsync@openssh.com` can be checked from the user's own machine.

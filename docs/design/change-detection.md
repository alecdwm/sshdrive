# Remote change detection

SFTP cannot push changes, so the agent finds them itself, in one of three tiers chosen per location.
Every tier produces the same output, and nothing on the File Provider side knows which one is
running.

## Tiers and the ladder

| Tier | `watchMode` | Needs on the server | Latency | Cost per cycle |
|---|---|---|---|---|
| 0 | `poll` | SFTP only | poll interval | one `readdir` per root, over the network |
| 1 | `sweep` | exec + `find` (GNU, BSD or busybox) | poll interval | one command; the server walks the tree locally |
| 2 | `helper` | exec + a writable, executable directory + a supported OS/arch + a channel it can hold | ~1 s | idle stream; server-side batching and filtering |

`watchMode: auto` (the default) tries the tiers from the top - helper, sweep, poll - and settles
on the first that starts successfully. For the helper that means its `ready` line
([Tier 2](#tier-2-remote-helper)), not a channel that opened.

| Situation | What happens |
|---|---|
| `watchMode` set to one tier | No ladder, except the fall to `poll`, which always works |
| `helper off` on the location | Tier 2 is skipped. `set <name> helper off` removes the binary over the connection that is up, or on the location's next connection when it has none, unless another location of this Mac that runs the helper logs in to the same account ([cli](cli.md#set)) |
| A tier fails with a **permanent** reason | The location drops one tier for the rest of the connection, and for at most 30 minutes on a connection that stays up |
| A tier fails with any other reason | The location drops one tier for a backoff of 2 s doubling to 60 s, then climbs back |
| A sweep fails for any reason but no shell | That cycle falls back to a poll; the tier is unchanged and the next cycle sweeps again |
| The helper's stream ends because the Mac slept through the wrapper's allowance | Not a failure: no hold and no note. The helper starts again at once, or with the reconnect if the connection went too, and a full sweep covers the gap ([When the Mac sleeps](#when-the-mac-sleeps)) |
| A connection comes up | Every hold, permanent or transient, and the backoff are cleared outright; the new connection's probe and deployment decide again |

Permanent means a typed fact about the server, and nothing else:

- no shell (`ForceCommand internal-sftp`), or no channel the helper can hold
- an unsupported OS or arch, or a build that ships no helper for it
- no writable, executable directory of the account's own: `noexec`, owned by another uid,
  writable by others and refusing 0700
- a hash that came back and disagreed after a redeploy

Everything else is transient: a channel that failed or was refused, output that was unusable this
time, a timeout, a stream that died, went silent or never said `ready`, an SFTP error, and any error
nobody anticipated (`ChangeDetector.permanence(of:)` answers transient for every error it does not
recognise). In particular the death of the helper's stream: it dies with **every** connection
([measured](../quirks/servers.md#helper-stream-dies-with-its-connection)), so reading it as a
verdict about the server would leave a location at the sweep tier after any network blink, until the
agent restarted. A failure met on a connection that is no longer the location's says nothing at all
and is not recorded, and neither is a stream the Mac's sleep explains ([When the Mac
sleeps](#when-the-mac-sleeps)).

A permanent verdict is a verdict about one connection. The next connection decides again, and a
connection that stays up for hours decides again every 30 minutes, because a server can be fixed
without the connection noticing and a verdict that was wrong would otherwise never be looked at
again. The cost is one deployment attempt per connection or per half hour, and for a hash
mismatch that attempt is an upload: a server whose copy keeps coming back different - a
filesystem that corrupts it, something on the server rewriting it - gets the whole binary
again on every reconnect and every 30 minutes for as long as that lasts. A laptop that reconnects
a dozen times a day pays it a dozen times.

The same holds for the facts the ladder reads before any tier runs: the server probe and the
channel budget a connection came up with. While those answers keep the location below the tier
its `watchMode` asks for - no shell, a cache directory that is `noexec` or not writable, an
unsupported `uname`, a budget with no channel for the helper to hold - the agent runs the probe
again on the live connection every 30 minutes, and the channel budget question too while the
budget is below unrestricted, and re-applies the ladder from the answers. A budget re-check that
finds room for more channels than the connection holds reconnects to use them, once no download
or upload is running on the location ([offline behaviour](offline.md#after-a-connection-comes-up)). Settings the user chose (`watchMode`,
`helper off`) and a build that ships no helper are not the server's to change and start no
re-check.

A sweep is never what costs a tier. `find` runs as `find … || true`, so a `find` that is missing
or rejects an option produces an empty, complete sweep, and whether the server has a usable
`find` is the probe's answer. A sweep that times out (an NFS stall, a Mac that slept through
the deadline) or whose channel ends before its closing marker (a root the script cannot `cd`
into, a connection that went) costs the cycle it ran in: the cycle polls instead, nothing from
the partial output is applied, and the cycle's duration paces the next one. A sweep standing in
for a helper that is being restarted never costs the helper tier, whatever it met.

The deadline, 300 s or 900 s for a full sweep, is on the clock that counts sleep, and so is the
deadline of every read under it (`ReadDeadline`): a sweep the Mac slept through past its deadline
ends at the wake and the next cycle runs, instead of waiting out the rest of the deadline awake.

Sweeps that keep timing out back off, still without a verdict. A `find` stuck on a hung mount
below a root times out on every cycle and holds an exec channel and a process on the server for
the whole of its deadline each time, so after consecutive timeouts the sweep is skipped for a
doubling interval - one paced interval after the first, capped at 30 minutes - and those cycles
poll instead. `status` says so on the cycle's note. The first sweep that completes ends the
backoff (`SweepTimeoutBackoff`).

The loop is woken when a hold is recorded and wakes for its expiry, permanent or transient;
otherwise a 2 s hold taken while the detector sleeps out its minute measures as a 21 s climb
back. The loop reads its schedule and starts its sleep in one turn on the detector, where holds
and cycle requests are recorded too, and each of those calls `nudge()`, which ends the sleep, so
a hold is either in the schedule the loop reads or ends the sleep that follows. `nudge()` ends
only a sleep that exists: a hold recorded between a look and a sleep started on a later turn
would be in neither, and the loop would sleep out its minute where a dead helper's hold is 4 s.

The sleep is a task of its own, so that `nudge()` can end it without ending the loop, and a task
of its own inherits no cancellation. `stop()` can run between the loop's check for cancellation
and the turn that starts the sleep, so a cancelled loop starts no sleep, and the wait hands the
loop's cancellation on to the sleep (`withTaskCancellationHandler`). Otherwise `stop()` waits out
the interval, up to a minute with `DomainManager` waiting on it, and for ever on the tests' driven
clock.

Holds are measured on the clock that counts sleep, never the wall clock, which NTP and the user
step: on it a step forward would end every hold at once, and a step back would be added to every
hold, an hour back keeping a 2 s hold for an hour. A sleep counts, as it does for the probe's 30
minutes ([offline behaviour](offline.md#after-a-connection-comes-up)). The 120 s a tier must run
before the failures that preceded it are forgotten is time awake, on uptime: a helper the Mac slept
through may be gone on the server. `status` gives the history's times as times of day, counted back
from the wall clock as it reads when `status` runs.

The same split holds for every interval the agent decides on. What the server and the user live
through is on the clock that counts sleep (`continuousTime()`, on `TimeSource` and so on
`AgentClock`): the schedule, the ladder's holds, the 30-minute re-asks, the attended window and
the 60 s authentication deadline ([secrets](secrets.md)), the sweep's window and timeout, the
eviction timer, the SFTP request deadlines and the deadline of every read on a channel. Time awake
is on uptime: how long a tier has run, a cycle's duration, the helper's deadlines, the breaker's
backoff, and how long a local child such as `ssh -G` may run (`Spawn.capture`). The wall clock is
only for what is stored or shown as a time of day: `last_fetch` and the TTL
([eviction](eviction.md)), and the times `status` prints. Three moments outlive the agent: when
the sweep's server stamp was stored, when a held deletion was first seen missing, and when an
anchor was written. The index keeps each on both clocks with the boot it was read in ([stored
times](item-index.md#stored-times)).

`sshdrive status` shows the tier, why a location is below the top, whether the downgrade is
permanent or transient, for a transient one when the higher tier is tried next, and for a
permanent one when the 30 minutes are up (`permanentRecheckInSeconds`). A permanent downgrade
that has been lifted is listed as `lifted`, like a transient one already climbed out of.

The history keeps 20 entries. A downgrade that repeats the one before it - the same tiers, the
same reason, the same verdict - is counted on that entry rather than added, with when it first and
last happened. A helper that fails the same way on every climb back for an hour is one entry, not
twenty that push out everything older. A permanent entry that a connection had lifted is in force
again when it repeats, and a repeat doubles the transient backoff exactly as a new entry would.

### What every tier produces

A set of dirty remote paths. The agent re-`stat`s each over SFTP (re-`readdir`s a directory,
since a deletion shows only as an absence in its parent's listing), diffs against the index,
writes working-set anchors and calls `signalEnumerator(for: .workingSet)`. The version format
([item index](item-index.md)) is the same at every tier, so a tier change is invisible too. A
re-`readdir` also rewrites the directory's own row from the `lstat` it starts with when that
changes what the directory grants ([item index](item-index.md#the-directorys-own-row)), so a
`chmod` the sweep finds on a directory reaches that directory's row without a listing of its
parent.

**A changed directory is listed only where a listing is owed.** A one-level root prints every
directory in it that changed, and the system asks for a directory's contents only when it is opened
([measured](../quirks/macos.md#enumerate-once-ever)). Rows for the contents of one nobody has opened
are anchors the system reads and drops, and a folder of build output or logs would send them on every
sweep. So a sweep's hit lists a directory that is a root, one a pin's recursive watch covers, one
whose contents the index already holds, and one whose last listing failed; any other is an item like
a file, and its own row is rewritten from the hit. Opening it lists it whole.

A hit or a helper event that disagrees with the row about what the item is, and any on a link, whose
target neither carries, lists the directory the item is in instead.

A directory that cannot be listed (permission denied, a failure status, a connection that has gone)
costs that directory and nothing else: the cycle lists the rest. A listing the connection failed
(`.serverUnreachable` or `.notAuthenticated`, after the one retry a read gets through the breaker;
`LocationRuntime.isConnectionFailure`) is one of the cycle's errors, which `status` prints under the
last cycle line ([cli](cli.md#layout)); it says nothing about the directory, and the sweep whose hit
it was for stores no server time ([the window](#the-window-comes-from-the-servers-clock)). Any other
failure is the directory's own. The index keeps it in `listing_errors`, with the time the
directory's listing first failed and what the last failed listing met, and `status` names the
directory until:

- a listing of it succeeds, whatever made it: a cycle, a hit, the guard's re-check, or Finder
  enumerating it;
- its row goes, with the deletion that took it
  ([item index](item-index.md#deleted-rows-are-deleted)); or
- the root set no longer watches it (`RootSet.watches`): it is not a root, it does not sit
  directly in a shallow root, whose one-level watch sees a change to it and whose hit on a
  directory with a kept error lists it, and no recursive pin watch covers it. That is checked
  only when the set is rebuilt from the system's list of cached items, at the start of each cycle
  and whenever that list changes, never on a pin change: a directory the pin covered has no
  `roots` row of its own yet, so a directory unpinned with its files still cached keeps its error
  until they are evicted. A path whose row is no longer a directory goes then too.

The same goes for a listing the guard's re-check could not make. The errors survive an agent
restart. A restart changes nothing about the directory, and at tiers 1 and 2 a directory is listed
only when a change is found in it, so an error the restart dropped would stay off `status` while
the directory still could not be listed.

Applying events and signalling are both logged at the default level. A mount that takes no change
is diagnosed by whether events arrived, whether applying them changed anything, and whether the
signal went out; none of that can be reconstructed afterwards.

### Scope

The scope is the [root set](root-set.md). When it changes, the helper is sent the new set on its
stdin and applies it live; tiers 0 and 1 read it at the start of every cycle.

Every root is a directory, and the sweep and the helper take the set in the same two parts: the
pinned directories recursively, everything else one level deep. A pinned file is seen through its
directory, which is a shallow root. A directory's own deletion or rename is an event of the
directory it sits in: a `find` of a root that has gone prints nothing, and on the root's own watch
`IN_DELETE_SELF` and `IN_MOVE_SELF` carry no name and no destination. That is why the directory
every pin sits in is a root too.

A `viewed` or `materialized` root's parent need not be a root, so tiers 1 and 2 report a root
that has gone themselves: the sweep prints a `gone` record for every root that is no longer a
directory ([tier 1](#tier-1-remote-sweep)), and the helper writes `root_gone` when a root's own
watch sees it go and nothing watches the directory it sat in
([the NDJSON protocol](#the-ndjson-protocol)). Neither is a deletion. The agent lists the root,
which fails, and then the nearest directory the server still has, as tier 0 does
([root set](root-set.md#a-root-that-has-gone)), so the deletion goes through the
[mass-deletion guard](#mass-deletion-guard) and a renamed root is found there under its new name.

### Schedule for tiers 0 and 1

- Every **60 s** while the domain has been touched in the last 10 minutes: a File Provider request
  that was not a system request, or a CLI command naming the location. The command has to count:
  a folder is enumerated once ever ([root set](root-set.md#no-per-folder-refresh)), so a user
  watching a mount from a terminal makes no File Provider request at all, and the location would
  stay at the 10-minute cadence while they worked.
- Every **10 min** otherwise.
- Immediately on network-up, and when the agent starts: that first cycle is a full sweep.
- Not at all while the index is reconciled against the replica: a cycle that comes due lists
  nothing and stores nothing, and the helper's events wait in the order they came, up to 10,000,
  past which they are dropped. Once the walk has cleared `meta.reconciling` the events are applied
  and one full sweep runs at once, which also answers for any that were dropped ([item
  index](item-index.md#service-stalls-during-the-walk)).
- With the helper running, events replace the schedule, and a sweep still runs every **30 min** as
  insurance against missed events.

A cycle may take at most a third of its own interval. When the last one took longer, the interval
becomes three times that cycle's duration, capped at the 30-minute insurance interval, and
`status` prints the reason on the watch line. Without the cap a slow tree sweeps without pause: a
home directory measured on a real install (2026-09-05) swept in 56.8 s against a 60 s interval,
and the one spare exec channel was never free for anything else.

The 10 minutes since the last touch, the interval since the last cycle and the 30 minutes since the
last full sweep are measured on the clock that counts sleep, so a step of the wall clock neither
stalls the schedule nor ends a touch early, and a cycle that fell due while the Mac slept runs
within a minute of the wake. That clock and uptime both start at boot, so zero is the boot itself,
not a moment long past: something that has not happened yet is nil, never zero, and a reading from
one boot is never subtracted from one taken in another (`StoredTime` compares `bootIdentifier()`).
An agent that has run no cycle yet measures no interval at all: started at login after a reboot, it
would otherwise wait until the boot was ten minutes old for the sweep that catches up on everything
the server changed while the Mac was off. A cycle's own duration, which paces the next interval, is
measured on uptime, so a cycle the Mac slept through does not read as a slow server.

### Reconnect

After any outage every tier first runs one **full sweep**, so changes made while disconnected are
caught, then resumes:

- At tier 1 (or the helper's tier), a full sweep is the tier 1 sweep with its window opened back
  to the last server timestamp the index recorded, unbounded when there is none (a fresh or
  rebuilt index).
- At tier 0 it is a `readdir` of every root, with the [rotation](root-set.md) suspended for that
  one cycle.

The same full sweep serves a fresh working-set anchor ([item index](item-index.md)). The requests
are a list, each reason once, and a cycle takes them before it lists, not when it ends: several
requests before one cycle are answered by one full sweep, which names them all on `status`'s
last-cycle line. The helper's stream is brought up before the cycle takes them, so the full sweep a
starting stream asks for is that cycle's. One that arrives while a cycle is listing is answered by
the next cycle, because that listing may have run before whatever the request is about; cleared
when the cycle ended, it would be lost, and the change would wait for the 30-minute insurance
pass, which at tier 2 is the only other thing that lists it. The next cycle runs as soon as that
one ends rather than at the schedule's next turn, which can be ten minutes away. A location whose
connection the agent has dropped and not yet brought back keeps to the schedule: a cycle would
only connect ahead of the reconnect's own timing.

A wake, the reconnect it leads to and the stream that starts on the new connection each ask for a
full sweep, within seconds of one another. Only a sweep that begins once the helper is watching
answers all three, so a cycle at tier 2 waits for the stream before it takes the requests
(`ChangeDetector.bringUpHelper`): for a start already under way, and, where the connection is down
or has just been replaced, for the connection and the start its reconnect sequence makes. With a
connection up the wait is at most 10 s awake. A helper already on the server was ready within 4 s of
the connection in each of 58 starts on a real Mac (2026-12-23); one that has to be uploaded, or that
walks a very large root set, can take longer, and the cycle then sweeps in its place.

Neither request waits for the schedule. A connection that comes up runs a cycle at once unless one
is already under way, and so does a stream that has started with its request still unanswered. The
schedule's next turn can be ten minutes away on an idle location, and until a sweep runs, a change
made between the last listing and the helper's first watch is one nobody has seen.

A fresh anchor does not wait for the next cycle. The agent asks the detector for the full sweep
and, in the same moment, lists over SFTP what a full tier 0 cycle lists - every root, and every
directory the index knows under a pinned one outside its exclusions, parents before their children
(`pinnedSubtreeDirectories`): the **catch-up sweep**. Both read `tier0Paths(fullSweep:)`. The root
set alone is not enough: a pinned directory is one recursive root, and a catch-up of the roots
would read the pin root and stop, leaving a change deeper in the pinned tree to the full sweep the
catch-up exists to get ahead of. A directory it cannot list (permission denied, a failure status)
is logged and passed over, and the rest are still listed. A listing the connection fails ends it -
the server unreachable, or the account unable to authenticate, told apart from a directory's own
failure as a cycle tells them apart - since every listing after it would fail the same way; the
full sweep, which a reconnect asks for again, lists what it did not reach. The changes it made
before it ended are signalled to the system like any others.

Resuming the helper's stream is part of the reconnect, not of the next cycle. The stream runs on
an exec channel of the connection that just went, so it is re-opened by the path that re-opens
the SFTP channels, right after them, since both sit on the master that path rebuilt. The order is
`ReconnectSequence`'s, and `DomainManager` drives it, one sequence at a time per location ([offline
behaviour](offline.md#after-a-connection-comes-up)). Left to the next cycle the stream would cost
up to 60 s on a touched location, up to 10 minutes on an idle one, and would never come back on a
location a runtime failure had dropped a tier. The stream is started on the detector and not
awaited by the sequence: `DomainManager` is where every File Provider request serialises, and a
deployment plus the helper's `ready` is seconds of remote work with a 120 s deadline behind it.

## Tier 0: SFTP poll

`readdir` every root and compare name, size and mtime against the index. A root the server no
longer has is read through the nearest ancestor it does have
([root set](root-set.md#a-root-that-has-gone)). This is the only tier for SFTP-only accounts
(chrooted `internal-sftp`) and the final fallback for everyone else.

## Tier 1: remote sweep

One `sh -s` exec channel per cycle, fed a script on stdin ([security](security.md)) that runs:

```
find "$@" -maxdepth 1 \( -type d -o -type f \) -cmin -<N> -print0     # shallow roots
find "$@"             \( -type d -o -type f \) -cmin -<N> -print0 ||  # pinned directories
find "$@" -type d -exec sh -c '<test>' sh {} +                        # what it could not read
                                                                    # (excluded subtrees pruned
                                                                    # with -path … -prune)
```

- **Two invocations** because `-maxdepth` applies to every starting point of one `find`.
- **The prunes go to the recursive invocation alone.** A shallow root can sit inside an excluded
  subtree - a folder opened in Finder, or the directory of a file pinned again under the
  exclusion - and in its own `find` the exclusion's `-path` would match the starting point and
  prune it before anything under it was printed.
- **Batched** at 64 KB of root arguments per invocation: the roots are `find`'s argv, and a few
  thousand `materialized` roots would otherwise approach a kernel's argument limit.
- **Files and directories both.** A directory's ctime moves on create, delete and rename inside
  it, but an in-place edit moves only the file's own.
- **Every root is tested before its batch's `find`.** `find` reports a root that is not there on
  stderr alone, so for every root of the batch that is a link or not a directory
  (`[ -h ] || [ ! -d ]`) the script first prints `gone`, a NUL, the root as spelled and a NUL,
  each from a `printf` of its own. A root the account cannot read or search is tagged
  `unreadable` instead, and so is one that cannot be seen because the nearest directory above it
  the shell can see cannot be searched, since whether it is still there cannot be told
  ([below](#a-directory-the-sweep-cannot-read)). Every path `find` prints begins with its starting
  point, `.` or `./name`, so a tag is never read as a path. The agent lists a root reported gone,
  which fails, and then the nearest directory the server still has ([scope](#scope)).
- **No `-xdev`.** A NAS root routinely holds separate mounts (ZFS datasets, bind mounts).
  Containment comes from not following links ([security](security.md)), not from staying on one
  filesystem.

### `-cmin`, and the busybox fallback

`-cmin` (ctime) rather than `-mmin`: ctime moves whenever mtime does, and also on `chmod`, `chown`
and on writes that preserve mtime (`rsync -t`, `cp -p`, `touch -r`). All of those change our
content or metadata version, and `-mmin` misses them
([measured](../quirks/servers.md#mmin-misses-ctime-only)). `-cmin` rather than `-newerct` because
GNU and BSD both accept it and only GNU takes an epoch timestamp.

No busybox has `-cmin` ([measured](../quirks/servers.md#no-busybox-cmin)). The probe checks for it
and the sweep falls back to `-mmin`, losing the ctime-only cases, which `status` reports as a
note. That is the ordinary path for every busybox server, a NAS included, so the note is a normal
line and not an alarm. busybox also has no `-printf`
([measured](../quirks/servers.md#no-busybox-printf)), and `SweepPlan` refuses both on a busybox
flavour even when the probe claims them
([measured](../quirks/servers.md#busybox-cmin-fails-the-sweep)).

busybox's `-newer <stamp>` would give second resolution instead of whole minutes, but it is still
an mtime comparison, recovers none of the ctime-only cases, and needs a writable path on the
server that tier 1 otherwise does not. It is not used.

### The window comes from the server's clock

- Every sweep script prints `date +%s` first.
- The agent stores that value only after the sweep's results have been applied to the index.
- The next sweep's `N` is the minutes since the stored value was taken, rounded up, plus one minute
  of overlap. `find` counts them back from the server's own clock; only their number comes from the
  Mac, measured on its clock that counts sleep from the moment the value was stored, so neither
  machine's wall clock moves the window: an hour's step back of the Mac's would otherwise leave the
  window at its one-minute floor and every earlier change to the insurance sweep. The index keeps
  the moment on that clock and on the wall clock, with the boot it was read in ([stored
  times](item-index.md#stored-times)), so a restarted agent counts on the same clock as the one
  that stored it; across a reboot, which starts that clock again, the minutes are counted on the
  wall clock.
- A truncated sweep stores nothing, so the next window still covers what it missed.
- Neither does a sweep with a hit whose listing the connection failed, after the one retry a read
  gets through the breaker ([what every tier produces](#what-every-tier-produces)). The change the
  hit found is in no row, and a window opened a minute before that sweep would never print it
  again. A listing that failed for the directory's own sake holds nothing back, since the index
  keeps the directory's error until it lists, and holding the window for a directory that never
  lists would widen every later window without bound; neither does a directory the sweep cannot
  read ([below](#a-directory-the-sweep-cannot-read)).
- At tier 2 only a full sweep stores the value, so what a batch of helper events could not list for
  want of a connection is inside the next full sweep's window. The batch asks for that sweep, and so
  does a full sweep whose own listing the connection failed. It runs at once while the gate holds
  the connection: a request that missed its deadline takes its SFTP channel and leaves the master up
  until a second miss in a row ([ssh](ssh.md#dead-connections)), so nothing reconnects until an SFTP
  call finds the channel dead, and at tier 2 nothing else makes one before the 30-minute insurance
  pass. The full sweep's own calls do. A gate that holds no connection dropped it itself, and the
  reconnect asks for its own full sweep.

A window starting at a time read off the Mac's clock would miss every change on a server running
a few minutes behind until the 30-minute insurance sweep. Duplicates from the overlap are harmless
because the result is diffed.

### A directory the sweep cannot read

`find` cannot see into a directory the account cannot read or search: it says so on stderr, goes
on with the rest and exits 1. The one exception is BSD `find` inside the tree, which passes over a
directory it may read but not search without a word and exits 0
([measured](../quirks/servers.md#find-skips-below-an-unreadable-directory)). The window moves on
all the same. A change made in there meanwhile, by another account, by root, or through a
descriptor opened before the mode changed, is behind every later window by the time the account
can read the directory again, because giving the permission back moves the directory's own ctime
and nothing inside it, and joining a group moves no ctime at all. Holding the window instead would
never store one for a location with a directory it can never read, such as a home directory with a
root-owned `700` directory in it, and every sweep's window would grow without bound.

So the sweep names every directory it cannot read, and the agent lists each one once a sweep no
longer names it.

- **The script names them; `find`'s stderr is never parsed.** Its wording differs between GNU,
  busybox and BSD, it is localised, and a name can hold a newline. The record is `unreadable`, a
  NUL, the path as `find` spells it and a NUL, the same shape as `gone`.
- **Roots are tested before `find`**, as above, with the shell's own `[ -r ]` and `[ -x ]`,
  because `find` prints nothing at all for a root behind a directory it cannot search or, on BSD,
  for a root it may read but not search. A shallow batch needs nothing more: `-maxdepth 1`
  descends no directory below its roots.
- **Inside a recursive batch, a second walk runs only when `find` fails.** It is a bare `find`
  over the same roots with the same prunes, `-type d -exec sh -c '<test>' sh {} +`, and the test
  prints the record for each directory that fails `[ -r ]` or `[ -x ]`. Both are builtins, so a
  batch of directories costs one `sh`. A sweep whose `find` exits 0 costs nothing more, and one
  that fails pays for about one more walk of the batch's tree with no time test
  ([cost](#-printf-and-cost)).
- **On a BSD server, a directory inside a recursive root that the account can read but not
  search is named only when something else in its batch failed**, since BSD `find` passes over
  it and exits 0. Giving its search permission back moves its ctime, and the sweep's hit on it
  lists the directory itself, but nothing below it; a group the account joins is not seen at all.
- **The shell's tests are only as good as the shell's `test`.** busybox's reads the mode bits
  rather than asking the kernel
  ([measured](../quirks/servers.md#find-skips-below-an-unreadable-directory)). Where an ACL
  grants what the bits deny, the sweep names a directory `find` read, and the entry stays while
  it does and costs nothing, because a hit in a named directory is listed all the same. Where an
  ACL denies what the bits grant, it names nothing, and what changed in there meanwhile is not
  found until it changes again.
- **The agent keeps each named directory** in the index's `unreadable` table with the time it was
  first named ([stored times](item-index.md#stored-times)), so an agent restart keeps it, and
  `status` names it with that time until the entry goes ([cli](cli.md#layout)). The entry goes
  with the directory's row and moves with a rename, like a `roots` row.
- **A directory a sweep no longer names is listed once, then forgotten.** That catches the mode
  restored and the account joining the directory's group alike. A directory at
  or under a pinned one is listed with every directory below it that the pin covers, each listing
  minting the rows the next one reads, so a directory created meanwhile is listed too; any other
  root is listed alone. A directory the sweep still names is left to its own entry, a directory
  below whose listing fails takes an entry of its own, and an entry whose own listing fails is
  kept for the next sweep. A listing the connection fails says nothing about the directory: it is
  one of the cycle's errors, no directory takes an entry for it, and the entry it was for is kept
  for the next sweep. An entry the root set no longer covers is forgotten unlisted. The listing
  cannot lose anything: one that fails keeps every row, and one that succeeds goes through the
  [mass-deletion guard](#mass-deletion-guard).

### Spellings that are not optional

- **Every root is passed as `./name`.** `find` has no portable `--`, so a top-level directory
  named `-name` would be read as an option and take the whole sweep with it
  ([measured](../quirks/servers.md#find-has-no-portable-dash-dash)). The prefix comes back on
  every path and is stripped before the `RelativePath` constructor.
- **A root whose bytes are not valid UTF-8 is left out of the argv** and listed at tier 0 in the
  same cycle instead ([measured](../quirks/servers.md#non-utf8-root-cannot-reach-find)).
  `set --` is a String pipeline end to end ([security](security.md)). The root keeps its cadence
  and loses only the server-side walk.
- **Excluded paths are glob-escaped.** `-path` takes a glob, so `*`, `?`, `[` and `\` in an
  excluded path are backslash-escaped before the pattern is embedded: `-path 't/[x]'` does not
  match a directory named `[x]` (verified on GNU `find`). An exclusion that silently stopped
  applying would put an excluded subtree back under the recursive watch.
- **The output ends with the channel's sentinel printed a second time**, as the login-shell
  snapshot does ([ssh](ssh.md)). The agent stops reading on that closing marker rather than on
  EOF, which an account whose rc file leaves a background child holding stdout never sends.
- **Only the sweep's reader may consume the closing marker.** It is the same bytes as the
  opening one, and a short sweep's whole output - opening marker, records, closing marker -
  arrives in the read that opens the channel whenever the agent gets to the channel after the
  sweep has finished. That read takes the opening marker and nothing after it, and hands the
  rest back to the channel byte for byte ([security](security.md)); an opening read that also
  took the closing marker would leave the sweep's reader waiting out its whole deadline for a
  marker that had already come.

Every sweep logs one `sweep:` line (`RemoteSweep.logLine`). A truncated sweep's line also says how
the read ended, when the last byte arrived and the tail of the channel's stderr, which between
them tell a script that died on the server from a channel that stalled. The agent logs a notice
when it first keeps a directory the sweep could not read, and another, with how long that lasted,
when it lists the directory again.

### `-printf` and cost

On GNU `find` the sweep replaces `-print0` with

```
-printf '%p\0%y\0%s\0%T@\0%i\0%m\0%U\0%G\0'
```

so every hit carries type, size, nanosecond mtime, inode, mode and owner and needs no follow-up
`stat` ([item index](item-index.md)). Elsewhere each returned path is `stat`ed over SFTP, one round
trip each.

The time test and `-printf` each cost a `stat` per entry on the server, which is most of what a
sweep spends ([measured](../quirks/servers.md#find-time-test-costs-a-stat): over a million files,
204 ms bare, 850-900 ms with `-cmin`, 1.6-3.0 s with `-printf`). The incremental sweep of that
tree is under a second and returns one record; that is what the 60-second cadence is sized
against. A cold NAS is what the 30-minute insurance sweep is for.

The second walk runs only in a batch whose `find` failed, and costs about one more walk of the
tree with no time test ([measured](../quirks/servers.md#find-skips-below-an-unreadable-directory)
on a loaded machine, so the ratios are what carry over). On GNU `find` it took 0.59-0.70 s
against 4.2-7.0 s for the `-cmin` sweep of a million files in 1,000 directories, and 4.5-5.5 s
against 9.1-9.9 s for a million files in 100,000 directories; on busybox, which `stat`s every
entry either way, about as long as the sweep itself; on BSD `find`, 0.27 s against 0.29 s over
200,000 files. A directory that never becomes readable, another account's private directory or a
`lost+found` inside a pinned tree, makes its batch pay the second walk on every sweep, and
excluding it stops that.

## Lifetime of anything we start on the server

sshd kills a server-side process only when it notices the session is gone, and with
`ClientAliveInterval` unset a connection that died under a sleeping laptop is noticed when TCP
gives up, hours later. Every reconnect would add another helper holding another full set of
watches until `max_user_watches` ran out.

Setting `ClientAliveInterval` does not help: a child that has left the foreground job survives
the session being reaped, on every server measured
([measured](../quirks/servers.md#background-child-survives-a-kill), with [`ClientAliveInterval`
set or not](../quirks/servers.md#client-alive-does-not-reap)). The wrapper below is the only
thing that ever kills what we started, so nothing is started bare.

### The heartbeat wrapper

The stdin script ([security](security.md)):

1. starts the command in the background with stdin from `/dev/null`, so the child cannot consume
   the heartbeat lines;
2. loops reading stdin, where the agent writes a heartbeat line every **15 s**;
3. kills what is left and exits when no line has arrived for **60 s**, stdin hits EOF, or the
   child has exited.

The same wrapper runs the sweep and the helper, so nothing we start outlives the connection by
more than a minute. The helper also stops on its own when its pings stop, so for it the wrapper is
the second line of defence.

The child is checked with `kill -0` once per heartbeat: after every line in the `read -t` branch,
after every tick of the watchdog. Without the check a child that exits early - a sweep that
cannot `cd` to its root, a helper that crashes - leaves the wrapper reading heartbeats with the
channel open, and the agent waits out its whole deadline for output that never comes. The channel
closes within one heartbeat interval of the child's exit instead, plus the 2 s the kill below
waits. A zombie still answers `kill -0`, so the check relies on the shell having reaped the
child: bash, zsh and busybox ash have reaped it by the time the next heartbeat line is read, dash
by the time the watchdog's `sleep` returns
([measured](../quirks/servers.md#shell-reaps-a-finished-child-by-the-next-heartbeat)). That holds
for a shell started with SIGCHLD unblocked, as sshd starts a session; where a shell keeps the
zombie, the wrapper ends on EOF or silence, as it would without the check.

In the `read -t` branch the check comes before the line is relayed, but the child can exit
between the two, and one that has exited answers `kill -0` until it is reaped. A write into a
FIFO nobody reads raises `SIGPIPE`, whose default action ends the wrapper before its kill, so the
wrapper ignores `SIGPIPE` from the moment the child is forked: the write fails, and the next
heartbeat's check ends the wrapper the ordinary way. The child, forked first, keeps the default.
What the wrapper forks later inherits the ignore in dash, bash and busybox ash, the watchdog's
heartbeat reader among them, which does the relaying in that branch
([measured](../quirks/servers.md#write-to-an-unread-fifo-raises-sigpipe)).

`read -t` is used where `sh` supports it (bash, zsh, ksh, busybox) and a `sleep`-and-mtime
watchdog where it does not (dash). The script chooses for itself, in a subshell so that dash's
`read: Illegal option -t` cannot take the shell down, and the probe records which. The watchdog is
the ordinary Linux branch: the exec channel runs `sh`, and `/bin/sh` is dash on Debian and Ubuntu
whatever the login shell is ([measured](../quirks/servers.md#debian-sh-is-dash)).

### Traps in the watchdog branch

Each of these ends with the wrapper dead and the child running, or a healthy child killed about
five seconds in:

- **The stamp file is written with `touch`, not `:`**, and its path is unquoted so `$TMPDIR`
  expands. A redirection failure on a POSIX special builtin ends a non-interactive shell outright.
- **The heartbeat reader reads from a descriptor duplicated in the parent** (`exec 7<&0`). The
  reader runs in the background, and with job control off a background child's fd 0 is replaced
  by `/dev/null`; `<&0` on the child cannot recover it, because the shell substitutes fd 0 in the
  fork before applying that command's redirections.
- **Every subshell clears the `EXIT` trap first.** Subshells inherit the wrapper's cleanup trap
  and run it on exit, so the one-second `read -t` probe would otherwise delete the stamp file the
  moment it finished.

### What the wrapper kills: `-$$`, never `0`

When the wrapper gives up it signals, in order:

- the child, by pid;
- the child's direct children, with `pkill -P` where there is one;
- the watchdog's heartbeat reader, by pid: it holds the channel's stdout, and while it lives the
  channel does not close;
- the process group it leads, spelled `-$$`, which catches anything the child left behind (a
  `( sleep 300 & )`).

`kill … 0` means "whatever group I am in", which is not ours everywhere. OpenSSH gives each
session its own session and process group
([measured](../quirks/servers.md#openssh-gives-a-session-its-own-group)). Tailscale SSH does not:
every session of every client sits in `tailscaled`'s process group
([measured](../quirks/servers.md#tailscale-shares-the-process-group)), so `kill -TERM 0` reaches
the account's other sessions and the connection under them, killing the helper's own exec channel
and dropping the master once a sweep cycle.

`-$$` is the same group wherever sshd gave us one, because a process group's id is its leader's
pid; where it did not, our pid leads no group and the kill is a harmless `ESRCH`. The child is
signalled by pid on both passes, so the helper does not survive on either kind of server, and the
reader is signalled by pid too, so the channel closes on either.

sshd makes the account's login shell the leader of the session's group, and `sh -s` leads it only
where the login shell replaced itself with `sh -s`: bash, zsh and busybox ash do, and dash, tcsh
and fish fork it
([measured](../quirks/servers.md#wrapper-kills-itself-where-it-leads-its-group)). Behind a login
shell that forks, `-$$` is an `ESRCH` on OpenSSH too, and what the child left behind beyond its
direct children survives the wrapper, as it does under Tailscale SSH.

### How the wrapper ends

The last kill is `kill -KILL -$$`, and a wrapper that leads its group is in it, so the signal ends
the wrapper before its `exit 0`. sshd reports a session killed by a signal and `ssh` exits **255
with nothing on stderr** ([measured](../quirks/servers.md#signal-kill-is-255-with-no-stderr)), the
same as for a connection that went. A wrapper that leads no group reaches its `exit 0`. Measured
against OpenSSH with the shipping wrapper: 255 on EOF, on silence and with the child killed from
outside, and 0 behind a login shell that forked `sh -s`
([measured](../quirks/servers.md#wrapper-kills-itself-where-it-leads-its-group)). The stamp, the
mark and the relay FIFO are removed by the `rm -f` ahead of the last kill, because a `SIGKILL`
runs no `EXIT` trap.

The agent decides nothing on that status. A sweep is over at its closing marker, and a helper's
death is read from the clocks and from whether the master is still alive
([When the Mac sleeps](#when-the-mac-sleeps)); the status goes into the log line and the `status`
note, nowhere else.

### When the Mac sleeps

Nothing runs on the Mac while it sleeps, so a sleep is a gap in the heartbeats as long as the
sleep. At the will-sleep message the agent drops every master ([ssh](ssh.md#dead-connections)), and
the wrapper ends with its stdin. A dark wake delivers no power message, and neither does the sleep
that follows it ([measured](../quirks/macos.md#dark-wake-sends-no-power-message)): a connection
brought up in a dark wake is still held when the Mac sleeps again, and a sleep of a minute or more
ends the helper on it. The wrapper kills the helper and ends, which closes the channel ([How the
wrapper ends](#how-the-wrapper-ends)). The connection itself can outlive that: with
`ClientAliveInterval` unset the server drops it only when TCP gives up.

A helper killed that way is not a failure of the tier. A stream that dies is put down to the
sleep when, between two heartbeats the agent wrote, or between the last of them and the moment the
death is noticed, the clock that counts sleep ran at least **45 s** further than uptime, which
stops while the Mac sleeps. The pair is `CLOCK_MONOTONIC_RAW` and `CLOCK_UPTIME_RAW` on macOS, and
`CLOCK_BOOTTIME` and `CLOCK_MONOTONIC` on Linux: each pair is one clock read with and without the
time asleep, so the two move together while the Mac is awake and their difference grows only while
it sleeps (`ChangeDetectionLadder.ClockReading`). The wall clock is no measure of a sleep. NTP and
the user step it at will, and a step forward of a minute would read as a minute asleep. 45 s is
the wrapper's 60 s allowance less one 15 s heartbeat interval: the shortest sleep that can have
used up the allowance. The allowance and the interval come from `RemoteScript.HeartbeatSettings`,
which the wrapper is written from and the agent's heartbeats are timed by
(`ChangeDetectionLadder.sleepMayOutlastWrapper`).

The gap is measured between the agent's own heartbeats because they are what the wrapper counts.
The helper's bytes are no measure of it: what the helper wrote before it was killed waits in the
server's and the network's buffers and arrives in a burst on wake, just ahead of the end of the
stream. A heartbeat written after the wake can go out before that end arrives too, so a gap that
qualified is remembered until the stream proves it is alive: bytes read after the gap at two
moments at least one heartbeat interval apart. A live helper writes its own heartbeat every 15 s
and passes within 30 s; a dead one never does (`ChangeDetectionLadder.HeartbeatGaps`).

A death the sleep explains costs no downgrade, no hold and no `status` note. The agent logs that
the helper stopped while the Mac slept, and a full sweep covers what the stream missed. With the
connection still up a cycle runs at once: it starts the helper again on that connection, then
sweeps. With the connection gone as well - the channel exits 255 with its master - the reconnect
starts the helper, as it does for every stream that ends with its connection
([Reconnect](#reconnect)). The same wake runs the wake path from the agent's look at its clocks
([offline](offline.md#a-sleep-with-no-power-message)), so a connection the sleep left half-open is
checked and replaced at the wake, not when a request or keepalive finds it. Any other death of the
stream with the connection up is a transient failure of the tier, held for the ladder's backoff.

## Tier 2: remote helper

`sshdrive-helper` is a single static Rust binary built from this repo, embedded in
`SSH Drive.app`, for:

- `linux/x86_64`, `linux/aarch64`, `linux/armv7` (older Synology and QNAP boxes)
- `darwin/arm64`
- `freebsd/x86_64`

A platform outside that list is the one case where a server with shell access stays at the sweep
tier, and `status` asks for an issue with the `uname -sm` output ([cli](cli.md)): adding a target
is cheaper than any other push mechanism.

It is on by default and first in `auto`: it is the only push mechanism, the only tier that reports
renames, and needs nothing installed on the server.

### Deployment

Over the existing connection:

1. **Probe** `uname -sm` and a writable, executable directory: `$XDG_CACHE_HOME/sshdrive`, else
   `~/.cache/sshdrive`, else `/tmp/sshdrive-<uid>`.
    - Only the probe of a location that runs the helper (`HelperCleanup.runsHelper`, passed as
      the probe script's `check` argument) tests the directory, by running a program it writes
      there, and it removes again whatever it had to make for the test, parents included. Any
      other location's probe names the directory and writes nothing on the server.
    - The deployment makes the directory, and any parent missing above it, with `mkdir -m 700`
      (`helperMkdir`), so the directory exists only on a server the helper has been deployed
      to, and a removal reads the directory a probe named (`knownHelperDirectory`), not only one
      it tested. The mode is then asserted with a `setstat`, because `mkdir`'s attributes pass
      through the server's umask and 0700 can land as 0755.
    - Used only if owned by the account. Ours and too open: set back to 0700. Not ours, or will not
      take the mode: refused, not adopted, since `/tmp/sshdrive-<uid>` is a predictable name on a
      shared host.
    - "Executable" is tested by running the uploaded binary with `--version`, which catches
      `noexec` mounts.

2. **Upload** `sshdrive-helper-<version>-<os>-<arch>` over SFTP unless `sha256sum`/`shasum` of the
   remote copy matches the hash embedded in the app.
    - Without either tool, verification is the remote size against the embedded binary plus
      `--version`; any mismatch re-uploads. `--version` prints the SHA-256 the binary computes of
      its own executable at startup - a hash compiled into a file cannot be that file's hash - so
      the fallback makes the same claim `sha256sum` would.
    - The upload goes to a temp name and is renamed into place ([writes](writes.md)), never written
      over the existing file. A helper of the same version may be running from that path for
      another Mac. Writing over a running executable fails `ETXTBSY` on Linux, and on macOS it is
      allowed and the truncation kills the process running from the file
      ([measured](../quirks/servers.md#write-over-a-running-executable)). The rename leaves the old
      inode to the process using it on both.
    - The version is tied to the app release; upgrades take the same path. Other versions whose
      mtime is older than seven days are removed, so two Macs on one account running different
      app versions each keep their own file. A `.sshdrive-upload-*` temp file that old is an
      upload cut off before its rename and goes by the same rule.
    - This is the one exception to the `RelativePath` chokepoint ([security](security.md)), since
      it writes outside every location root. The SFTP layer exposes a probe-chosen absolute
      directory plus one filename component, no `..` and no nesting, and nothing on the File
      Provider path can build one.

3. **Start** `<path>/sshdrive-helper watch --json --root <root> --roots-from-stdin` from the same
   `sh -s` wrapper as every other remote command ([security](security.md)), path and root
   single-quoted into the script and never on the command line. Feed it the root set and read
   NDJSON events (below). The agent pings every 15 s from the moment the channel opens, not from
   `ready`, and the helper exits after 60 s without one.
    - `ready` may take up to **120 s**. The helper's first act is a walk of the root set to
      establish its watches, and on a large pinned tree that is tens of seconds; a shorter
      deadline fails a healthy helper on every attempt. A `ready` that never comes is a
      transient failure, and the channel is closed.
    - **One stream per connection.** A cycle, a reconnect and `add` can each ask for the stream,
      and only one attempt runs at a time. A stream that comes up on a connection that has since
      been replaced is stopped rather than installed, and a reconnect ends any attempt still
      waiting for `ready` on the old one.
    - **A stream that comes up is sent the root set as it is then.** It was started with the set
      as it was, and a cycle sends a new set only to a stream that is running, so a set that
      changed before `ready` - a rebuild's walk putting the viewed set back while the reconnect's
      stream starts, a folder opened - would reach the helper only at the next cycle, ten minutes
      away on an idle location.
    - **The silence watchdog.** The helper writes a heartbeat every 15 s whether or not anything
      changed, so a running stream that has delivered nothing at all for **60 s** on the agent's
      monotonic clock is dead: a helper that hung, or a channel that stalled under a connection
      whose other channels still work. It is torn down and counted as a transient failure,
      unless the Mac's sleep explains it ([When the Mac sleeps](#when-the-mac-sleeps)).
    - **A new root set is a walk.** The helper applies a root set by walking every root again,
      synchronously. It writes a heartbeat at least every 15 s while it walks, but a helper built
      before it did says nothing until the walk ends, so for **120 s** after a root set is sent -
      the allowance `ready` gets for the first walk - silence is not death. The allowance is not
      ended early by the next byte, since a heartbeat already in the pipe would end it before the
      walk began.

### The NDJSON protocol

```
{"op":"create|modify|delete|rename|overflow","path":…,"from":…,"size":…,"mtime_ns":…,"inode":…}
```

plus a heartbeat every 15 s and the lines below. `helper/src/proto.rs` declares every line and
its fields, those of the `sweep` subcommand included.

- **`ready`**, first. The ladder settles on the first tier that *starts*, and this is the byte
  that says the binary is running rather than that `sh` printed something.
- **`error`**, so a helper that cannot establish a watch says why instead of dying quietly.
- **`root_gone`**, `{"op":"root_gone","path":…}`, when a root's own watch sees it deleted or
  renamed (`IN_DELETE_SELF`, `IN_MOVE_SELF`; kqueue's `NOTE_DELETE`, `NOTE_RENAME`) and nothing
  watches the directory it sat in. Where something does, that watch reports a `delete` or a
  `rename` and no `root_gone` is written. It is never a `delete`, which applies at once past the
  guard: the root's own watch cannot tell a deletion from a rename, nor say where a renamed root
  went, so the agent lists the nearest directory the server still has ([scope](#scope)).
- **`rescan`**, `{"op":"rescan","path":…}`, when the helper cannot say what changed in a directory
  it watches. The agent lists the directory: a listing that fails keeps every row, and one that
  succeeds goes through the guard
  ([measured](../quirks/servers.md#a-directory-the-account-cannot-read)).
    - The kqueue build learns what changed by reading the directory and comparing the reading
      with its last one, so a directory it cannot read in full - no read or search permission,
      an error part-way through - is reported this way, and its last complete reading is kept
      for the next comparison; so is the first complete reading of a directory it could not
      read when its watch began. Read as empty, such a directory would be every entry in it
      deleted, at once and past the guard. Without read permission `readdir` fails `EACCES`;
      without search permission it works and every `lstat` in it fails `EACCES`. So a failed
      `readdir`, or an `lstat` failing with anything but `ENOENT`, makes the reading
      incomplete. A path that is gone, or names another directory by the time the reading
      ends (its device and inode, checked after the reading), is left to the delete and
      rename events.
    - The inotify build names every entry whatever the directory's mode, but the agent learns
      about a new name by listing the directory, and that listing fails while the account
      cannot read or search it. A directory a change arrived in meanwhile is reported this way
      once the account can. So is a directory that appears inside a recursive root, or one
      under it, that the walk reporting what it already holds could not read.
    - A watch refused for want of permission - on a directory without read permission, or one
      under a directory without search permission - or for want of watches or descriptors ([an ssh
      session's low descriptor limit](../quirks/servers.md#session-descriptor-limit-is-low),
      [kqueue](#freebsd-kqueue-plus-a-sweep)) is tried again, and once it is in place the
      directory and every directory under it that a recursive watch then reaches are reported this
      way: nothing saw what changed in them before. The inotify build reports each once the
      account can also search it, and owes it the report until then: `inotify_add_watch` asks
      only for read permission on the directory, so a directory the account can read and not
      search (mode 600) is watched, and `sftp-server` lists it as empty with no error. A
      `rescan` reported then would find it empty, or fail where the index has rows under it,
      and would not be reported again, leaving what it holds to a full sweep.
    - The kqueue build's 60 s sweep cannot see below a directory it cannot read or search, and
      its window moves on, so once the account can read such a directory again, it and every
      watched directory under it are reported this way
      ([kqueue](#freebsd-kqueue-plus-a-sweep)).
    - Neither build can wait for a mode to come back: a refused directory has no watch of its own,
      and a directory above a watched one regaining search permission raises nothing on the watch
      below it. So every 15 s (`RETRY_INTERVAL`) the helper tries the refused watches again, the
      kqueue build reads again each directory whose last reading was not complete and each one its
      sweep could not read, and the inotify build asks again about each directory it owes this
      report. A retry that still fails writes nothing.
    - Both builds decide whether the account can list a directory with `walk::can_list`, which
      opens it and looks a name up in it, its first entry or `.` when it has none, as the
      listing will: an empty directory without search permission opens and reads as empty, and
      only the lookup shows it cannot be searched. Never with `access(2)`, which can grant what
      the open refuses ([measured](../quirks/servers.md#access-can-grant-what-open-refuses)): a
      directory owed a `rescan` on its word would be owed nothing, and the agent's failed
      listing of it never asked for again.

A path that is valid UTF-8 travels as `path`; one that is not travels as `path_b64`, base64 of the
raw server bytes, because a JSON string is UTF-8 by definition
([names and attributes](names-and-attributes.md)). Tier 1 cannot carry such a path at all.

The agent's half is the ping, a line `.`, and the root set. The helper starts with the set on its
argv, as `--shallow`, `--recursive` and `--exclude`, which carry UTF-8 paths only, and every later
set is a line on its stdin, in which a path that is not UTF-8 travels as `{"b64":…}`:

```
{"op":"roots","shallow":[…],"recursive":[…],"excluded":[…]}
```

- **Every path in both directions is spelled the index's way:** relative to the location root, with
  the location root itself the empty string - `docs/a.txt`, never the `./docs/a.txt` a sweep root
  is spelled for `find`. The helper compares paths byte for byte, and an exclusion in the sweep's
  spelling matches nothing, so tier 2 would watch and report the whole excluded subtree.
  `ChangeDetector` takes all three of the helper's lists from one `RootSet`;
  `excludedSweepPaths()` is tier 1's alone.
- **An exclusion prunes the walk of the recursive root it sits in, and nothing else**, as the
  sweep's prunes go to its recursive `find` alone (the helper's `RootSet::prunes(root, path)`). A
  root at or under an exclusion - a directory opened there, the directory a re-pinned file sits in,
  a re-pinned directory - is watched as a root. The excluded directory's own creation, deletion or
  rename is still reported, by the watch on the directory it sits in; tier 1 sees the same change as
  that directory's ctime moving.

### How the helper's stdin reaches it

Background children are started `< /dev/null` so they cannot swallow the heartbeat lines, yet the
helper is fed on its stdin, and only one process may read a pipe. So the wrapper stays the only
reader and relays every line into a FIFO it makes in the helper's directory, given to the child as
its stdin (`RemoteScript.stdinRelay`).

- Where `mkfifo` fails, the helper starts `< /dev/null` with the root set of that moment on its
  argv, and the wrapper is its only kill switch
  ([measured](../quirks/servers.md#server-may-have-no-mkfifo)).
- The FIFO is swept on every deployment. The wrapper's `EXIT` trap removes its own, but the trap
  does not run when the wrapper is `SIGKILL`ed, which is every abrupt client kill.
- The relay fragment already ends in a `;`. Spliced in as `… || break; <relay>; done` it makes
  `;;`, which dash answers with `Syntax error`, and the channel dies before the helper starts
  ([measured](../quirks/servers.md#dash-rejects-double-semicolon)).

### What it adds over the polling tiers

- inotify, FSEvents or kqueue used directly: a change arrives in about a second.
- Root-set changes applied live.
- Real rename events with identifiers preserved; a rename onto an existing path is applied as a
  modify of that path ([item index](item-index.md)).
- Nanosecond mtime and inode in every event.
- Server-side coalescing and a fixed ignore list: our own `.sshdrive-upload-*` and the editor
  scratch names `.*.swp`, `*~`, `.#*`, `4913`. `.git` is not on it: a repository browsed through
  the mount must show a current `.git` or `git status` acts on stale objects. `status` prints the
  list on its change-detection line.
- An `overflow` event, which makes the agent run a sweep rather than miss changes.
- A `sweep` subcommand doing tier 1's job with size, mtime and inode included, and naming
  each directory it could not read.

It never listens on a socket, never runs detached, and exits when its stdin closes or its pings
stop. A directory that is itself an NFS or FUSE mount on the server produces no events under any
facility; the insurance and reconnect sweeps cover it.

### FreeBSD: kqueue plus a sweep

kqueue reports content changes only through a descriptor held open on each watched file, so a
recursive watch on a TrueNAS Core share of a hundred thousand files would be a hundred thousand
open descriptors. On `freebsd` the helper watches directories with kqueue for creates, deletes and
renames, and finds content changes with its own `sweep` every 60 s over its roots. `status` shows
`helper (kqueue + 60s sweep)` rather than claiming push latency. A kqueue event says only that a
directory changed, so the helper reads the directory and compares the reading with its last
complete one; a directory it cannot read in full is a `rescan`, never an emptied directory
([measured](../quirks/servers.md#a-directory-the-account-cannot-read)). The 60 s sweep has the gap
the agent's own sweep has ([tier 1](#a-directory-the-sweep-cannot-read)): it sees nothing below a
directory it cannot read or search, and its window moves on past an in-place edit made there,
which no directory watch reports. The helper keeps each directory its sweep could not read and
tries it every 15 s; once the account can read and search it, the directory and every watched
directory under it are each a `rescan`, and the agent lists them.

Each watched directory holds a descriptor, and a session starts with a soft limit far below what
the system allows: 256 in an ssh session on macOS, where the hard limit is unlimited
([measured](../quirks/servers.md#session-descriptor-limit-is-low)). The helper raises its soft
limit at startup as far as the system lets it - to the hard limit, and on macOS and FreeBSD no
further than `kern.maxfilesperproc` (46080 on the build VM), which caps it even when the hard
limit is unlimited - and watches as many directories as that allows, less 32 it keeps for
reading them. A directory past that is refused like one without read permission: one complaint,
so the agent sweeps, and a retry every 15 s that watches it as descriptors come free, as they do
when a watched directory is deleted. The inotify build holds one descriptor whatever it watches;
its limit is `fs.inotify.max_user_watches`, per user and shared with every other program of that
user, and a watch refused with `ENOSPC` is complained about once, naming the limit, and tried
again the same way.

### Telling the user, and failures

- `sshdrive add` says it will upload the helper, naming the directory the probe chose, **before**
  the upload: "SSH Drive will upload a small helper binary to ~/.cache/sshdrive on this server to
  watch for changes; disable with `sshdrive set <name> helper off`".
- `add` then waits, bounded, for that first deployment to settle before printing its capability
  report, so it cannot disagree with a `status` a moment later. A deployment still in flight is
  reported as `deploying`, not as a server that cannot run the helper ([cli](cli.md)).
- `status` shows the exact remote path and version.
- `helper off` stops it and removes the binary and its directory by `remove`'s rule
  (`HelperCleanup`): not while another location of this Mac that runs the helper logs in to the
  same `user@hostname:port`, or an `ssh -G` fails ([cli](cli.md#set)). Only a location that runs
  the helper counts, the sftp backend with `helper` on and `watchMode` `auto` or `helper`
  (`HelperCleanup.runsHelper`): counting the others would leave the binary on the server for good
  once two locations sharing an account had both turned it off, each removal kept for the other.
  The removal is made over the connection that is up, and for a location with none at the end of
  its next reconnect sequence, which `config.json` records (`helperRemovalOwed`, saved with
  `helper: false`) so that an agent restart does not lose it. The attempt reads `config.json`, not
  the runtime's copy of the location, which is the one it started with. It is made once, whatever
  it decides, and a connection that drops first leaves it to the next; only on the server it is
  owed: a `set` that moves the location to another server or account clears it, and without a
  connection the old server keeps the helper ([cli](cli.md#set)). `helper on` re-enables the
  helper and clears the debt.
- A deployment failure is never fatal: the location continues at the next tier and `status` says
  why. A transient one is retried on the ladder's backoff; a permanent one on the next connection
  or after 30 minutes, whichever is first.
- A helper that cannot be started for a reason that is not about the server - no exec channel to
  spare right now, a location root that does not resolve for a while - holds the tier on the
  same backoff, so the retry is seconds away rather than at the next idle cycle. A location that
  is offline holds nothing: the reconnect starts the stream.

Every deployment asks the exec channel first, whether or not the file is there, because the
same channel has to vouch for the upload afterwards. A channel that does not answer at all -
refused, closed, or silent to the deadline - is a transient failure, "the server's exec channel
did not answer", and **nothing is uploaded**: an upload it could not verify would be removed
again, and on a connection whose exec channels keep failing that is the whole binary uploaded
every minute for as long as the connection lasts. A server probe refused a session marks the
cached channel budget suspect too, so the next connect measures it again.

"The helper could not be uploaded" is two verdicts (`HelperDeployment.verdict`, split by
`HelperDeployment.uploadFailureIsPermanent(after:)`). Only the first is about the file: the second
is what an exec channel that will not run `sha256sum` or `--version` produces, and read as
permanent it would park the location at the sweep tier for the connection against a server that
is fine a minute later.

| What happened | Verdict |
|---|---|
| A hash came back and disagreed | about the file: **permanent** |
| The size matched and nothing could vouch for the contents (an exec channel that will not run `sha256sum` or `--version`) | **transient**: costs the tier only for the ladder's backoff |

## Mass-deletion guard

A directory that lists empty was not necessarily emptied. A ZFS dataset not yet imported after a
NAS reboot, an external drive not yet mounted, an autofs share that timed out: each presents an
empty directory at the same path, and the `realpath` check ([security](security.md)) passes because
the mount point is still there. Reporting that literally deletes everything beneath it from the
replica: the cache goes, with every local xattr and Finder tag; kept subtrees re-download when the
data returns; every item comes back under a new identifier.

### The rule

A diff's deletions are held when they would remove:

- at least half of a directory's known, non-hidden items **and** at least 20 of them, or
- everything in the root, when the root held anything at all.

Held items are recorded in `held` with the time first seen missing and stay visible in Finder.
The directory is re-listed **5 minutes** and again **30 minutes** after that first absence:

- still missing after the second re-check: the deletions are applied;
- back: the hold is cleared and nothing was ever reported.

Both intervals are measured on the clock that counts sleep while the Mac has not rebooted since
the first absence, by this run of the agent or an earlier one, and on the wall clock across a
reboot ([item index](item-index.md#stored-times)). A step of the wall clock therefore applies no
deletion early and holds none late.

A directory rename rewrites `held.dir` as well as `held.path` ([item index](item-index.md)), or
the re-checks re-list a name that no longer exists and the holds never resolve.

### An empty listing is asked a second question

OpenSSH's `sftp-server` `lstat`s every name `readdir(3)` gives it and leaves out each one that
fails, so a directory the account has no search permission on lists as empty, `.` and `..` included,
with no error ([measured](../quirks/servers.md#a-directory-the-account-cannot-read)). Taken at its
word, a `chmod a-x` on the server empties the directory in Finder, at once wherever it held fewer
than 20 items. So a listing that comes back empty for a directory the index holds names in `lstat`s
one of them. Without search permission that fails `PERMISSION_DENIED` whatever the name, and the
listing fails with it and keeps every row. `NO_SUCH_FILE` lets the empty listing stand, and so does
an `lstat` that finds the name, which has been made again since the listing; any other failure fails
the listing, which could not be checked. A directory without read permission needs no second
question: its `opendir` fails `PERMISSION_DENIED`.

`sshdrive status` shows "14 deletion(s) held in Photos, re-check at 14:32";
`sshdrive accept-deletions <name> [path]` applies them now. The time is the earliest re-check
booked for that directory's rows, placed on the wall clock as it reads now. A booked re-check
runs in the first cycle at or after its time, so once the time has passed the line says
`re-check at the next cycle`: no cycle has run since, or the re-list could not read the
directory. Deletions held for a pending upload (below) are a line of their own, `waiting for an
upload to finish`, with no time.

### Opening a held item

The fetch fails as `.cannotSynchronize` carrying the `ENOENT`, never `.noSuchItem`. From
`fetchContents` neither error removes the item
([measured](../quirks/macos.md#fetch-errors-are-reversible)); they differ in what the reader is
told, and "does not exist" is the wrong thing to tell them while the row, the pin and the hold
remain. (`item(for:)` is where `.noSuchItem` does delete the user's file,
[extension](extension.md).)

### What it covers

The guard applies to deletions **inferred from a listing**: a tier 0 poll, the re-`readdir` of a
dirty directory at any tier, the reconnect sweep, the root's own listing, and the listing of the
nearest directory a root that has gone is read through, whether tier 0's `readdir`, the sweep's
`gone` record or the helper's `root_gone` sent the agent there, the listing of a directory the
helper said `rescan` for, and the listings of a directory a sweep could not read, once one can
([tier 1](#a-directory-the-sweep-cannot-read)).

It does not apply to the helper's delete events. An `rm -rf Photos` produces one event per item
and is real; a vanished mount produces no events at all. Holding events would only leave thousands
of ghosts in Finder for 35 minutes. A `root_gone` or a `rescan` is not a delete event: the agent
answers it with a listing, and the guard applies to that.

### Pending uploads are always held

Deletions of items the system has not uploaded are held as well. The system does not lose a
pending edit on an item reported deleted: it re-offers it as a **`createItem`**
([measured](../quirks/macos.md#pending-edit-on-a-gone-item-is-re-offered-as-a-create)). The path
is still on the server - the deletion was wrong - so the create meets the server's file, and the
agent answers it with that file and writes the edit beside it as a conflict copy
([writes](writes.md#a-name-the-server-already-holds)). The save reaches the server only under
another name, and since there are no tombstones the item comes back under a new identifier,
losing any pin or tag.

`enumeratorForPendingItems()` lists more than uploads: an item whose download has not finished is in
it too, and answers `isUploaded` false just as an edit does
([measured](../quirks/macos.md#pending-items-list-downloads-too)). What tells them apart is
`isUploading` and `isDownloading`, and an item that is downloading and not uploading holds no
deletion (`PendingItem.awaitsUpload`, which the guard and the reconcile walk both read). A download
has no edit to strand, and a hold for it would never end: a pinned directory deleted on the server
leaves its eager download pending, the extension's listing of the path fails for as long as the row
is there, and the row is there because the deletion is held. An item that leaves either flag
unanswered holds.

Every re-check holds a pending item's deletion again. After the second its row keeps the time
that re-check was booked for, which is now past, so every cycle re-lists the directory, and the
first one after the upload is done applies the deletion or finds the item back. The pending set
is the one the last cycle read from the system.

The download can still keep the deleted directory in the mount after the deletion is applied.
The system removes a directory deleted through the working set only once the listing pending
beneath it has finished, and a listing that failed `.cannotSynchronize` - a subdirectory the
account cannot read gives one - is one it never retries on its own
([below](#what-the-system-never-retries)). So when a download the pending set lists has lost its
row, the agent signals `.cannotSynchronize` resolved, after the working-set signal that carries
the deletion: at the end of a cycle, and after a helper event that deleted something, because at
tier 2 the next cycle can be ten minutes away. The system retries the listing at once, the agent
answers `.noSuchItem`, and the directory leaves the mount within a second. The agent sends it once
per such download, not every cycle the system still lists it. A listing that failed `.noSuchItem`
instead is retried on its own, after 6, 9 and then about 20 s, and needs nothing.

### What the system never retries

An operation that fails `.cannotSynchronize` is held, `next:'never'` in `fileproviderctl dump`,
until macOS is updated, the app is installed again, the same build included, or the provider calls
`signalErrorResolved(.cannotSynchronize)`, which retries every such operation in the domain once, at
once, however often it has failed before
([measured](../quirks/macos.md#cannot-synchronize-is-held-until-signalled)). Nothing else
retries it: not `signalErrorResolved(.serverUnreachable)`, not a working-set signal, not a new
extension process, not a temporary disconnect and reconnect. The extension answers
`.cannotSynchronize` for everything the agent cannot do, a permission refusal and an SFTP `FAILURE`
among them, so this is a save into a directory the account cannot write to, a pinned directory's
eager listing of a subdirectory it cannot read, a full disk. `reimportItems(below:)` is no retry:
it takes the subtree out of the pending set and offers each item back as a create
([writes](writes.md#reimported-items)), and nothing calls it.

The agent cannot see why an operation failed or whether the cause has gone. It sees the pending
set and what changed on the server, so while the set lists an item that may be waiting on such a
failure, it sends the signal (`CannotSynchronizeRetry`):

- after a reconnect, which includes the first connection of an agent that has just started;
- at the end of a cycle that applied a remote change to the item or to the directory it sits in,
  the helper's events since the last cycle included: the `chmod u+w` on the directory a save was
  refused in, or the refused subdirectory made readable;
- after a download the set lists has lost its row, once per download ([above](#pending-uploads-are-always-held));
- otherwise at the end of the first cycle 30 minutes after the last signal, on the clock that
  counts sleep.

An item may be waiting when its `uploadingError` or `downloadingError` is `.cannotSynchronize`, or
when it is a download that reports no error at all, which is how a failed eager listing sits in the
set ([measured](../quirks/macos.md#held-listing-is-a-pending-download)). A download that is only
still running counts as well; the signal retries nothing but failed operations. "A change to the
item or its directory" is a row the cycle changed or deleted whose identifier, or whose
directory's, is the item's or its `parentItemIdentifier`: a change to what a directory holds is a
change to the directory. A refused subdirectory whose listing goes through again changes what it
holds, and after an ACL refusal is lifted that is the only row the cycle changes
([measured](../quirks/macos.md#held-listing-is-a-pending-download)). Since a listing rewrites its
directory's own row ([what every tier produces](#what-every-tier-produces)), the sweep's hit on a
directory that was `chmod`ed is enough as well.

A signal while the cause is still there costs one retry of every waiting operation, which
fails again and is held as before (measured for [operations held after
`.cannotSynchronize`](../quirks/macos.md#cannot-synchronize-is-held-until-signalled) and [a
held listing](../quirks/macos.md#held-listing-is-a-pending-download)). The change rule signals
at most once a cycle - once a minute while the location is touched, once every ten minutes
otherwise - and a retry that fails changes nothing on the server, so it brings no signal of
its own.

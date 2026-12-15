# Offline behaviour

A mount whose server is unreachable stays usable for everything already on the Mac, fails
everything else in under a second, and comes back without the user doing anything. The one thing
to know: the agent reconnects on its own schedule, because the system barely retries anything.

## What the user sees

| Situation | What happens |
|---|---|
| Open a file already downloaded, network down | The system serves reads from local storage. We are not called. |
| Browse a folder listed before, network down | Served from the system's replica; the refresh request gets `.serverUnreachable` and Finder shows the cached listing. |
| Browse a never-listed folder, network down | `.serverUnreachable` at once; Finder shows the folder as unavailable. |
| Save a file, network down | The system stores it locally, marks it "waiting to upload" and calls `modifyItem` again on retry. The agent fails fast until it can connect, then the flush goes through. |
| Network returns | The agent's `NWPathMonitor` fires, a connection attempt runs, and on success the agent calls `reconnect()` on a domain the system holds disconnected, then `signalErrorResolved(.serverUnreachable)`, then `signalEnumerator` for the working set. |
| Laptop wakes from sleep | Same path as network returns; the masters were already dropped at the will-sleep message ([ssh](ssh.md#dead-connections)). A connection still held on wake - the Mac slept without the message - is checked with one round trip and replaced if it does not answer within 10 s. A dark wake sends no message at all, and the agent's own look at its clocks runs the same path ([A sleep with no power message](#a-sleep-with-no-power-message)). |
| Agent not running | The domain shows a disconnect message ([extension](extension.md)); everything already cached keeps working. |

!!! warning "`signalErrorResolved` is what flushes the queue"
    It is the only call that makes the system retry pending uploads and fetches
    ([measured](../quirks/macos.md#signal-error-resolved-is-the-only-flush)). Neither reconnecting
    on its own nor `signalEnumerator` for the working set wakes the flush. The working-set signal
    is still sent, for the working set. A save made while the domain was disconnected is the
    exception: the system never offered it, and `reconnect()` does ([When `disconnect(reason:)` is
    used](#when-disconnectreason-is-used)).

## What the system does while we are down

- A queued `modifyItem` is re-offered on a doubling backoff with no ceiling in sight, past five
  minutes after ten minutes offline, each retry on a freshly launched extension instance
  ([measured](../quirks/macos.md#queued-write-retry-schedule)).
- A `fetchContents` that failed is **never** re-issued: the read that provoked it gets `ETIMEDOUT`
  and nothing comes back until something opens the file again
  ([measured](../quirks/macos.md#no-fetch-retry)).
- A working-set change enumeration that keeps failing is throttled with no useful ceiling: 27
  consecutive `.serverUnreachable` answers took one domain to a 47-minute retry, and the mount took
  no server-side change while every other path worked
  ([measured](../quirks/macos.md#failing-change-enumeration-is-throttled)).

An agent that reconnected only when asked would leave a mount dead until the user clicked it, and a
save waiting on an interval that only grows. So the agent reconnects on the breaker's backoff
without being asked ([the backoff is a reconnect schedule](#failing-fast-the-gating-rules)), notices
a master that exited while nothing was asking, and retries once, through the breaker, a read that
meets a silently dead connection ([silent death, and the read
retry](#failing-fast-the-gating-rules)).

Only `signalErrorResolved` clears the working-set throttle, so the working set has an XPC fallback
and both the extension and the agent clear the backoff explicitly.

## When `disconnect(reason:)` is used

Network outages do not disconnect the domain: throwing `.serverUnreachable` is enough and keeps it
writable. A domain is disconnected only while retrying is pointless until the user acts:

- the server refused a password the askpass gave it (`passwordRefused`);
- the server's host key changed, or is not in `known_hosts` (`hostKeyFailed`);
- the location's root resolves somewhere other than the path recorded for it (`rootChanged`,
  [security](security.md#the-root-is-canonical-and-verified));
- the agent is missing, which the extension handles itself ([extension](extension.md)):
  `disconnect(reason:options:)` works from inside the extension
  ([measured](../quirks/macos.md#disconnect-works-from-the-extension)).

The agent disconnects with `.temporary` and the sentence `sshdrive status` gives for the same
stop: the breaker's, or the unstored-secret advice, for a refused password, with the location's
name quoted as a shell needs it, for a changed key the `ssh-keygen -R` command followed by
`sshdrive auth`, for a key `known_hosts` does not hold `sshdrive auth` alone, and for a moved
root both paths and the two commands that end the stop (`DomainDisconnection`). While the domain
is disconnected the system answers every request for it itself, failing it `FP -1004` with the
sentence attached, and starts no extension: a downloaded file still opens, a fetch fails
`ETIMEDOUT`, a folder never listed fails, and a save or a new file succeeds on the Mac and waits.
Finder draws the sentence across the top of the mount's window, cut off at the window's width
([measured](../quirks/macos.md#temporary-disconnect-holds-until-reconnect)). A disconnect without
`.temporary`, the kind Apple's header keeps for a log-out, also draws a "Delete “SSH Drive”…"
button beside it.

A host-key stop is still retried on the slow schedule behind its disconnect, each attempt a fresh
`ssh` against `known_hosts`: a key the user accepts in a terminal, or a return to the network
where the name reaches the right server, connects at the next attempt, and the connection
reconnects the domain. A failure to agree on a host-key algorithm is classified with the host-key
stops, but nothing of ours ends it, so `status` gives `ssh`'s own words and the domain stays
connected ([host keys](secrets.md#host-keys)).

A refused key is retried on the slow schedule, so its domain stays connected and `status`
explains it. A stop caused by the authentication deadline ([secrets](secrets.md)) does **not**
disconnect the domain either. Requests keep arriving and fail fast with `.serverUnreachable`
while the location is stopped
([measured](../quirks/macos.md#requests-keep-arriving-while-calls-fail-fast)), and the first one
that arrives while the user is present re-arms the attempt, so the domain has to stay connected
for that trigger to exist. `sshdrive status` carries the explanation in that case.

The domain is reconnected by:

- **a connection coming up.** `reconnect()` is a step of the reconnect sequence
  (`ReconnectSequence`), ahead of `signalErrorResolved`, and offers the saves the system held while
  the domain was disconnected at once: the first arrived 0.1 s after it
  ([measured](../quirks/macos.md#temporary-disconnect-holds-until-reconnect));
- **the user acting.** `sshdrive auth` and `sshdrive debug breaker <name> --connect` clear the
  stop and reconnect the domain straight away, and an attempt that meets the same stop
  disconnects it again. A `set` and `sshdrive agent restart` build a new gate, which has no
  stop;
- **a new runtime.** Whenever the agent starts a runtime, and after every `add(domain)`, which
  lifts a disconnect on its own
  ([measured](../quirks/macos.md#temporary-disconnect-holds-until-reconnect)), it asks the
  system for the domain's state and reconnects a domain disconnected by anyone while its gate
  has no stop: one an agent that was killed left behind, or the extension's. A start that fails
  does the same and leaves no gate, because the next request is what starts the location again,
  and none reaches the agent while the domain is disconnected;
- **the agent's look.** Every minute, on a timer that counts sleep, the agent asks the system
  for its domains and settles every one the system holds in a state the agent did not put it in.
  A disconnect it did not make is lifted while the location's gate has no stop that disconnects:
  the extension's, from a moment it could not reach an agent that was running all along. Nothing
  else would lift that one, because the system starts no extension for a disconnected domain, so
  no request arrives, and a connection that never dropped runs no reconnect sequence;
  `domains()` reports the extension's disconnect at once
  ([measured](../quirks/macos.md#domains-list-reports-a-disconnect-at-once)). The system also
  posts `NSFileProviderDomainDidChange` to the agent for it, but it posts that for the agent's
  own calls too, and the timer is what bounds how often a domain the extension keeps
  disconnecting is handed back: an extension that can never reach the running agent - a peer the
  agent refuses, which `sshdrive doctor` reports - disconnects the domain again at its next
  call, and the look reconnects it at most once a minute. A disconnect of the agent's own that
  the system no longer holds is made again;
- **the agent exiting.** It reconnects every domain it disconnected. A disconnect outlives the
  agent ([measured](../quirks/macos.md#temporary-disconnect-holds-until-reconnect)), and while
  one lasts no extension runs that could say the agent is missing.

A retry that meets the same stop leaves the disconnect alone. One that meets another stop
reconnects the domain and disconnects it again with the new sentence, because Finder keeps
drawing the first sentence a domain was disconnected with until it is reconnected
([measured](../quirks/macos.md#temporary-disconnect-holds-until-reconnect)).

## Failing fast: the gating rules

Waiting for a TCP timeout freezes Finder, so every remote call is gated.

1. **No path.** `NWPathMonitor` says there is no path at all: `.serverUnreachable` immediately.
   This covers Wi-Fi off, but not a powered-down NAS or a tailnet that is down while the Mac is
   online. A location with no path fails every call fast and schedules no retry, so the path it
   holds must always be the last one reported. Changes reach the agent one at a time, in the
   order the monitor reported them; every location records a change before any location acts on
   it (acting on a lost path drops a master, and the `-O exit` is a suspension the next change
   can arrive in); and a change that a newer one has overtaken stops where it is rather than
   writing its older answer over the newer one (`networkPathChanged`). An older "down" that went
   on past a newer "up" would leave every location after the one it was waiting on with no path,
   on a Mac whose path is satisfied, with no change and no timer to correct it. A location started
   while the path is down starts with no path.

2. **Circuit breaker.** A per-location breaker covers the rest. After a failed connection attempt
   the location is marked down for a backoff interval, during which every call fails fast without
   touching the network:

    - 2 s, doubling to 60 s, jittered by +/-20 % so locations on one dead server do not retry
      in step;
    - 300 s while the failure is a key agent that is not ready ([ssh](ssh.md#key-agents));
    - a wake from sleep resets it, and so does the network path coming back. The agent passes on
      only a change of `NWPathMonitor`'s status, so a path that comes back is one that was
      reported unsatisfied first; a Wi-Fi hop straight from one network to another, which never
      goes unsatisfied, does not reset the breaker, and the wake that usually comes with it does.

    **While an attempt is in progress, calls wait for it**, bounded by the attempt's own remaining
    deadline: at most the 60 s authentication deadline ([secrets](secrets.md)), measured from the
    spawn of `ssh`, which already contains the 15 s `ConnectTimeout` (never the two added). On
    success the waiting calls run; on failure they all get `.serverUnreachable` at once and the
    breaker opens.

    Failing waiting calls fast instead was rejected: the first enumeration after login or wake
    would arrive during the connect, fail, and Finder would show the folder as unavailable until
    the user clicked again, since the system does not retry an enumeration on its own. The system
    does not time out an `enumerateItems` held the full 60 s
    ([measured](../quirks/macos.md#no-timeout-on-enumerate-items)), and Finder draws a static
    circular progress indicator in place of the item's dataless badge for the length of the wait,
    with no alert (measured on macOS 26.4, 2026-09-04).

3. **`ConnectTimeout=15`** bounds the TCP and banner phase of the one attempt that does go out. 15
   rather than 5 because `ProxyCommand` tunnels such as `cloudflared access ssh` routinely take
   longer than 5 s to hand over a connection. The 60 s authentication deadline runs from the same
   spawn and bounds the whole attempt.

4. **Silent death, and the read retry.** A connection that died silently is found by the
   per-request deadline ([sftp](sftp.md#request-deadlines)), by the master watch, and around sleep
   by dropping the master outright or checking it on wake ([ssh](ssh.md#dead-connections)), so the
   breaker opens within seconds rather than after the keepalive window. The master watch polls the
   master process every 15 s while a connection is up, with nothing on the wire: an idle location
   whose master was killed, or gave up under `ServerAliveInterval`, is dropped and reconnected
   without waiting for a request. The request that finds a dead connection is **retried once**,
   through the breaker, if it is a read or a metadata call: the retry either waits for the attempt
   in progress or fails fast because the breaker is open.

    Writes are not retried. An upload's source cannot be replayed and a `rename` that may already
    have landed must not be re-sent; a failed write is the one thing the system does re-offer.
    Without the read retry, the first double-click after a master died is spent discovering the
    death, and since the system never re-issues a failed `fetchContents`
    ([measured](../quirks/macos.md#no-fetch-retry)), that one call is the whole of the user's
    experience of it.

5. **The backoff is a reconnect schedule.** When it expires the agent attempts a connection whether
   or not anything has asked, and a connection that drops is attempted again at once. The reason is
   the read retry's own: waiting to be asked would make "the server came back" mean "the user
   clicked twice". The attempt is what produces the `signalErrorResolved` that flushes the queue.

    While the breaker owes an attempt at a known time - backing off, or stopped with a slow
    retry due after a refused key or host key - exactly one retry is scheduled for that time. A
    drop that finds no connection up (a second call failing on the stale connection after a
    failed reconnect, the will-sleep drop of a location that is backing off) leaves the breaker
    and its retry as they were. With no network path the retry does nothing, and the path's
    return is the attempt.

    A call's failure counts against the connection it ran on. A call that started on a connection
    since dropped and replaced, and fails late, neither drops the new connection nor counts as one
    of its missed deadlines.

    A drop the gate made on purpose - the will-sleep message, a lost path - is not undone by the
    change detector: the helper's stream ending with it is not a reason to call the transport, so
    nothing reconnects between the will-sleep message and the wake.

6. **Auth and host-key failures stop the backoff.** A refused credential or a host key that does
   not match `known_hosts` ([ssh](ssh.md#exit-classification)) is not retried every minute. What
   replaces the backoff depends on what was refused.

    **A refused password stops reconnection outright.** The attempt sent a password or a
    keyboard-interactive answer when the askpass broker served its `ssh` such a prompt. That is the
    signal; the method list on stderr is what the server allows, not what was tried. Every retry
    would send the same stale password again, and `pam_faillock` (`deny=3` is common) or `fail2ban`
    counts each one towards locking the account or banning the Mac. A password that becomes right on
    its own is rare; a lockout is severe. So nothing retries it: not a timer, and not wake, a path
    change or an unlock. It waits for `sshdrive auth <name>`, which asks for the password without
    sending the refused one again and stores it ([secrets](secrets.md#sshdrive-auth)),
    `sshdrive debug breaker <name> --connect`, any `sshdrive set` change to the location, or
    `sshdrive agent restart`, and `status` says so. An empty answer counts: with no stored
    password the broker answers empty, and `ssh` still sends it; `status` then names the item that
    is not stored. Locations that share a host and user share the `password:` keychain item, and
    each of them spends its one attempt before it stops, so N such locations cost the server N
    failed logins at the first reconnect after the password changed, and none after.
    `sshdrive auth` for one of them reconnects the others that use the item.

    **A refused key or host key is retried slowly**, because the cause is often temporary - a home
    directory that is not mounted yet refuses every key in it, and a server reached on another
    network presents another key:

    - 5 minutes after the failure, doubling to a 30-minute cap, each interval jittered by
      +/-20 % like the backoff. The timer's attempts are made whether the screen is locked or not;
    - at most one early attempt per interval, on wake, the network path coming back or a screen
      unlock, which does not move the interval (`retryStopNow`, which takes the trigger with its
      lock reading). A wake or a path change while the screen is locked makes none and leaves it
      to the unlock (`deferredToUnlock`): an attempt then meets whatever refused the last one - a
      key agent or a keychain that needs the user, a person who is not there yet - and would
      spend the interval's attempt before anyone could answer. An event within 60 s of the last
      attempt is merged into it and makes no attempt of its own, so a lid opening - a wake, a
      path and an unlock seconds apart - is one attempt, not three. The 60 s count sleep, so a
      wake is never merged into an attempt made before the Mac slept. The unlock is never merged
      into an attempt made while the screen was locked, the timer's included
      (`lastAttemptWhileLocked`);
    - no early attempt once four attempts made in the last ten minutes have ended in a stop
      (`refusalBudget`, answered `overBudget`), a rule of its own because an unlock can follow a
      locked attempt by seconds. The worst case is two attempts per interval: four in any ten
      minutes, ten in the first hour and six an hour after that. A refused key is not counted by
      `pam_faillock`, and four in ten minutes stays under `fail2ban`'s default of five. The ten
      minutes count sleep, as the server's own count does. Both windows are read on
      `continuousNow`; the backoff, the bound on a waiting call and this slow retry are on uptime,
      with the timers that act on them;
    - at once, and with the interval cleared, on `sshdrive auth <name>`, any `sshdrive set` change
      to the location, `sshdrive agent restart` (the breaker lives in the agent's memory), or
      `sshdrive debug breaker <name> --connect`.

    Every retry is a fresh `ssh` that checks `known_hosts` as it always does, so a changed host
    key is never accepted, only checked again; a new key is the user's to accept, with
    `sshdrive auth <name>` ([secrets](secrets.md#host-keys)). `status` says the location is
    stopped, why, and when the next attempt is.

    A stop caused by the authentication deadline ([secrets](secrets.md)) gets none of this. An
    unattended attempt there can make a security key blink or a phone prompt fire with nobody to
    answer it, so it waits for the re-arm: a screen unlock or a request arriving with the user
    present, one attempt each.

## A sleep with no power message

A dark wake, and the sleep that ends it, deliver no power message
([measured](../quirks/macos.md#dark-wake-sends-no-power-message): 18 dark wakes in one log, none
of them heard). With nothing to run the wake path, a connection brought up in one dark wake was
trusted, half-open, through the next, and a breaker kept the backoff it had.

So the agent also watches its clocks. Every 15 s, one heartbeat interval, it compares the
clock that counts sleep with uptime, which stops while the Mac sleeps ([change
detection](change-detection.md#when-the-mac-sleeps) has the pair), and when the Mac has slept
**45 s** or more since the last look it runs the wake path as the did-wake message would: the
breaker is reset, a connection still held is checked with one round trip and replaced if it
does not answer within 10 s, a location with none connects, a refused key's early attempt is
made or left to the unlock, and every location runs a full sweep. The trigger names the
sleep, `wake from a 612 s sleep, seen on the clocks`, in the log and as the full sweep's
reason in `status`.

- **The timer counts sleep.** It sleeps on `ContinuousClock` (`Task.sleep(for:clock: .continuous)`,
  through `AgentClock.sleep(continuousSeconds:)`), so a deadline that passes while the Mac sleeps
  goes off as soon as it wakes, dark wake included. `Task.sleep(nanoseconds:)` is on uptime, stops
  with it and would still owe the rest of its interval, up to 15 s after the wake.
- **So does every read on a channel.** A read waiting on a channel the sleep left open - a
  sweep's, a probe's, the wait for the helper's `ready` - gives up at the wake if its deadline
  passed meanwhile, because a read's deadline is on the clock that counts sleep. `ByteStream.read`
  takes a `ReadDeadline`: an instant on a `TimeSource`'s `continuousTime()` together with that
  clock, because `SystemAgentClock` counts from boot and `SystemTimeSource` from the start of the
  process, and an instant from one read against the other is off by the uptime. Its timer sleeps
  on that clock and is cancelled when the read ends any other way. A loop bounded on the clock
  that counts sleep, such as the sweep's or a probe's, is then over; one bounded on uptime, such
  as the wait for `ready` or `HelperDeployer`'s reads, catches `readTimedOut` and reads again
  with what it has left.
- **45 s is the helper's bound** ([change detection](change-detection.md#when-the-mac-sleeps)):
  the shortest sleep the heartbeat wrapper may not have survived, read from the same two clocks
  that put the helper's death down to the sleep, so the two never disagree about one sleep. A
  shorter sleep leaves the helper running, and a connection it killed is found by the master
  watch or the per-request deadline, as on a Mac that never slept.
- **One sleep runs the wake path once.** A full wake delivers the did-wake message, and the look
  goes off at the same wake, in either order. Each notice moves the reading the next one measures
  from, so a look after the message finds no sleep. The message runs nothing when the wake path
  has run since the last will-sleep message and the clocks show no sleep since it did; a
  will-sleep the path has not answered, or a sleep since the last notice, makes it run
  (`WakeWatch`). A dark wake that becomes a full wake (`DarkWake to FullWake` in `pmset -g log`)
  is the ordinary case: the look ran at the dark wake and the message adds nothing.
  `sshdrive debug power did-wake` runs the path whatever the clocks say, and `debug power` prints
  `wake.runs`, `wake.sleepsSeenOnClocks` and `wake.messagesAlreadyAnswered` beside the IOKit
  counters.
- **What a night costs.** Each dark wake that follows a sleep of 45 s or more costs, per location,
  one `lstat` of the connection it holds or one connect where there is none, a reconnect where the
  sleep killed the connection - owed anyway, and paid by the first request otherwise - and one
  full sweep: a `find` over the root set from the last server timestamp at tiers 1 and 2, a
  `readdir` of every root at tier 0. A refused key makes no early attempt behind the locked
  screen, so a night of dark wakes does not spend its intervals.

## After a connection comes up

Each connection the gate brings up runs the reconnect sequence ([change
detection](change-detection.md)) on a task of its own, and every connection has a generation.
Sequences run one at a time per location, and each step runs only while its connection is still
the gate's: a sequence for a connection that dropped part-way leaves the rest to the next one, so
the probe and budget in force are always the live connection's. The first connection is made
from inside the location's start, before its runtime is registered; its sequence waits for the
start to finish rather than skipping steps. An attempt that completes after its gate was shut down
or released - the runtime dropped by `set` or `remove`, the agent stopping - runs `-O exit` on the
master it brought up, which would otherwise belong to nobody.

`applyConnection` records the connection's channel budget and server probe before anything that
can fail - a root that is missing for the moment, a missed deadline - so the ladder decides on
what this connection found even when the rest of the step fails.

Two answers a connection can come up without are asked again on that connection, 30 s after it
came up, doubling to 10 minutes, until they are answered or the connection goes:

- **A server probe that went unanswered** - the script stalled past its deadline, its channel was
  refused or met a dying master, its output stopped short. That is not "no shell access", which
  only the server's own answer says ([security](security.md)). The last probe the server did
  answer stays in force, in the runtime and in `capabilities.json`, until the re-check answers;
  the ladder is then re-applied. A probe refused a session (`MaxSessions`) also says the channel
  budget on record may be wrong: it is marked suspect, so the next connect measures it, and the
  budget is asked again on this connection as below. A connection whose master died during the probe is never handed
  out at all: the attempt fails and the breaker tries again.
- **A channel budget that was inconclusive** ([ssh](ssh.md#the-probe)). The connection runs on the
  channels it got. A clear answer with room for more than it holds drops the connection and
  reconnects, since a channel cannot be added to a connection that is up; this is the one case
  where a working connection is replaced on purpose. It waits while a download or an upload is
  running on the location - a dropped `fetchContents` is never re-issued
  ([measured](../quirks/macos.md#no-fetch-retry)) - and is asked again at the next re-check, or
  taken up by the next reconnect that happens anyway, since the answer is on record by then. Three
  inconclusive re-checks in a row with the master still running is wording nobody has seen, and
  that connection stops asking; the next connect probes again.

Answers that did come back but keep the location below the tier its `watchMode` asks for - no
shell, a `noexec` cache directory, a budget with no channel for the helper - are asked again on
the same connection every 30 minutes, the budget only while it is below unrestricted, and the
ladder is re-applied ([change detection](change-detection.md)). The 30 minutes count sleep, as a
permanent verdict's do: they are how long a fact about the server is believed, and the server runs
on while the Mac sleeps. The fast re-checks before them are a retry backoff and wait on uptime,
like the breaker's.

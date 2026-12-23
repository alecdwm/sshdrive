# The root set and the maintenance timers

Every change-detection tier watches the same bounded set of directories. Nothing outside it is
polled, so tier 0's cost follows what the user is looking at or holding, not everything they ever
browsed.

## The reasons

| Reason | Directories | Leaves when |
|---|---|---|
| `materialized` | every directory holding at least one materialized file, from `enumeratorForMaterializedItems()` refreshed on `materializedItemsDidChange` | the last materialized file in it is evicted |
| `pinned` | every pinned directory, watched recursively, excluded subtrees pruned | the pin is removed, or the directory is deleted |
| `holdsPin` | every directory a pinned item sits in, watched one level deep | no pin is left in it |
| `viewed` | every directory the extension has been asked to enumerate | the 256-entry cap evicts it |

Every root is a directory: a `readdir`, a `find -maxdepth 1` and an inotify watch are all done to
a directory. A file as a root would be refused by tier 0 on every cycle, get no helper watch, and
have its deletion missed by the sweep, so a pinned file is never a root. It is kept current by
the listing of the directory it sits in, which is a `holdsPin` root. A pinned directory gives its
parent the same reason, because its own recursive watch starts inside it: its deletion or rename
shows only in the parent's listing. The location root sits in nothing, so a pin on it is the one
pin with no `holdsPin`.

`materialized` and `viewed` are rows in the `roots` table. `pinned` and `holdsPin` are not
stored: they are read from the pin markers ([pinning](pinning.md)) whenever the set is built
(`RootSet(stored:markers:directoryPins:)`), so they follow every change to a pin - an unpin, a
deletion, which takes the marker with its row, a rename the helper reports - with no write of
their own. A marker that waits for its path after a server move gives neither reason until a
listing finds the path ([pinning](pinning.md#where-markers-live)). A deleted item's row takes its
`roots` rows with it. A row with any other reason counts for nothing and goes at the next refresh
of the set, which every cycle starts with; an index written by 0.1.17 or earlier holds a `pinned`
one for every pin.

A directory a recursive pin watch covers is never added as `viewed`, `materialized` or
`holdsPin`: the watch already walks it. A directory at or under an exclusion inside the pin is not
covered, since the watch prunes the excluded subtree, and keeps its own reasons.

`sshdrive debug roots <name>` lists every root with its reasons and with how the sweep and the
helper take it: `shallow`, `recursive`, or `covered` by a recursive root above it. Each root also
carries its place in the two orders below (`seenOrder`, `listedOrder`) and the wall-clock time of
the same two moments (`lastSeen`, `lastListed`), which nothing sorts by.

## No per-folder refresh

The system enumerates a folder **once, ever**
([measured](../quirks/macos.md#enumerate-once-ever)). Revisiting it, reopening the window, or a
remote change landing while it is open produces no container-enumerator call at all. Everything
after the first listing reaches the window through the working set.

So `viewed` is armed from our own `enumerateItems`, which fires once per folder, and is kept in
the `roots` table across agent restarts: a restart brings no second enumeration, so a viewed set
cleared on restart would never refill. An index rebuilt from the replica gets the set back from
the [reconcile walk](item-index.md#reconcile-against-the-replica), which puts every directory the
replica holds a listing for back in it. A folder with nothing downloaded and nothing pinned is
refreshed only by the poll, and only while it is still in the viewed set.

## Bounding `viewed`: the 256 cap

"Finder has enumerated" is not "the user has looked". `ls -R`, a Spotlight pass, `grep -r`, or
the eager download of a freshly pinned subtree enumerates every directory it touches. Uncapped,
each would stay a polled root for good: one `readdir` per minute per directory at tier 0.

The viewed set holds at most **256** directories per location and evicts the least recently
enumerated. The order is a count the index keeps, not a clock: each enumeration takes the next
number and stores it in the row (`roots.seen_order`), and the count is read back from the table when
the index opens and after every restore (`IndexWriter.nextRootOrder`). So the order holds across an
agent restart, a reboot and a [restore](item-index.md#restore), and no step of the wall clock
reorders it, where one an hour back would make every directory enumerated in that hour the first to
go. The wall-clock time of the enumeration is stored beside it (`roots.last_seen`) for `debug roots`
to show.

## Rotating `materialized` at tier 0

`materialized` is not capped, since dropping a directory from it would leave cached files
unwatched. But a photo library browsed under a one-month TTL leaves thousands of directories
holding one downloaded file each, and a `readdir` of every one per cycle is not proportional to
anything the user is doing.

So each tier 0 cycle lists:

- every `viewed`, `pinned` and `holdsPin` root, and every directory under a `pinned` one;
- at most **64** `materialized`-only roots, round-robin in order of least recent listing.

The listing order is the same count (`roots.listed_order`): a cycle takes one number and stores it
on every root it lists, so they go behind every root it did not list, all together. A step of the
wall clock cannot put the roots it just listed at the front again.

A directory holding only cached files is refreshed every `ceil(M / 64)` cycles, and the cost per
cycle is bounded whatever `M` is. `status` shows the rotation period when it exceeds one cycle.

The rotation is tier 0's alone. Tier 1 passes the whole set to `find`, whose cost is the
server's, and the helper watches all of it. A reconnect's full sweep suspends the rotation for one
cycle ([change detection](change-detection.md#reconnect)).

## A root that has gone

A deletion is only visible as an absence in the listing of the directory it was in. When the agent
lists a directory the server no longer has - a root in a tier 0 cycle or in the catch-up sweep
([change detection](change-detection.md#reconnect)), a directory a sweep or the helper reported - it
lists the nearest ancestor the server does have instead, one level up at a time
(`reconcileNearest`); the location root always answers. That listing goes through the mass-deletion
guard like any other, and the deletion takes the row's `roots` rows and its pin marker with it. A
path that is no longer a directory - one the server replaced with a file or a link - leaves the set,
and the rows beneath it go, whichever listing finds it: its own or its parent's.

Every refresh of the set drops a `roots` row whose path has no directory row. An index written by
0.1.17 or earlier can hold one, because a deletion there left the `roots` rows behind; with no row
there is nothing to list, and every sweep would report the root gone.

At tiers 1 and 2 a root's deletion is an event of the directory it sat in: a `find` of a root that
has gone prints nothing, and the root's own watch says only that it went. That is why the
directory every pin sits in is a root. A `viewed` or `materialized` root's parent need not be one,
so both tiers name such a root themselves - the sweep's `gone` record for a root that is no longer
a directory, the helper's `root_gone` for a root deleted or renamed where nothing watches the
directory it sat in ([change detection](change-detection.md#scope)) - and the agent lists it as
above, through the nearest ancestor and the guard. A renamed root is found there under its new
name.

## Sharing the materialized set

Enumerating the system's materialized set is not free, so the last one read is published.
`sshdrive status` reuses whichever of the tier 0 cycle, the eviction pass
([eviction](eviction.md)) or `materializedItemsDidChange` published it last, rather than
enumerating again.

## Directory renames

A remote rename of a directory reaches tiers 0 and 1 as delete + create of the whole subtree:
cached content under it is discarded and, if kept, re-downloaded. The helper reports the rename
and keeps identifiers and content wherever it watches the directory the renamed one sat in; a
root renamed where nothing does is a `root_gone`, and a delete + create as at the polling tiers.
Recognising moves at the polling tiers is [future work](future-work.md).

## Eviction and pin maintenance

The eviction loop ([eviction](eviction.md)) and the kept-subtree walk ([pinning](pinning.md)) run
in the agent on timers. The agent is not sandboxed, so it `stat`s files under
`~/Library/CloudStorage/…` directly. The TTL takes the replica's mtime from that `stat`; atime is
read and logged beside the decision and decides nothing ([eviction](eviction.md)).

The timers count on the clock that counts sleep, as the change-detection schedule does, so a step
of the wall clock neither stalls a pass nor runs one early. The TTL itself compares wall-clock
times: the last fetch the index stores and the replica's mtime are wall-clock times, and they
outlive the agent.

The index's upkeep runs on a timer of its own, on the same clock: the anchors are pruned when a
location starts and once a day after that ([item index](item-index.md#pruning-and-expiry)), and
`index.sqlite.bak` is written once a day and a minute after a pin change
([item index](item-index.md#backup)).

# Item identifiers and the index

SFTP gives paths; File Provider needs identifiers that survive renames. The agent keeps one SQLite
index per domain, `domains/<id>/index.sqlite`, the only copy of everything SSH Drive knows about
the remote tree. The agent is its sole writer; the extension reads it read-only
([the File Provider extension](extension.md#the-read-only-index-reader)).

## Schema

```
items(identifier TEXT PK, path BLOB UNIQUE, parent TEXT,
      -- path is BLOB: server names are bytes and need not be UTF-8
      type TEXT,                     -- file | directory | symlink
      size INTEGER, mtime INTEGER,   -- whole-second mtime
      mtime_ns INTEGER, inode INTEGER,  -- when the helper or a GNU sweep reports them
      uid INTEGER, gid INTEGER, mode INTEGER,
      generation INTEGER DEFAULT 0,  -- bumped when ns-mtime or inode evidence shows a
                                     -- change SFTP cannot (below)
      content_version TEXT, metadata_version TEXT,  -- the two versions the system holds
      last_fetch REAL,
      pin_state INTEGER DEFAULT 0,   -- 0 inherit, 1 pinned, -1 excluded: the marker
      kept INTEGER DEFAULT 0,        -- effective state, derived by the agent from the
                                     -- markers at and above
      capabilities INTEGER,          -- NSFileProviderItemCapabilities bitmask, derived
      fs_flags INTEGER,              -- NSFileProviderFileSystemFlags bitmask, derived
      link_target BLOB,              -- Mac-side symlink target after the relative
                                     -- rewrite; null for non-links
      hidden INTEGER DEFAULT 0,      -- 1 symlink omitted, 2 name collision, 3 local-only,
                                     -- 4 waiting for its path after a server move
      xattrs BLOB,                   -- Finder tags and other extended attributes, local
      local_content BLOB)            -- bytes of a local-only item such as .DS_Store
INDEX items_parent ON items(parent)
INDEX items_pin_markers ON items(path, pin_state) WHERE pin_state != 0
                                     -- partial and covering: the pin markers alone, in
                                     -- path order, for every build of the root set
anchors(seq INTEGER PK AUTOINCREMENT, changed_identifier TEXT,
        change_kind TEXT,            -- modified | deleted
        at REAL,                     -- when the change was recorded, on the wall clock
        at_continuous REAL)          -- and on the clock that counts sleep; its boot is
                                     -- meta.anchors_boot
roots(path BLOB, reason TEXT,        -- materialized | viewed; the pin reasons are
                                     -- read from items.pin_state
      seen_order INTEGER,            -- when the reason was last refreshed, in a count the
                                     -- writer keeps; the viewed LRU key
      listed_order INTEGER,          -- when tier 0 last listed it, in the same count; the
                                     -- rotation key
      last_seen REAL,                -- the wall clock at those two moments, for
      last_listed REAL DEFAULT 0,    -- debug roots; nothing sorts by them
      PRIMARY KEY (path, reason))    -- the change-detection root set; one directory may
                                     -- carry several reasons, and leaves the set only
                                     -- when the last one goes
held(path BLOB PK, dir BLOB,
     first_missing REAL,             -- first seen missing, on the wall clock
     first_missing_continuous REAL,  -- and on the clock that counts sleep
     first_missing_boot TEXT,        -- the boot those readings belong to
     recheck_at REAL,                -- first_missing plus the delay to the next re-check
     checks INTEGER DEFAULT 0,       -- re-checks made, at 5 and 30 minutes
     reason TEXT)                    -- why the deletion is held, for status
                                     -- (the mass-deletion guard)
unreadable(path BLOB PK,             -- a directory a sweep could not read or search,
           first_seen REAL,          -- first named, on the wall clock
           first_seen_continuous REAL,  -- and on the clock that counts sleep
           first_seen_boot TEXT)     -- the boot those readings belong to; kept until a
                                     -- sweep can read it and it has been listed
listing_errors(path BLOB PK,         -- a directory whose listing failed for a reason of
               error TEXT,           -- its own, with what the last failure met,
               first_failed REAL,    -- when it first failed, on the wall clock
               first_failed_continuous REAL,  -- and on the clock that counts sleep
               first_failed_boot TEXT)  -- the boot those readings belong to; kept until
                                     -- it lists, its row goes or nothing watches it
meta(key TEXT PK, value TEXT)        -- schema_version (4), reconciling, generation,
                                     -- remote_root, sweep_server_time and the moment it
                                     -- was stored (sweep_server_time_local, _continuous,
                                     -- _boot), last_full_sweep, watch_tier, the boot
                                     -- the anchors after anchors_boot_after_seq were
                                     -- written in (anchors_boot), and the moment the
                                     -- backup was written (last_backup_wall,
                                     -- _continuous, _boot), and how many anchors the
                                     -- newest re-anchor wrote (reanchored_rows)
```

| Columns | Explained in |
|---|---|
| `pin_state`, `kept` | [pinning](pinning.md) |
| `capabilities`, `fs_flags`, `hidden`, `xattrs`, `local_content` | [names and attributes](names-and-attributes.md) |
| `link_target` | [symlinks](symlinks.md) |
| `roots` | [the root set](root-set.md) |
| `held`, and the tiers that fill `mtime_ns` and `inode` | [change detection](change-detection.md) |
| `unreadable` | [change detection](change-detection.md#a-directory-the-sweep-cannot-read) |
| `listing_errors` | [change detection](change-detection.md#what-every-tier-produces) |

The agent applies the schema on every open and after a restore: a table or index the database
lacks is created, a column it lacks is added in place, and only then does `meta.schema_version`
move. Nothing is dropped and recreated, since these rows are the only copy of the identifiers. The
read-only reader changes nothing, and plans its queries with whatever indexes the agent created.

### Stored times

A moment the agent measures an interval from, and that has to outlive a restart of the agent, is
stored as three readings: the wall clock, the clock that counts sleep, and the boot that reading
belongs to. Between two readings taken in one boot the interval is the difference on the clock
that counts sleep, which counts the time the Mac slept and which no step of the wall clock moves.
That clock starts again at every boot, so across a reboot the interval is the difference on the
wall clock. A time of day `status` prints is placed on the wall clock as it reads now, by counting
the interval back from it (`StoredTime`).

The boot is named by an identifier the kernel makes once per boot: `kern.bootsessionuuid` on
macOS, `/proc/sys/kernel/random/boot_id` on Linux. Not the boot time: the kernel derives that from
the wall clock, so it moves with every step and would read as a reboot.

Six moments are stored this way:

- the moment the sweep's server stamp was stored, which the next sweep's window counts from
  ([change detection](change-detection.md));
- the moment a held deletion was first seen missing, which both of the guard's re-checks count
  from ([change detection](change-detection.md#mass-deletion-guard)). `recheck_at` is
  `first_missing` plus the delay to the next re-check, so the delay survives any step of the wall
  clock. A re-check is due once the time since the first absence reaches that delay, and `status`
  prints both times placed on the wall clock as it reads now;
- the moment an anchor was written, which its age for [pruning](#pruning-and-expiry) counts from.
  An anchor row carries the wall clock and the clock that counts sleep, and the boot is kept once
  for the table: the first time a writer opens the index in a boot it records the boot in
  `meta.anchors_boot` and the highest sequence number before it in `meta.anchors_boot_after_seq`,
  so every anchor after that number was written in that boot;
- the moment a sweep first named a directory it could not read, which the agent's notice counts
  from when it lists the directory again
  ([change detection](change-detection.md#a-directory-the-sweep-cannot-read));
- the moment a directory's listing first failed, which `status` places on the wall clock beside
  the directory ([change detection](change-detection.md#what-every-tier-produces));
- the moment `index.sqlite.bak` was last written, which the daily [backup](#backup) counts from.

A row written before these columns existed carries only the wall clock and is measured on it.

## Identifiers

- **An identifier is a UUID minted the first time a path is seen,** from a generator seeded once
  per process rather than from the platform's per-call entropy. A first listing of a
  10,000-entry directory mints 10,000 of them, and an identifier is a local name for a row, never
  a secret or a capability.
- **The root is a permanent row** with the empty path and the identifier
  `NSFileProviderItemIdentifier.rootContainer`, created with the domain, so it can carry a pin
  state and xattrs like any other item.

## Renames

- **A user rename or move** (`modifyItem`) updates `path` and keeps the identifier.
- **Moving a directory** rewrites, in one transaction, `path` on every descendant row and on the
  matching rows of `roots`, `held`, `unreadable` and `listing_errors`. In `held` that means
  `held.dir` as well as `held.path`: the guard's 5- and 30-minute re-checks re-list that
  directory, and a `dir` left at the old name would be re-listed for ever and never resolve. An
  `unreadable` entry or a listing error already at a new path names a directory the move
  replaced, and gives way to the one moved there. Pin markers need nothing extra, since
  `pin_state` lives on the same rows.
- The rewrite is O(subtree) per directory rename, the price of path-keyed tables. `parent` is kept
  beside `path` so it can walk by identifier rather than by string prefix.
- **A rename the helper reports** (tier 2, [change detection](change-detection.md)) is applied the
  same way, identifier kept.
- **A helper rename onto a path that already has a row** is applied as a *modify* of the
  destination's identifier, and the source row is deleted. Editors save by writing a temp file and
  renaming it over the original; applied literally, that would give the original's path the temp
  file's identifier and lose its Finder tags and cached content. The helper's ignore rules
  suppress events *about* temp names but still report a rename *out of* one, so a save through
  `.file.swp` or `file~` reaches the index as one content change to `file`.
- **Remote renames at the polling tiers** (tiers 0 and 1) appear as delete + create.

## Versions

### Content version

```swift
content_version = "\(size)-\(mtime)-\(generation)"   // mtime in whole seconds
```

The format is the same at every tier. Size and mtime must be reproducible from a plain SFTP v3
`lstat`, because:

- that is all the conflict check in [writes](writes.md#conflicts) has in hand, and
- a location can change tier mid-session. A tier-dependent format would turn every tier change
  into a modification of every item, and every save on a helper-tier location into a conflict.

**`mtime_ns` and `inode`** come from the helper or a GNU `find` sweep and are used only by change
detection. When either differs from the stored value while size and second-mtime do not (two
writes of equal size within one second, a `cp -p` that preserved mtime), the agent bumps the row's
`generation`. That changes the version and makes the system re-fetch.

Both columns are nullable; null means "unknown: record whatever comes next without comparing".
They are null on a fresh row and **reset to null after every upload of the agent's own**
([writes](writes.md#after-the-upload)). A temp-file-plus-rename upload gives the path a new inode
and ns-mtime that SFTP `lstat` cannot read back, so the stored values are stale the moment it
lands; comparing against them would bump the generation on the next helper event or GNU sweep and
make the system re-fetch the file it just wrote.

### What the conflict check compares

All three fields of the content version, from two sources:

| Field | Source |
|---|---|
| size, mtime | the `lstat` the check has just made |
| generation | the row (the wire cannot carry it) |

Comparing only the `lstat` fields would let a save land on exactly the same-size, same-second
remote change the generation exists to catch.

### Metadata version

The system re-reads an item only when its own version moves. The metadata version is:

| Component | Why it is there |
|---|---|
| the content version | |
| `mode`, `uid`, `gid` | |
| derived `capabilities` and `fs_flags` | a change of the `permissions` setting or of the probed identity recomputes them without touching the mode ([names and attributes](names-and-attributes.md)) |
| effective `kept` (not the marker) | a child's kept state changes when an ancestor is pinned ([pinning](pinning.md)) |
| a hash of the stored `xattrs` blob | moves the version when the *agent* changes the blob, e.g. a restore from backup (`MQ-079`, [names and attributes](names-and-attributes.md#finder-tags)) |

## Deleted rows are deleted

When an item is reported deleted - by a Finder `deleteItem`, a listing diff, a helper delete
event, or the mass-deletion guard applying a held deletion ([change detection](change-detection.md))
- its row is removed in the same transaction that writes the deletion anchor, and its `pin_state`,
`xattrs`, `roots` rows, `unreadable` entry and listing error go with it. When a deletion took a
pin marker, `pins.json` is rewritten once the deletions are applied.

- **No tombstones.** A path re-created later is a new item with a new identifier; the system drops
  the old cache and Finder tags as it does for any deleted item.
- **What that costs:** a remote rename-and-back at the polling tiers, and any Mac app whose atomic
  save reaches the extension as `createItem` + `deleteItem`, which loses an explicit pin or tag on
  that file. The ordinary atomic save is not one of them: TextEdit and a shell temp+rename both
  arrive as one `modifyItem` on the original item (`MQ-049`).
- **No dangling pins.** A pin marker vanishes with its path, so `sshdrive pins` never shows one, and
  the [root set](root-set.md), which reads the markers, stops watching for it. The only pins that
  outlive their items are on an item whose deletion the guard is holding, and the markers a server
  move keeps, which wait for their paths ([a server move](#a-server-move)).
- **A deleted directory can outlive its row in the mount.** The system removes it only once the
  listing pending beneath it has finished, and never retries one that failed
  `.cannotSynchronize` on its own (`MQ-087`). A download the pending set lists that has no row
  any more is the sign, and the agent answers it with `signalErrorResolved(.cannotSynchronize)`
  ([change detection](change-detection.md#pending-uploads-are-always-held)).
- **Local-only rows are the exception** (`hidden = 3`,
  [names and attributes](names-and-attributes.md#ds-store)). They have no remote content, so a
  `readdir` that does not mention one is no evidence it went, and the differ skips it. Only a
  `deleteItem` removes one.
- **So are rows that wait for their path** (`hidden = 4`, [a server move](#a-server-move)). The
  server was never seen to have the path, so a `readdir` that does not mention one says nothing, and
  the differ skips it too.

## A server move

A `set` that moves the location to another server or account ([cli](cli.md#set)) re-creates the
domain, and the index forgets the old server before the location runs again. Every item row goes,
with its `roots` rows, held deletions, `unreadable` entries, xattrs and anchors, and so do the
sweep's server timestamp, the tier and `index.sqlite.bak`, from which a restore would bring the old
rows back. Two kinds of row stay: the location root, and every row that carries a pin marker, pinned
or excluded, whose marker `pins.json` keeps too. Such a row keeps its path, its identifier and its
marker and nothing else of the old server's, and waits for its path (`hidden = 4`):

- The first listing on the new server that names the path takes the row back. It is rewritten from
  the server's attributes, shown and given an anchor, and the marker is in force from then on. A
  move to the same files at a new address keeps every pin this way: the top-level ones with the
  listing of the location root `set` makes as it remounts, each deeper one with the first listing of
  its directory.
- Until then nothing lists it, watches it or reports it: no listing deletes it and no deletion the
  helper reports takes it, the root set reads only the markers in force
  ([pinning](pinning.md#where-markers-live)), and no anchor names it, so the system never hears of
  it. `status` lists it under "not shown", and `pins` shows its marker as waiting.
- A path the new server does not have keeps its row waiting for as long as that lasts. A marker
  change that clears the marker takes the row, and so does an item created or moved to the path from
  the Mac, once the server has made the create or the move: one the server refuses leaves the row
  waiting. A folder moved from the Mac also takes every row waiting at a path one of its items
  lands on.

## A listing is one transaction

Every row and every anchor a `readdir` produces is written inside a single `BEGIN IMMEDIATE`.
Row by row, a 10,000-entry directory is 10,000 autocommits, each its own WAL frame, and that - not
the wire, which reads it in a tenth of a second (`SQ-051`) - is what the enumeration spends its
time on: `ls` of such a directory through the mount failed with `fts_read: Operation timed out`
row by row and completed in one transaction (measured 2026-09-04).

### Nesting

The listing's body calls things that are each a transaction of their own (the deletion, which
writes a row and its anchor together). SQLite has no nested `BEGIN`; a second one fails with
`cannot start a transaction within a transaction` and takes the listing with it. So the index's
transaction helper **nests**, using a `SAVEPOINT` for every level below the outermost.

- **A deletion** takes one level.
- **An anchor takes none.** An `INSERT` is atomic on its own, nothing inside the batch catches an
  error, and a throw rolls the whole listing back either way. A `SAVEPOINT` and `RELEASE` per
  anchor would be four thousand `sqlite3_exec` calls in a two-thousand-entry listing for nothing.
  Its sequence number comes from `sqlite3_last_insert_rowid`, not a `SELECT`.

### The transaction holds the writes and nothing else

The location is an actor and the batch is synchronous SQLite, so while the transaction is open
every other call on that location - a fetch, a write, `sshdrive status` - waits behind it.

- **Before `BEGIN IMMEDIATE`,** for every entry: the path construction, the read of the incumbent
  row, and the `RowBuilder` call that turns the two into a finished row. Reading incumbents
  outside the transaction is safe because the agent is the only writer and there is no suspension
  point between the reads and the batch.
- **Inside:** the upserts, the anchors, then the deletion pass. Rows and anchors land interleaved,
  in listing order; the deletion pass runs after all of them.
- **An unchanged row is not written.** `IndexItem` is the whole of what an upsert binds, so an equal
  row is a no-op; it also carries the same metadata version and `hidden`, which decide the anchor,
  so skipping it cannot change which anchors the listing appends.

### The directory's own row

A listing starts with an `lstat` of its directory ([security](security.md)). When that changes what
the directory grants, which is its mode, its owner and the capabilities, flags and kept state built
from them, the directory's row is rewritten from it in the same transaction, with its anchor, and
the children are built against the new row, since a child's capabilities come from its directory's
mode and owner. A sweep that finds a change on the directory itself lists the directory and not its
parent, so without this a `chmod` there reaches neither the directory's row nor its children's. A
size or mtime that moved alone waits for a listing of the parent, which rewrites the row as one of
its children, with an anchor, or for the next rewrite here. Both move with every entry created,
renamed or deleted in the directory, the agent's own included: the agent records such an entry and
leaves the directory's row as it was, and an anchor for each would have the system re-read the
directory after every save (`A10`). The row is read again just before it is rebuilt, because a
listing of the parent may have rewritten it while this one waited on the wire. The location root is
not `lstat`ed here; its row is rewritten from the `lstat` each connection makes of it.

### Once per listing, not once per entry

The incumbent rows are read on one compiled statement, bound once per path and answered in the
order asked. The write pass holds the row statement and the anchor statement open for its whole
length. Ten thousand entries cost three statement executions each and a handful of compilations in
all, not a cache trip, a wrapper and two resets per row
([statement cache](extension.md#statement-cache)).

## Anchors and the working set

The working set is only ever a change stream. `enumerateItems` on it returns no items and the
current sequence number as the anchor (`MQ-002`).

### Pruning and expiry

- `anchors` is pruned to the newest **30 days** and the newest **1,000,000 rows** beyond the
  newest [re-anchor](#re-anchor)'s, both limits applying. An anchor written in this boot is aged
  on the clock that counts sleep, and one written in an earlier boot, or with no reading of that
  clock, on the wall clock ([stored times](#stored-times)), so a step of the wall clock neither
  expires every anchor at once nor keeps them past their 30 days. The row cap is generous on
  purpose: a pin change writes an anchor per known descendant ([pinning](pinning.md)), and a cap
  in the tens of thousands would let one pin of a large tree push out the anchor the system last
  saw. Anchor rows are a few dozen bytes each.
- The agent prunes when a location starts and once a day after that. The day is on the clock that
  counts sleep, so a day the Mac spent asleep counts and a prune that fell due during a sleep runs
  at the wake. It is not stored: every start of the location prunes at once.
- **The newest anchor stays whatever its age.** It keeps the oldest sequence number above every
  anchor pruned before it. In a table that age had emptied, an anchor the system held from before
  the prune would be answered with an empty change set, which tells the system it is up to date
  (`MQ-004`), and nothing it had not read would ever reach it. A system that holds the newest
  anchor has read everything and is never expired by a prune.
- An anchor the index no longer knows is answered `.syncAnchorExpired`: one older than the oldest
  kept row, and one past the newest. No anchor a sequence hands out is past its newest row, so that
  one came from the sequence a [restore](#restore) or a rebuild replaced, and answering it with
  whatever the new sequence holds past that number would skip every change before it. Pruning,
  restores and rebuilds are its only sources; the system re-asks from a fresh anchor (`MQ-006`).
- **Expiry triggers a full sweep and a re-anchor.** The reader that answers expiry is the
  extension, which sees nothing of the agent's schedule, so when it hands out a fresh anchor it
  tells the agent over XPC, one call per expiry. Expiry alone is lossy: what changed between the
  pruned anchor and the fresh one is in no listing the system will ask for. The agent treats it
  like a reconnect ([change detection](change-detection.md)): one full sweep of the root set at
  once, every difference from the index becoming an anchor after the fresh one, then the
  [re-anchor](#re-anchor), and then a [walk of the mount](#the-walk-after-an-expiry) for the
  deletions the system never read.
- **A container enumerator** hands out the same sequence number and its `enumerateChanges` never
  expires it: a folder refresh is a fresh listing diffed against the index, whatever anchor the
  system holds.
- **An anchor whose identifier has no row** is reported as a deletion. Only a deletion removes a
  row, so the deletion anchor that removed it is further along the same stream or, for one the
  [walk after an expiry](#the-walk-after-an-expiry) wrote, was pruned before the system read it.

### Re-anchor

A change the index already held when its anchor was pruned is no difference a sweep can find, so
after the full sweep the agent writes an anchor after the fresh one for every row the system
holds, in one transaction (`anchorEveryRow`).

- **Every row the system holds:** every visible row and every local-only one, in path order, so a
  directory comes before what is in it. A hidden name - a link that leaves the share, the loser of
  a collision - stays out; an anchor would show it to the system.
- **Whether the sweep finished or not.** The re-anchor needs nothing from the server, and a sweep
  that stopped at a lost connection leaves the rest to the detector's full sweep.
- **Only on expiry.** Expiry is rare, and it costs one anchor per row only then. The working set
  is signalled once for the sweep's anchors and the re-anchor's together.
- **It never expires the anchor it follows.** On a location with more rows than the row cap, a
  prune to the cap alone would take the fresh anchor the re-anchor was written after; the system
  holding it would be expired again, and the agent would re-anchor again, at every prune. The
  number of anchors the newest re-anchor wrote is kept in `meta.reanchored_rows`, and the row cap
  applies beyond it. The fresh anchor is then pruned by count only when more than 1,000,000
  anchors other than the re-anchor's follow it, which is when it would be pruned with no
  re-anchor at all: an expiry after a re-anchor takes a million anchors of other work, as one
  before it did. Expiring every anchor (a [restore](#restore), a rebuild,
  `sshdrive debug anchor expire`) resets the count.
- **A deletion whose anchor was pruned is the one change it cannot carry.** The row has gone, so
  there is nothing to anchor. An `item(for:)` for its identifier would clear it: the reader finds
  no row, checks that no rebuild is in progress ([the meta check](extension.md#the-meta-check))
  and answers `.noSuchItem`, an agent asked in the reader's place answers the same, and the
  system deletes the item (`MQ-011`). But when the system asks is its own decision, and it has
  not been measured; a fetch of the item fails and leaves it in place (`MQ-012`), and the folder
  it is in is not listed again (`MQ-001`). The walk that follows the re-anchor carries it.

### The walk after an expiry

After the re-anchor the agent walks the mount under `~/Library/CloudStorage` as the
[reconcile walk](#reconcile-against-the-replica) reads it - `readdir`, `lstat` and one
`getIdentifierForUserVisibleFile(at:)` per entry, never an open - and writes an anchor for
every item whose identifier has no row. The working set reports an anchor with no row as a
deletion, and one whose row has come back by the time the system reads it as that item, so a
row written in the meantime is never reported deleted. The working set is signalled again for
what the walk anchors (`A13`).

- **It goes down only into directories the index holds.** A directory without a row goes with
  everything in it.
- **It writes the anchors and nothing else,** and leaves `meta.reconciling` alone. While the flag
  is set a missing row means a rebuild that has not reached it, so the walk anchors nothing, and
  it reads the flag again in the transaction that writes the anchors.
- **What it leaves alone:** an item the pending set lists, read before the walk and again after
  it, since a new file waiting for its `createItem` has no row yet and reporting it deleted would
  take it from the user; a `.DS_Store`, which the system keeps in the mount and never gives the
  extension (`MQ-046`); and everything when the pending set cannot be read. Each identifier is
  looked up again in the transaction that anchors it, so a `createItem` that finished during the
  walk is not anchored.
- **It is bounded like the reconcile walk,** by a deadline and an item cap, and what it found
  before either stopped it is still anchored.

### When the reader is not usable

The reader is unusable when the `indexReady` call has not come back, the agent answered no, the
schema is newer than the extension understands, or the file could not be opened. The working-set
`enumerateChanges` then **asks the agent for the same change stream** over XPC
(`enumerateWorkingSetChanges`). The agent answers from the writer's connection with the same query
the reader runs (`IndexChangeStream`), so the two cannot drift.

!!! warning "Never an empty change set, and `.serverUnreachable` only for an unreachable agent"
    - **No empty answer.** The system launches a fresh extension instance for every working-set
      signal (`MQ-003`), so the first `enumerateChanges` races the readiness call. "No changes" at
      the anchor the system holds tells it that it is up to date, and the change is dropped until
      something else signals (`MQ-004`) - a deleted file then sits in Finder indefinitely.
    - **`.serverUnreachable` is reserved for an agent that cannot be reached,** the one case with
      nothing to say. fileproviderd throttles a change enumeration that keeps failing, on a
      doubling schedule, and a throttled domain stops receiving server-side changes at all while
      listings, `item(for:)` and uploads keep working (`MQ-005`).

Clearing the throttle:

- The extension calls `signalErrorResolved(.serverUnreachable)` on its own domain the first time a
  change enumeration succeeds after one has failed. A signalled enumerator is re-scheduled, not
  un-throttled; only that call clears the backoff.
- The agent makes the same call once per mounted location at start, the only way to clear a
  backoff left by an earlier run.

## Backup

The index is the only copy of the identifiers SSH Drive holds, but not the only copy that exists:
the system's replica holds every identifier it was given, keyed by the file it shows the user.
The index runs in WAL mode, and the agent writes `domains/<id>/index.sqlite.bak`:

- once a day, a day after the last backup. The moment is stored in `meta` as a
  [stored time](#stored-times), so the day survives a restart of the agent, no step of the wall
  clock moves it within a boot, and a day the Mac spent asleep counts. A location whose index
  records no backup, or whose backup file is missing, writes one when it starts;
- after a reconcile, once the walk has cleared `meta.reconciling`;
- after pin changes, debounced to at most one per minute: the first change since the last
  pin backup arms one a minute later, on the clock that counts sleep, and every change in
  that minute goes into it, so a Finder multi-select that pins hundreds of items produces
  one backup. A location that stops within the minute writes none, and `pins.json` holds
  the markers until the next one.

Each backup is a `VACUUM INTO` a file beside `index.sqlite.bak`, flushed to disk and then renamed
over it, so the file is always a whole backup: one that fails part-way, or a power cut during one,
leaves the previous backup in place. `VACUUM INTO` itself writes without `fsync`. The backup is
written off the runtime's actor, through a read-only connection of its own: `VACUUM INTO` copies
one snapshot of the WAL database, the last commit before it began, so requests and change detection
go on while it runs, and what the agent writes meanwhile is in the next backup. One backup is
written at a time; a second waits for the first and then writes its own. No backup is written while
`meta.reconciling` is set, since the index is then half walked and the walk writes one of its own
when it is done. A backup that is put off this way, or that fails, is tried again an hour later.

`pins.json` beside the index is a second, human-readable copy of the pin markers, written on every
change, a deletion that takes a marker included. A write that fails is shown by `status` and made
again by every eviction pass until one succeeds ([pinning](pinning.md#where-markers-live)).

## Restore

The health check and the restore run at location start. A corrupt index is restored from the
backup, with the anchors since then expired, and always **into the live database, never over
it**.

1. **If SQLite cannot open the file at all, or it is corrupt with no backup that will go in.** An
   open that fails because the file holds no database SQLite can read (`SQLITE_NOTADB`, or
   `SQLITE_CORRUPT` while it is being opened) gives the location's runtime a writer with no
   connection, which this step reads as a file that cannot be opened (`R41`). An open that fails
   any other way - a lock, a permission, an I/O error - says nothing about what the file holds,
   and the location does not start until the file opens.
    1. Ask the extension, through the callback interface it already uses for transfer progress, to
       close its reader and answer `.serverUnreachable` until told to reopen. This comes first
       because the reader has the `-shm` mapped, and truncating a mapped file under a live
       process faults it on its next access.
    2. Close the agent's own connection. The connections one process holds on a file share one
       record of its locks and one mapping of its `-shm`, so the connection opened after the
       truncate would wait out its busy timeout on the open one's lock, or read the truncated
       mapping and fault (`R40`). The location's previous runtime closed its own when the agent
       dropped it or shut down, though a call in flight may still hold that runtime.
    3. Truncate the database and its `-wal` and `-shm` sidecars to zero length, under their own
       inodes. The sidecars go because a zero-length database with a surviving WAL would have
       that WAL replayed into it. A file that is there and cannot be written fails the
       truncate; it is never skipped.
    4. Open the emptied file. If the truncate or the open fails, the location does not start:
       every request for it is answered `.serverUnreachable`, `status` reads `not started` with
       the reason as its last error, and the next request or command naming it starts it again
       from the top. The extension's reader stays closed: let back in on an emptied file, it
       would read what the next start creates there before the flag.
2. **Copy the backup in** with the online backup API (`sqlite3_backup_init`, the live connection
   as destination) in one write transaction, from a copy of the backup with `meta.reconciling`
   set, `index.sqlite.bak.restoring`. A reader that is not closed - the extension's, when the
   index opened - reads the restored rows from the moment that transaction commits, and the
   backup was written with the flag clear: set after the copy, the flag would leave a moment in
   which every row created since the backup reads as `.noSuchItem` (`E12`). A backup that cannot
   be copied, or whose copy will not take the flag, does not go in. Then apply the schema again
   as an open does - a backup written by an earlier version brings that version's schema back
   with it - and bump `meta.generation`. The backup's anchor sequence is older than the one it
   replaces, and the system may hold any anchor the replaced database handed out, so the highest
   sequence number that database issued is read before anything is copied over it or emptied, and
   the next number is set past it. A database too damaged to answer, and one that could not be
   opened at all, give no number, and the next is set 2^40 past the backup's own instead, which
   the agent logs: backups are a day apart, an hour more while one fails, and 2^40 anchors at a
   hundred thousand a second take four months. The anchors are then expired, and the fresh row
   lands beyond every anchor the system can hold: each is answered `.syncAnchorExpired`,
   however many anchors the walk and the first sweep write before the system asks. An emptied
   file with no backup to copy in, or one that would not go in, starts the same way: past the
   replaced number, or 2^40 past 0, with one fresh row.
3. **Set `meta.reconciling`** and leave it set; the [reconcile walk](#reconcile-against-the-replica)
   clears it.
4. If the extension was closed in step 1, ask it to reopen, and never before step 3.

The walk is owed from the moment anything is copied in or emptied, and the database holds that
debt only from step 3. Before either, the agent writes `index.sqlite.reconciling` beside the index,
holding the replaced database's anchor sequence when it was read, and removes it once
`meta.reconciling` is set. A start that finds the file owes the walk whatever the index says: it
starts the anchor sequence past the number in it, or 2^40 past its own, expires the anchors as step
2 does, sets the flag and then asks the extension to reopen. A start that emptied the file and could
not open it again, or that died before step 3, leaves an index that opens, passes its check and
holds none of the rows the replica has, and served without the flag every one of them would be
answered `.noSuchItem` (`R40`). A marker that cannot be written stops the recovery before it touches
the database, and the location does not start.

`sshdrive status` names the restore, the emptied index, or a recovery an earlier start had not
finished, and what the walk after it did, until the location next starts
([the CLI](cli.md#how-status-is-built)).

Replacing the file at the path is wrong twice over: the `-wal` and `-shm` sidecars belong to the old
inode, so a stale WAL would be replayed into the new file on first open; and the extension's
reader, which holds the database open across calls, would keep reading the unlinked file.

### Reader readiness

An extension instance the system launches between the close and the truncate is covered by one
rule at reader open: before an instance opens the index for the first time it asks the agent
whether the index is ready. An agent mid-restore answers no, so the instance opens nothing and
sends every read to the agent until the answer changes.

- **"Not ready" is a window, not a verdict.** The agent answers no for any location whose runtime
  is not up yet - a domain restart, an upgrade handover - which lasts a few seconds. An instance
  that held the answer for its whole life could never read the index again. So every read that
  meets a non-ready answer asks again, no more often than every couple of seconds. The rule is a
  value with tests of its own, `IndexReaderReadiness`.
- **A schema newer than the extension understands is the one permanent answer:** waiting does not
  make it readable.
- **A reader shut for a truncate** (`closed`) is lifted by the reopen callback and by nothing else.
- **An instance the system tears down** closes its reader and reports `exited`, a state of its
  own and not the restore's `closed`. It is final for that instance: no later answer, failure or
  reopen lifts it. A schema too new is kept instead, because it describes the index. The next
  instance starts over.
- **An agent that cannot be reached at all** leaves the instance free to open the reader; a missing
  agent is the case the direct reader exists for.
- **Any SQLite error** - a corrupt page, a not-a-database header during the truncate window, a
  missing table - drops the reader and sends that call to the agent. It is never answered
  `.noSuchItem`, so a rebuild in progress cannot look like a deletion.

The extension writes what it last knew about its reader - state, the `meta.generation` it last
saw, the last error, and when - to `domains/<id>/reader-state.json`, which `sshdrive doctor`
reports: `ready` and `exited` pass, every other state warns ([the CLI](cli.md#doctor)). The
states are `unknown`, `ready`, `not-ready`, `schema-too-new`, `closed`, `failed` and `exited`. It is the one file the extension writes in the container besides the `-shm`. The
extension is sandboxed, short-lived and usually not running when the question is asked, so the
last thing it said is the only evidence there is.

## Reconcile against the replica

After a restore, and also when there is no backup at all, the index is reconciled against the
replica before anything is re-enumerated. For each entry of the mount under
`~/Library/CloudStorage`:

1. Walk with `readdir` and `lstat` only. Never open a file: that would materialize it.
2. Call `NSFileProviderManager.getIdentifierForUserVisibleFile(at:)`.
3. For a path without a row, create one with the identifier the system already knows, the name,
   the type, and a content version rebuilt from the same `lstat`: `"\(size)-\(mtime)-0"`.

The replica file's size and mtime are the values the system was given for the item, dataless or
not. So an item whose generation was never bumped comes back with exactly the version the system
holds and is not re-fetched; only an item whose generation had moved, which the walk cannot know,
is fetched again. Leaving versions null instead would move every materialized item's version on
the next listing, re-download the whole cache, and turn every pending edit into a conflict.

| Case | Outcome |
|---|---|
| Item listed in `enumeratorForPendingItems()` | Version left null: the replica file holds the pending edit, so its size and mtime are the edit's. It comes back through its own `modifyItem`, whose post-upload `lstat` sets it. A download the same set lists, downloading and not uploading (`MQ-086`), holds the server's size and mtime and is versioned like any other item. |
| Backup row's identifier differs from the replica's (deleted and re-created after the backup) | The replica's identifier wins, since the user's file is keyed by it. The old row's pin marker and xattrs go with the old identifier, as for any deletion. |
| Item created since the backup | Keeps its identifier and its cache instead of coming back as delete + create. |
| Item the replica has never seen | Minted fresh on its next enumeration. |
| File the system holds the content of (`enumeratorForMaterializedItems()`) | A row the walk writes for it takes the walk's time as its last fetch, since the index has no record of the real one: the [eviction](eviction.md) TTL then counts from the walk, and the file stays one more TTL instead of going at the first pass when its mtime is old. Only these, because `status` reads a last fetch as content held when the system has not answered (`E19`). |
| Every row | The metadata version moves (mode, owner and the xattr hash are not in the replica): a metadata re-read, not a transfer. |

The walk cannot recover what only the index held: pin markers come back from `pins.json`, local
xattrs only from the backup. The `viewed` roots come back from the replica, since a folder is
enumerated once ever and the set would otherwise never refill: a directory the replica holds a
listing for has been enumerated, as has the root, and the walk puts each one back in the set,
shallowest first, into the room the 256-entry cap has left and none a recursive pin covers
(`R40`). It evicts nothing, so a set the backup brought back keeps its order.

### Service stalls during the walk

While `meta.reconciling` is set, every enumeration and fetch for the domain is answered
`.serverUnreachable` by the agent. The extension's reader hands `item(for:)` and the working set
to the agent while the flag is set, and the agent refuses those too, since its own index is the
half-built one (`E12`, `C2`). The system serves the walk from the replica.

- **Why the agent stalls:** reading a directory the system considers stale triggers
  `enumerateItems`, and an agent with an empty index would mint fresh identifiers for everything in
  it before the walk got there.
- **Why the flag is needed as well:** the agent-side stall alone would leave the extension answering
  `item(for:)` from a half-built index, and a row not written yet reads as `.noSuchItem`, which
  deletes the file.
- **It outlives a crash:** an agent that starts and finds `reconciling` set redoes the walk before
  serving anything, since nothing else will clear it.
- **The flag is the debt.** A walk is owed for as long as it is set, so a walk that cannot resolve
  the mount, which it reads first, runs nothing and stays owed: the next start runs it, or
  `sshdrive debug reconcile` once the domain answers (`E17`).
- **Change detection waits too.** A cycle that comes due while the flag is set lists nothing and
  stores nothing, and the helper's events wait in the order they came. An item the server deleted
  is still in the replica, because the system is refused the working set: a cycle that deleted its
  row during the walk would have the walk write the row back from the replica, and the sweep stamp
  that cycle stored would keep the deletion from being seen again (`E16`). A location that starts
  with the flag set is held from its first cycle; `sshdrive debug reconcile --force` holds it, and
  lets a cycle under way finish, before it sets the flag. A walk's end, which releases the hold
  when it finds no walk owed, and that command's hold take turns per location, so a walk that ends
  while the command is between its hold and its flag leaves the hold to the forced walk (`E18`).
- **Resuming:** when the flag is cleared, the agent calls `signalEnumerator` for the working set so
  the system asks again for what it was refused, applies the helper's events that waited, and runs
  one full sweep at once: for what the held cycles did not list, and for the rows the walk wrote
  from the replica, which can hold an item the server has deleted.

### Ordering and bounds

- **The walk runs after `NSFileProviderManager.add(domain)`,** never inside location start: it reads
  the system's replica, and `getUserVisibleURL` has nothing to answer until the domain exists.
  The restore therefore leaves the flag set and the walk clears it (gotcha 76). A mounted
  location whose start at launch failed is started later by a request or a command naming it,
  and it runs the walk as soon as it is up, then signals `.serverUnreachable` resolved for what
  it refused meanwhile. Its domain is still registered from before. `sshdrive mount` starts the
  location before its domain exists, so when that start owes the walk it adds the domain first
  and walks after it, without the root listing it otherwise makes, which the stall would refuse.
- **The walk runs on the location's runtime,** as every change-detection cycle, eviction pass,
  upkeep pass and request does, and so do the health check and the restore at location start.
  They all use the runtime's one connection to the index, which is not safe on two threads at
  once, so between the walk's own waits for the system nothing else on the runtime runs. The
  start's recovery runs before anything can reach the runtime, and is held to it all the same,
  so that the order is not what keeps it safe (`E12`).
- **The walk has a deadline and an item cap,** because a replica of a million materialized files
  must not stall a domain indefinitely. A walk that hits either limit **still clears the flag**:
  the alternative is a domain stalled for ever. The paths it never reached get fresh identifiers
  on their next enumeration - the delete-plus-create the walk exists to avoid for the paths it did
  reach.

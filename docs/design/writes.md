# Writes, conflicts and atomicity

Every change the user makes in the mount reaches the agent as a `createItem`, `modifyItem` or
`deleteItem`. Content always lands on the server through a temp file and a rename, never written
in place, and every upload ends with an `lstat` whose result becomes the item's version.

## The upload protocol

The temp name is `<dir>/.sshdrive-upload-<mac8>-<uuid>`, in the destination's own directory
([stale temp files](#stale-temp-files)).

1. **Enter the in-flight set** for the path ([below](#the-in-flight-set)).
2. **Upload to the temp name,** opened with the Mac file's permission bits in the `open` attributes
   (`0644` for an ordinary file, `0755` when the local file is executable; the server's umask still
   applies), as `sftp put` does.
3. **Move it into place:**
    - *create:* the plain, non-overwriting SFTP `rename` ([creating](#creating));
    - *modify:* `lstat` the target for the [conflict check](#conflicts), then
      `posix-rename@openssh.com` over it ([replacing](#replacing)).
4. **`setstat` the mode back** (on a modify, the old file's mode) and set the mtime to the
   `contentModificationDate` the system passed in, truncated to whole seconds, since SFTP v3 carries
   no more.
5. **`lstat` the result** and write the row ([after the upload](#after-the-upload)).
6. **Leave the in-flight set.**

**Durability:** `fsync@openssh.com` after each upload, when the server offers it.

## Creating

The plain SFTP `rename` does not overwrite. OpenSSH's `process_rename` implements it as `link` +
`unlink`, so it fails atomically if anything now holds the name (a hidden link, a collision, a
file created meanwhile). On a filesystem without hard links it falls back to `stat` + `rename`,
which still refuses an existing name, with a race between the two calls. A directory or a link is
made with `mkdir` or `symlink`, which refuse a taken name the same way.

Either way the refusal arrives as a bare `FAILURE` ([the SFTP client](sftp.md)). The agent
`lstat`s the destination to confirm it:

| `lstat` of the destination | What follows |
|---|---|
| something is there | the create is settled as [a name the server already holds](#a-name-the-server-already-holds) |
| nothing is there | an ordinary sync error |

!!! warning "`.filenameCollision` does not settle a create"
    The system draws no alert for it, puts nothing in the pending set, and retries the create on a
    doubling backoff for ever
    ([measured](../quirks/macos.md#filename-collision-retried-for-ever)); once a listing shows the
    server's item it renames the Mac's file on disk and goes on offering the create under the old
    name, which never uploads
    ([measured](../quirks/macos.md#create-collision-is-settled-by-a-rename)). Used as a refusal it
    is the `.Trash` loop of [names and attributes](names-and-attributes.md#no-trash) again. The
    collision error that carries the server's item does settle it, by renaming the **server's**
    item ([measured](../quirks/macos.md#create-collision-is-settled-by-a-rename)).

**Servers whose plain `rename` overwrites.** Servers that are not OpenSSH may overwrite. The probe
(`probeRenameSemantics`) tests this each time a location's runtime starts, by creating two files in
the location root, renaming one onto the other and removing both
([measured](../quirks/servers.md#rename-semantics-vary)); where it overwrites, every create and
rename gets an `lstat` preflight instead, and `status` shows the cost ([the CLI](cli.md)).
`sshdrive set <name> create-check lstat` forces the preflight on a server the user does not trust
on this point.

Every start therefore writes into the location root, so the next sweep of any window reports the
root and tier 0 lists it.

## Replacing

`posix-rename@openssh.com` over the target makes the replacement atomic. The `lstat` for the
conflict check comes after the upload and immediately before the rename, so the conflict window is
one round trip rather than the length of the upload.

- **Owner and group are not restored** (that needs root), and hard links to the old inode are
  broken. Both are documented.
- **Without `posix-rename`** the server gets `remove` + `rename`, a non-atomic window that `status`
  reports as a degraded capability.
- **The directory must be writable.** Creating the temp file needs write permission on the
  directory, so a file the account can write in a directory it cannot is **not saveable through
  SSH Drive**: the upload fails with `PERMISSION_DENIED`, which becomes a sync error. Where the
  identity is known, the capability mapping ([names and attributes](names-and-attributes.md))
  already shows such files locked.

A content change comes with a contents URL, a file emptied to nothing as an empty file, and a
change to metadata alone without one
([measured](../quirks/macos.md#content-change-comes-with-a-contents-url)). So a change without
contents is not an empty file: sent on as it stands, the upload would replace the server's file
with nothing. The extension fails one whose URL it cannot open `.serverUnreachable` before the
agent is asked, and the system offers it again, as it does a create whose URL will not open
([Reimported items](#reimported-items)). The agent refuses one that reaches it without contents
all the same, one that came with no URL at all, in the same way and before anything reaches the
server, a rename made with it included, so neither a file nor a link is replaced by an empty file.

Writing in place was rejected. It would keep the inode, owner, ACLs and hard links, but leaves a
truncated file if the connection drops mid-upload, and a partial-file window on every save.

## Case-only renames

A Finder rename that changes only case (`Makefile` to `makefile`) is an ordinary non-overwriting
`rename` on a case-sensitive server. On a case-insensitive one - a macOS server, a Samba-backed
share - OpenSSH's `link` fails with `EEXIST`, the confirming `lstat` finds a file, and the rule
above would report a collision for a legitimate rename.

So when the `lstat` confirms a destination and the two names differ only by case or by Unicode
normalisation (APFS is insensitive to both):

1. Ask SFTP `realpath` for both names.
2. If they agree, the names are one file: redo the rename with `posix-rename@openssh.com`, which is
   `rename(2)` and changes case in place.
3. Where the server lacks `posix-rename`, rename through a temporary third name.

## After the upload

The `lstat` in step 5 of [the protocol](#the-upload-protocol) is what keeps the agent's own writes
from coming back as remote changes. The agent:

- records that size and mtime as the item's `content_version` ([the index](item-index.md#versions));
- resets the row's `inode` and `mtime_ns` to null, because the rename gave the path a new inode
  that `lstat` cannot report;
- returns an item from `createItem` / `modifyItem` carrying the date the `lstat` read back. That is
  the truncated date when the `setstat` was honoured, and the server's own write time when the
  account may not set times, so the system's copy and the server's agree either way.

The next poll, sweep or helper event for the path then finds a version the index already holds,
records the fresh inode and ns-mtime, and reports nothing.

The `lstat` is not optional for a second reason: the system believes whatever version a
`modifyItem` reply carries ([measured](../quirks/macos.md#system-believes-returned-versions)). A
version the agent invents is one the next sweep will not recognise, and nothing will correct it.

### The in-flight set

Between the rename landing and that `lstat`, a helper event or a concurrent poll would see the path
with its new inode and a version the index does not hold yet, report the agent's own write as a
remote change, and make the system re-fetch the file it just wrote.

So every path with an upload in flight sits in a per-location **in-flight set**:

- the differ skips dirty paths in it;
- the coalescer holds their events;
- both are released after the post-upload row is written, when the held events find a version the
  index already holds and report nothing;
- it serialises two saves of one file in quick succession, so the second `modifyItem`'s conflict
  check runs against the first's result rather than racing it.

A [conflict copy](#conflicts) is a name of ours as well. Its path joins the set before the rename
that places it and leaves once the copy's row is written or has failed: `RemoteWriter` takes each
candidate name into the set before placing it and keeps the one it used, and
`LocationRuntime.recordConflictCopy` releases it. In between, the name is on the server with no
row, and a listing that reached it - the one a helper event asks for within a second of the
rename - would write a row of its own under a new identifier. The copy's row would then be a
second row at that path, which the index refuses (`UNIQUE constraint failed: items.path`), and the
save would fail `.cannotSynchronize`; retried before any listing had recorded the remote version,
it would make a second conflict copy of the same edit.

## Conflicts

A save conflicts when the `lstat`'s size or mtime, **or the row's `generation`**, differs from the
corresponding field of the `baseVersion` the system passed. The remote changed underneath the user.

The generation comes from the index, not the wire
([the index](item-index.md#what-the-conflict-check-compares)): a remote rewrite of equal size
within the same second is visible only through the inode or nanosecond evidence that bumped it,
and a check that read the `lstat` alone would overwrite it.

On a conflict the agent:

1. Renames the temp file, which already holds the local content, to
   `<name> (conflicted copy from <Mac name> <date>).<ext>` beside it. `<Mac name>` is this Mac's
   `LocalHostName`, since it is the Mac's content being set aside. The copy's path is in the
   [in-flight set](#the-in-flight-set) from before the rename until its row is written.
2. Returns the remote item as current.
3. Writes the new sibling's row with a working-set anchor, takes its path out of the in-flight set,
   and logs.
4. Calls `NSFileProviderManager.evictItem(identifier:)` on the item, so the next open downloads the
   remote content. The call is retried with a doubling backoff from 0.25 s and given up after seven
   attempts, logging either way.
5. Signals the working set.

This mirrors Dropbox and OneDrive and never loses data. The last two steps are what make it work:

- **Eviction:** the system takes a returned version at face value. It never re-fetches and never
  re-offers the edit ([measured](../quirks/macos.md#system-believes-returned-versions)), so
  returning the remote item alone leaves the replica holding the *local* bytes under the *remote*
  version for ever. An `evictItem` issued straight after the reply is refused
  `NSFileProviderErrorNonEvictable` (-2008) while the system finishes the modification, hence the
  retry; the first retry has always been enough
  ([measured](../quirks/macos.md#evict-after-a-modify-is-refused)).
- **Signal:** the copy is a new sibling in a folder the system has already listed, and a folder is
  enumerated once, ever ([the root set](root-set.md),
  [measured](../quirks/macos.md#enumerate-once-ever)). Without the signal its anchor is a row
  nobody asks for and Finder does not show it.

The check-then-rename is not atomic. A remote write landing in that one round trip is lost, as it
would be between any two SFTP clients.

## A name the server already holds

A create meets a taken name when something made the name on the server after the Mac last listed
the folder, or when the server holds it with an item the Mac is not shown: a link out of the share,
or a name only case or normalisation tells from another ([names and
attributes](names-and-attributes.md)). A create at a name the Mac's own item has just left is not
one of them: the system sends that item's `deleteItem` or rename first, and the create once it has
returned ([measured](../quirks/macos.md#create-follows-the-delete-of-the-same-name)).

Neither collision error settles it ([creating](#creating)), so the agent answers the create itself.
It `lstat`s the name, and `ReimportMatch` decides by the rules of a
[reimported item](#reimported-items), with no row to compare, since the Mac's item is new:

| The Mac creates | The server holds | Answer |
|---|---|---|
| a directory | a directory | the server's item, and what the Mac creates in it lands there; what the server holds in it reaches the Mac with the next cycle of change detection ([measured](../quirks/macos.md#create-collision-is-settled-by-a-rename)) |
| a file of the server's size and mtime | a file | the server's item |
| any other file | a file | a conflict copy of the Mac's bytes, then the server's item with `shouldFetchContent` |
| a link to the server link's target | a link | the server's item |
| a link to another target | a link | a conflict copy of the Mac's link, then the server's item |
| anything | another kind of item, or one the Mac is not shown | the Mac's item as a conflict copy, which is the answer |

Nothing on the server is renamed, replaced or removed, and nothing the Mac made is lost. The copy
is named and placed as a save's is ([conflicts](#conflicts)), a directory's included, and the
working set is signalled for it. A server's item the Mac has not been given gets a row and an
anchor as well, so Finder shows the two side by side.

Where the server's item is the answer, the system keeps the Mac's item under the server's
identifier and fetches the server's content in place of the Mac's. Where the copy is the answer,
the system renames the Mac's item on disk to the copy's name
([measured](../quirks/macos.md#create-collision-is-settled-by-a-rename)), and what the Mac creates
in a directory answered that way lands in the copy. The server's item cannot be the answer there:
one of another kind would have the system turn the Mac's item into it, and one the Mac is not
shown is not the Mac's to see. A hidden name the server has given up is free: the create takes it,
and the hidden row goes.

The `lstat` is not atomic with the create. A name that is free when the agent looks and taken
again before its create lands is answered `.filenameCollision`, and the system's next retry
settles it.

## Reimported items

After `reimportItems(below:)`, or once the system has lost its synchronisation state (a
restored backup, a migration), the system offers each item it holds on disk below the item,
that item included unless it is the root container, back as a `createItem` with
`NSFileProviderCreateItemMayAlreadyExist`, a parent before its children
([measured](../quirks/macos.md#reimport-offers-each-item-as-a-create)). Apple's contract for
the option:

- the extension matches the item on disk to one on the server where it can;
- a field of the returned item that differs from the disk's is written to disk;
- `shouldFetchContent` in the reply makes the system fetch the returned item's content;
- a nil item with no error removes the item from disk, a directory recursively;
- the contents URL is nil for a file that is dataless on disk. A downloaded file comes with one,
  an empty file included.

A taken name answered `.filenameCollision` would be retried for ever
([measured](../quirks/macos.md#filename-collision-retried-for-ever)), and nothing below the
directory is offered while its create fails. So the agent `lstat`s the path before anything is
written, since a dataless file has nothing to write, and `ReimportMatch` decides by the rules
of [a name the server already holds](#a-name-the-server-already-holds), with the row to compare
as well:

| On disk | On the server | Answer |
|---|---|---|
| a dataless file | nothing | no item: the system removes the placeholder |
| anything else | nothing | the ordinary create, under the identifier of a row still at the path, since a new one would fail on the unique path |
| a dataless file | another kind of item, or a name the Mac is not shown | no item: the system removes the placeholder |
| anything else | another kind of item, or a name the Mac is not shown | the disk's item as a conflict copy, which is the answer |
| a directory | a directory | the server's item |
| a dataless file | a file | the server's item |
| a file of the server's size and mtime | a file | the server's item |
| a file of the row's size and mtime | a file the server has since changed | the server's item, with `shouldFetchContent` |
| any other file | a file | a conflict copy of the disk's bytes, then the server's item with `shouldFetchContent` |
| a link to the server link's target | a link | the server's item |
| a link to another target | a link | a conflict copy of the disk's link, then the server's item |

No item is an answer for a reimported item only: the extension (`ProviderService`) fails any other
create the agent answers with nothing as `.serverUnreachable`, so the system offers it again rather
than delete it. `SystemModel` settles a create's reply as the system does (`CreatedItem`): an item
replaces the disk's, `shouldFetchContent` fetches it, and no item takes it off the disk; a model
that read no item as `.noSuchItem` would leave the placeholder in the mount with an upload error.
A contents URL the extension cannot open fails the create the same way before the agent is asked:
sent on without its bytes, a downloaded file would read as dataless and, with nothing on the
server, be removed from disk.

The server's item carries the identifier the index holds for its path, so its pin marker, its
Finder tags and its row survive the reimport, and the row is written, with an anchor, only when its
metadata version moved. Size and whole-second mtime decide, as in a save's
[conflict check](#conflicts): an unedited file on disk has the mtime the system was given.

The reimport carries no base version: the template's `itemVersion` is empty, as an ordinary
create's is ([measured](../quirks/macos.md#reimport-offers-each-item-as-a-create)). A file that
matches neither the server nor the row may be an edit the server never saw, or an older copy the
system had not replaced yet when change detection moved the row on, so the conflict copy keeps
both. It is named and placed as a save's is, and the working set is signalled for it. A file with
content and nothing on the server is created again: that brings back a file the server deleted
before a listing saw it go, where refusing it would delete what may be the only copy. A directory
with nothing on the server is created the same way, and its dataless children are then refused.

`shouldFetchContent` replaces the eviction a save's conflict copy needs: it is part of the reply,
and the system fetched the item within 20 ms of it
([measured](../quirks/macos.md#reimport-offers-each-item-as-a-create)).

An edit or a create still waiting to upload when the reimport starts is replaced by the reimport's
create, which carries the bytes on disk. While the agent fails writes, those creates wait like any
other, and `signalErrorResolved(.serverUnreachable)` sends them again ([offline](offline.md)).

## Stale temp files

`<mac8>` in `.sshdrive-upload-<mac8>-<uuid>` is the first eight hex digits of an identifier minted
once per install and kept at the top level of `config.json`, so every temp file says which Mac made
it.

| Temp file | Removed |
|---|---|
| this Mac's `<mac8>`, not in the in-flight set | as soon as the agent lists its directory, however new it is: the upload it belonged to died with a connection or an agent |
| another Mac's `<mac8>` | once it is 30 days old. Another Mac's upload may legitimately take longer than a day over a slow link, and its own agent removes the file the moment it lists the directory again. |

The ignore patterns elsewhere ([names and attributes](names-and-attributes.md),
[change detection](change-detection.md)) match `.sshdrive-upload-*` and need no change.

## Deletes

| Situation | Behaviour |
|---|---|
| non-empty directory, no recursive option | refused with `.deletionRejected` |
| non-empty directory, recursive option set | walk the directory on the server with `readdir`, depth first, re-`lstat`ing each directory before descending ([security](security.md)), then `remove` / `rmdir` |
| target already gone (`ENOENT` from `remove` or `rmdir`) | success, and the row is removed |

- **The walk cannot come from the index:** folders Finder never opened have no rows, and an
  index-driven `rmdir` would fail with `ENOTEMPTY` on the first unexplored subfolder.
- **Deleting a ghost succeeds** so that a user deleting an item the mass-deletion guard
  ([change detection](change-detection.md)) is still showing gets what they asked for, not an
  error.

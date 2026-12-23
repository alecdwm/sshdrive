import Foundation

/// The rest of `docs/quirks/macos.md`, as the model reads it: writes and conflicts,
/// eviction and content policy, attributes and names, and the launchd/LaunchServices half.
///
/// Every row here is one entry of that file, and every one of them is read by a rule in
/// `SystemModel` keyed on the same constant. Where a behaviour was measured **once** or
/// is an inference from a single trace, the measurement's `source` says so in as many
/// words and the rule that reads it carries a `confidence:` comment - the model is
/// allowed to be uncertain, but not silently.
extension QuirkTable {

    // MARK: Writes, conflicts and saves

    static let writeQuirks: [Quirk] = [
        Quirk(
            id: .fetchErrorsAreReversible,
            statement:
                "From fetchContents, .noSuchItem and .cannotSynchronize both leave the item in "
                + "place and differ only in what the reader is told (ESTALE against ETIMEDOUT).",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .filenameCollisionRetriedForEver,
            statement:
                "A .filenameCollision from createItem is retried for ever with no alert, the "
                + "caller is told it succeeded, and the pending-items enumerator stays empty.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .filenameCollisionRetrySchedule,
            statement:
                "The collision backoff was measured at 0 s, 0.04 s, 5 s, 15 s and doubling from "
                + "there.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .durations([0, 0.04, 5, 15]),
                    source:
                        "measured 2026-09-04 (one run; the model doubles the last interval past "
                        + "the fourth - confidence: measured to 15 s only)")
            ]),
        Quirk(
            id: .finderResolvesCollisionsItself,
            statement:
                "A real name collision inside Finder never reaches the provider: Finder renames "
                + "the duplicate itself (run.sh -> run copy.sh).",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .pendingEditOnAGoneItemIsReOfferedAsACreate,
            statement:
                "A pending edit on an item the provider reports deleted is not lost: it is "
                + "re-offered as a createItem of the same name, which then collides for ever.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .queuedWriteRetrySchedule,
            statement:
                "A queued write is re-offered for ever on a doubling backoff with no ceiling in "
                + "sight: 5.50, 10.56, 20.30, 43.03, 79.36, 153.23, 331.30 s and still climbing.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions,
                    value: .durations([5.50, 10.56, 20.30, 43.03, 79.36, 153.23, 331.30]),
                    source:
                        "measured 2026-09-04 (ten minutes of one outage; the model "
                        + "doubles past the seventh - confidence: no ceiling was reached)")
            ]),
        Quirk(
            id: .noFetchRetry,
            statement:
                "The system never re-issues a failed fetchContents. One call, one error, and "
                + "nothing after it; a second read produces a second call.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .atomicSaveKeepsTheIdentifier,
            statement:
                "An atomic save arrives as one modifyItem on the original item (0x289 and 0xc1), "
                + "with no createItem and no deleteItem.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .renameIsOneModifyItem,
            statement: "A Finder rename is one modifyItem with changedFields = 0x2 (.filename).",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(0x2),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .chmodIsFileSystemFlags,
            statement:
                "chmod inside the mount arrives as modifyItem with changedFields = 0x100; a "
                + "chmod +x on an already-755 file produces no call at all.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(0x100),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .walkIsServedFromTheReplica,
            statement:
                "A readdir/lstat walk of the mount is answered from the system's replica and "
                + "reaches the extension not at all.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .disconnectWorksFromTheExtension,
            statement:
                "disconnect(reason:options:) works from inside the extension: the domain goes "
                + "disconnected, permanently without .temporary, the replica listing and a "
                + "queued write survive, and re-launching the app lifts it.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .reimportOffersEachItemAsACreate,
            statement:
                "reimportItems(below:) offers the item and everything below it on disk as "
                + "createItems with mayAlreadyExist, a parent before its children; the reply "
                + "settles each one, the returned item replacing the disk's and no item with no "
                + "error removing it from disk; then the root, the item and the directories "
                + "below it are listed again.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source:
                        "measured on macOS 27.2, 2026-12-09, the reply with no item on a "
                        + "dataless file alone (confidence: neither 26.4 nor 26.6 "
                        + "was measured, and the model carries the 27.2 reading on both)")
            ]),
        Quirk(
            id: .shouldFetchContentFetchDelay,
            statement:
                "With shouldFetchContent in a create's reply the system fetched the item within "
                + "20 ms.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(0.02),
                    source:
                        "measured on macOS 27.2, 2026-12-09 (confidence: neither 26.4 nor 26.6 "
                        + "was measured)")
            ]),
    ]

    // MARK: Eviction, content policy and pinning

    static let evictionQuirks: [Quirk] = [
        Quirk(
            id: .evictIsRecursive,
            statement:
                "evictItem evicts a directory recursively and works on .rootContainer: 11 "
                + "materialized items to 0 from one call.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .evictAfterAModifyIsRefused,
            statement:
                "An evictItem issued straight after a modifyItem reply is refused -2008; the "
                + "same call seconds later succeeds and the first retry has always been enough.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source:
                        "measured 2026-09-04 (the window itself was never measured - "
                        + "confidence: the model refuses exactly the first call after a reply, "
                        + "which is what was seen)")
            ]),
        Quirk(
            id: .nonEvictableSaysNothingAboutWhy,
            statement:
                "-2008 is returned for both a pending upload and a kept item, so the eviction "
                + "loop cannot tell a pin from a pending write by error code.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .aLinkIsNeverEvicted,
            statement:
                "A symbolic link stays in the materialized set and evictItem on it is refused "
                + "-2008.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source:
                        "measured on macOS 27.3, 2026-12-23 (confidence: neither 26.4 nor 26.6 "
                        + "was measured, and the model carries the 27.3 reading on both)")
            ]),
        Quirk(
            id: .parentOfAPendingItemFailsOpaquely,
            statement:
                "Evicting the parent directory of a pending item fails as NSCocoaErrorDomain "
                + "4101 with an underlying contentVersionMismatch, not -2006.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(4101),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .evictionMovesAtime,
            statement: "An eviction moves atime, so a TTL loop must read atime before it evicts.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .atimeIsAdvancedDeferred,
            statement:
                "Something in the system advances a materialized file's atime minutes after the "
                + "fetch, with no read of ours near it: a file fetched 280 s earlier had an "
                + "atime 23 s old.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(257),
                    source:
                        "measured 2026-09-05 (one file, one reading - confidence: "
                        + "the model schedules a single advance 257 s after the fetch, which is "
                        + "the one gap measured)")
            ]),
        Quirk(
            id: .atimeFollowsRelatime,
            statement:
                "atime follows the relatime rule on APFS and the write is deferred: a stat right "
                + "after materialization still shows the old value.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04 and 2026-09-05")
            ]),
        Quirk(
            id: .policyRefusesNotTheCapability,
            statement:
                "The item's effective contentPolicy, inherited from an eager ancestor, is what "
                + "refuses an eviction - not allowsEvicting.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .systemPutsAllowsEvictingBack,
            statement:
                "The system puts allowsEvicting back: the capability we serve is ignored and the "
                + "bit reported follows isDownloaded.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .inheritedIsTheNeutralPolicy,
            statement:
                "contentPolicy = .inherited is the neutral value: an item served it forces "
                + "nothing and a freshly added domain fetches 0 items indefinitely.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .explicitLazyBeatsAnEagerAncestor,
            statement:
                "An explicit .downloadLazily on a child overrides an eager ancestor: only the "
                + "direct sibling was fetched and the excluded subtree stayed dataless.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .eagerPullsNeverEnumeratedSubfolders,
            statement:
                "An eager policy downloads a whole subtree including subfolders nothing has ever "
                + "listed: a folder with no index row at all was asked for and its eight files "
                + "came down in the same pass.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .ancestorsAreNotIngestedFromTheWorkingSet,
            statement:
                "Ancestors reported through the working set are not ingested; a lookup of the "
                + "path in the replica (getUserVisibleURL plus one lstat) is what starts it.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04 (reproduced three times)")
            ]),
        Quirk(
            id: .eagerOnTheRootDownloadsEverything,
            statement:
                "An eager policy on .rootContainer downloads the whole location - 20 items, "
                + "directories included. The root is not a special case.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .concurrentFetchCeiling,
            statement:
                "The system holds at most six fetchContents calls open at once for an eager "
                + "subtree: strict batches of six, never seven, over 38 transfers.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(6),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .foregroundOpensAreAllAdmitted,
            statement:
                "Eight files opened at once from a shell arrive as eight simultaneous foreground "
                + "fetchContents calls, so the six-fetch ceiling bounds an eager subtree only.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(8),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .rootEvictFailsWholeWhileAnythingIsKept,
            statement:
                "evictItem on the root container fails as a whole while anything under it is "
                + "kept: the call meets a kept child and returns an error rather than evicting "
                + "the rest.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-05")
            ]),
        Quirk(
            id: .unpinSettleWindow,
            statement:
                "For 5-10 s after an unpin the system has not re-read the rows whose policy "
                + "changed and an eviction fails as NSCocoaErrorDomain \"The file couldn't be "
                + "opened\", naming no reason.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(10),
                    source:
                        "measured 2026-09-05 (for a single file - confidence: the "
                        + "model takes the upper bound)")
            ]),
        Quirk(
            id: .unpinSettleWindowForTheRoot,
            statement:
                "The root container did not become evictable within a minute of the same unpin.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(60),
                    source:
                        "measured 2026-09-05 (one observation, bounded below only - confidence: "
                        + "the model refuses the root for the whole minute measured)")
            ]),
    ]

    // MARK: Attributes, tags, names and the menu

    static let attributeQuirks: [Quirk] = [
        Quirk(
            id: .tagsArriveAsTagData,
            statement:
                "Finder tags arrive as the item's tagData and nothing else: one modifyItem with "
                + "changedFields = 0x10 and an empty extendedAttributes dictionary.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(0x10),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .tagsAreWipedOnReDownload,
            statement:
                "Tags are wiped on the next re-download unless the item returns them; ordinary "
                + "xattrs survive.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .aFrozenMetadataVersionStillEndsTheModify,
            statement:
                "A tagData modifyItem answered with the metadata version the item already had is "
                + "still asked only once: the xattr hash is not what stops a retry loop, because "
                + "there is no retry loop. The hash moves a version only for an agent-side change.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04, debug fault --frozen-metadata on")
            ]),
        Quirk(
            id: .onlySyncableXattrsReachTheExtension,
            statement:
                "The system decides which xattrs the extension is told about: only the name "
                + "carrying XATTR_FLAG_SYNCABLE (the #S suffix) arrived; ordinary names, "
                + "com.apple.metadata:_kMDItemUserTags and com.apple.FinderInfo never do.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .text("#S"),
                    source:
                        "measured 2026-09-04 (a name ending in #S arrived; one without the "
                        + "suffix did not)")
            ]),
        Quirk(
            id: .xattrsSurviveAnEviction,
            statement:
                "Extended attributes survive an eviction: the system sets them on dataless files "
                + "and preserves them, treating them as metadata rather than content.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .dsStoreNeverReachesTheExtension,
            statement:
                "A .DS_Store written into the mount never reaches the extension: no createItem, "
                + "no modifyItem, no row. The system keeps it in the replica and asks nobody to "
                + "upload it.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .displayNameIsTheBareNickname,
            statement:
                "displayName is the bare nickname: the mount directory is SSHDrive-<displayName> "
                + "and Finder's label is SSH Drive - <displayName>, so a nickname that repeats "
                + "the app name stutters.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .addDomainRenamesInPlace,
            statement:
                "add(domain) with an identifier the system already holds and a new displayName "
                + "renames the domain in place: the mount directory is renamed, the materialized "
                + "set and the pending upload are unchanged and nothing is re-fetched.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-05")
            ]),
        Quirk(
            id: .addDomainMayReport4099AfterLanding,
            statement:
                "add(domain) can report NSCocoaErrorDomain 4099 after the call has landed.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(4099),
                    source: "measured 2026-09-05")
            ]),
        Quirk(
            id: .finderEntriesFollowIsDownloaded,
            statement:
                "Finder's own File Provider entries are exactly two - Download Now when the item "
                + "is dataless, Remove Download when it is materialized - chosen by isDownloaded "
                + "and nothing else, and Remove Download is still offered on a kept item.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04 (screenshots)")
            ]),
        Quirk(
            id: .customActionsAreTopLevelOneOfAPair,
            statement:
                "Our custom actions are drawn at the very bottom of the contextual menu at the "
                + "top level, exactly one of a pair at a time, and on the window background "
                + "(evaluated against the folder being shown) but never on the sidebar row.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04 (screenshots)")
            ]),
        Quirk(
            id: .activationRuleBindsFileproviderItems,
            statement:
                "A custom action's activation rule binds fileproviderItems, lower-case p, as a "
                + "key path; fileProviderItems and $fileproviderItems each drop the entry "
                + "silently with nothing in any log.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .text("fileproviderItems"),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .decorationKeysAreTheBareFour,
            statement:
                "A decoration's Info.plist keys are the bare Identifier, BadgeImageType, Label "
                + "and Category, and BadgeImageType is a UTI conforming to "
                + "com.apple.icon-decoration.badge.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-05")
            ]),
        Quirk(
            id: .systemMakesRealSymlinksUnderCloudStorage,
            statement:
                "The system creates a real symlink under CloudStorage for an item served as one "
                + "(lrwx------, readlink returns the row's target), Finder gives it Kind \"Alias\" "
                + "and an arrow badge, and ln -s reaches createItem with the target intact.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .aDanglingSymlinkPresentsIdentically,
            statement:
                "A dangling symlink presents identically to a live one: same badge, same Kind, "
                + "size = the target string's length, no broken-link marker.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .aRefusedCreateSurfacesAsUploadingError,
            statement:
                "A refused ln -s is not a message the user sees: ln -s exits 0, the system keeps "
                + "the item locally, and the refusal comes back as its uploadingError (-2005).",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(-2005),
                    source: "measured 2026-09-04")
            ]),
    ]

    // MARK: The trash, launchd and LaunchServices

    static let lifecycleQuirks: [Quirk] = [
        Quirk(
            id: .supportsSyncingTrashDefaultsYes,
            statement:
                "NSFileProviderDomain.supportsSyncingTrash defaults to YES; not setting "
                + "allowsTrashing on items does not stop the system giving the domain a trash.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .systemCreatesTheTrashNode,
            statement:
                "The system creates the trash node itself at add(domain) time, as a system-owned "
                + "item, and then asks the extension for its children.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .noSuchItemOnTheTrashLoopsForEver,
            statement:
                "Answering enumerator(for: .trashContainer) with .noSuchItem makes the system "
                + "delete the trash from disk, fail, re-materialize it and ask again about once "
                + "a second, for ever; ls -la of the mount then never returns.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(1),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .featureUnsupportedRetiresTheTrash,
            statement:
                "Answering NSCocoaErrorDomain / NSFeatureUnsupportedError makes the system "
                + "throttle, give up after two attempts and remove .Trash from the mount.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(2),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .quarantineBlocksPluginRegistration,
            statement:
                "LaunchServices registers no plugin of a quarantined bundle that no person has "
                + "launched: pluginkit -m prints nothing and fileproviderd answers FP -2001 / "
                + "-2014. xattr -dr then open -g is durable.",
            measurements: [
                QuirkMeasurement(
                    versions: [.v26_6], value: .bool(true),
                    source:
                        "measured 2026-09-05. A quarantined fresh-user install on "
                        + "26.4 had passed, so the 26.4 column is deliberately the other value - "
                        + "confidence: which half of that difference matters is not claimed"),
                QuirkMeasurement(
                    versions: [.v26_4], value: .bool(false),
                    source: "measured 2026-09-05: the 26.4 fresh-user install passed"),
            ]),
        Quirk(
            id: .registerDoesNotRepairAReplacedBundle,
            statement:
                "SMAppService.register() does not repair a registration whose bundle was deleted "
                + "and replaced: it keeps returning success while every spawn fails and retries "
                + "on a 10 s throttle for ever. Only unregister() followed by a launch clears it.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .unregisterReturnsBeforeLaunchdDrops,
            statement:
                "SMAppService.unregister() returns before launchd has dropped the job; a "
                + "register() inside that window leaves the job carrying the previous bundle's "
                + "launch constraint, dying on a 10 s retry for ever, with the mach service "
                + "accepting connections and answering nothing.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(10),
                    source:
                        "measured 2026-09-05 (five seconds between the commands "
                        + "worked first time - confidence: the window itself was never measured, "
                        + "only bracketed)")
            ]),
    ]
}

extension QuirkID {
    // Writes, conflicts and saves

    /// From `fetchContents`, `.noSuchItem` and `.cannotSynchronize` both leave the
    /// item in place.
    public static let fetchErrorsAreReversible: QuirkID = "fetch-errors-are-reversible"
    /// A `.filenameCollision` from `createItem` is retried for ever with no alert.
    public static let filenameCollisionRetriedForEver: QuirkID =
        "filename-collision-retried-for-ever"
    /// The intervals between those retries: 0 s, 0.04 s, 5 s, 15 s, then doubling.
    public static let filenameCollisionRetrySchedule: QuirkID =
        "filename-collision-retried-for-ever.schedule"
    /// Finder renames a duplicate itself; a name collision made in Finder never
    /// reaches us.
    public static let finderResolvesCollisionsItself: QuirkID = "finder-resolves-collisions-itself"
    /// A queued write is re-offered for ever on a doubling backoff with no ceiling.
    public static let queuedWriteRetrySchedule: QuirkID = "queued-write-retry-schedule"
    /// A failed `fetchContents` is never re-issued.
    public static let noFetchRetry: QuirkID = "no-fetch-retry"
    /// A `readdir`/`lstat` walk of the mount is answered from the replica alone.
    public static let walkIsServedFromTheReplica: QuirkID = "walk-is-served-from-the-replica"
    /// `disconnect(reason:options:)` works from inside the extension, and a relaunch
    /// lifts it.
    public static let disconnectWorksFromTheExtension: QuirkID =
        "disconnect-works-from-the-extension"
    /// A `chmod` in the mount is one `modifyItem` of `.fileSystemFlags` (`0x100`).
    public static let chmodIsFileSystemFlags: QuirkID = "chmod-is-file-system-flags"
    /// A Finder rename is one `modifyItem` of `.filename` (`0x2`).
    public static let renameIsOneModifyItem: QuirkID = "rename-is-one-modify-item"
    /// An atomic save is one `modifyItem` on the original item, which keeps
    /// its identifier.
    public static let atomicSaveKeepsTheIdentifier: QuirkID = "atomic-save-keeps-the-identifier"
    /// A pending edit on an item reported deleted comes back as a `createItem`.
    public static let pendingEditOnAGoneItemIsReOfferedAsACreate: QuirkID =
        "pending-edit-on-a-gone-item-is-re-offered-as-a-create"
    /// `reimportItems(below:)` offers everything on disk below the item as creates.
    public static let reimportOffersEachItemAsACreate: QuirkID =
        "reimport-offers-each-item-as-a-create"
    /// How soon a create's reply with `shouldFetchContent` is fetched: within 20 ms.
    public static let shouldFetchContentFetchDelay: QuirkID =
        "reimport-offers-each-item-as-a-create.fetch"

    // Eviction, content policy and pinning

    /// An `evictItem` straight after a `modifyItem` reply is refused `-2008`.
    public static let evictAfterAModifyIsRefused: QuirkID = "evict-after-a-modify-is-refused"
    /// `-2008` answers both a pending upload and a kept item.
    public static let nonEvictableSaysNothingAboutWhy: QuirkID =
        "non-evictable-says-nothing-about-why"
    /// A symbolic link stays in the materialized set and refuses its eviction `-2008`.
    public static let aLinkIsNeverEvicted: QuirkID = "a-link-is-never-evicted"
    /// Evicting the parent of a pending item fails as `NSCocoaErrorDomain` 4101.
    public static let parentOfAPendingItemFailsOpaquely: QuirkID =
        "parent-of-a-pending-item-fails-opaquely"
    /// `evictItem` evicts a directory recursively, the root container included.
    public static let evictIsRecursive: QuirkID = "evict-is-recursive"
    /// An eviction moves atime.
    public static let evictionMovesAtime: QuirkID = "eviction-moves-atime"
    /// Something in the system advances a materialized file's atime minutes after
    /// the fetch.
    public static let atimeIsAdvancedDeferred: QuirkID = "atime-is-advanced-deferred"
    /// atime follows the `relatime` rule on APFS, and its write is deferred.
    public static let atimeFollowsRelatime: QuirkID = "atime-follows-relatime"
    /// An eager `contentPolicy`, inherited or not, refuses an eviction;
    /// `allowsEvicting` does not.
    public static let policyRefusesNotTheCapability: QuirkID = "policy-refuses-not-the-capability"
    /// The system reports `allowsEvicting` from `isDownloaded`, whatever capability
    /// we serve.
    public static let systemPutsAllowsEvictingBack: QuirkID = "system-puts-allows-evicting-back"
    /// `contentPolicy = .inherited` forces nothing.
    public static let inheritedIsTheNeutralPolicy: QuirkID = "inherited-is-the-neutral-policy"
    /// An explicit `.downloadLazily` on a child overrides an eager ancestor.
    public static let explicitLazyBeatsAnEagerAncestor: QuirkID =
        "explicit-lazy-beats-an-eager-ancestor"
    /// An eager policy downloads subfolders nothing has ever listed.
    public static let eagerPullsNeverEnumeratedSubfolders: QuirkID =
        "eager-pulls-never-enumerated-subfolders"
    /// Ancestors reported through the working set are not ingested without a lookup
    /// of the path.
    public static let ancestorsAreNotIngestedFromTheWorkingSet: QuirkID =
        "ancestors-are-not-ingested-from-the-working-set"
    /// An eager policy on the root container downloads the whole location.
    public static let eagerOnTheRootDownloadsEverything: QuirkID =
        "eager-on-the-root-downloads-everything"
    /// At most six `fetchContents` calls are open at once for an eager subtree.
    public static let concurrentFetchCeiling: QuirkID = "concurrent-fetch-ceiling"
    /// Files opened at once from a shell all arrive at once, past the
    /// six-fetch ceiling.
    public static let foregroundOpensAreAllAdmitted: QuirkID = "foreground-opens-are-all-admitted"
    /// `evictItem` on the root container fails as a whole while anything under it
    /// is kept.
    public static let rootEvictFailsWholeWhileAnythingIsKept: QuirkID =
        "root-evict-fails-whole-while-anything-is-kept"
    /// How long after an unpin a file's eviction still fails: 5-10 s, modelled as
    /// 10 s.
    public static let unpinSettleWindow: QuirkID = "unpin-settle-window"
    /// How long after an unpin the root container's eviction still fails: over
    /// a minute.
    public static let unpinSettleWindowForTheRoot: QuirkID = "unpin-settle-window.root"

    // Attributes, tags, names and the menu

    /// Finder tags arrive as the item's `tagData`, never as an xattr.
    public static let tagsArriveAsTagData: QuirkID = "tags-arrive-as-tag-data"
    /// Tags are wiped on the next re-download unless the item returns them.
    public static let tagsAreWipedOnReDownload: QuirkID = "tags-are-wiped-on-re-download"
    /// Only xattrs carrying `XATTR_FLAG_SYNCABLE` reach the extension.
    public static let onlySyncableXattrsReachTheExtension: QuirkID =
        "only-syncable-xattrs-reach-the-extension"
    /// Extended attributes survive an eviction.
    public static let xattrsSurviveAnEviction: QuirkID = "xattrs-survive-an-eviction"
    /// A `.DS_Store` written into the mount never reaches the extension.
    public static let dsStoreNeverReachesTheExtension: QuirkID =
        "ds-store-never-reaches-the-extension"
    /// The system prepends the app name to the domain's `displayName` itself.
    public static let displayNameIsTheBareNickname: QuirkID = "display-name-is-the-bare-nickname"
    /// `add(domain)` with a known identifier and a new `displayName` renames it
    /// in place.
    public static let addDomainRenamesInPlace: QuirkID = "add-domain-renames-in-place"
    /// `add(domain)` can report `NSCocoaErrorDomain` 4099 after the call has landed.
    public static let addDomainMayReport4099AfterLanding: QuirkID =
        "add-domain-may-report-4099-after-landing"
    /// Finder's two entries, Download Now and Remove Download, follow
    /// `isDownloaded` alone.
    public static let finderEntriesFollowIsDownloaded: QuirkID =
        "finder-entries-follow-is-downloaded"
    /// Our custom actions sit at the bottom of the menu, one of the pair, never on
    /// the sidebar.
    public static let customActionsAreTopLevelOneOfAPair: QuirkID =
        "custom-actions-are-top-level-one-of-a-pair"
    /// An activation rule binds `fileproviderItems` as a key path, or the entry
    /// is dropped.
    public static let activationRuleBindsFileproviderItems: QuirkID =
        "activation-rule-binds-fileprovider-items"
    /// Decoration Info.plist keys are bare: `Identifier`, `BadgeImageType`,
    /// `Label`, `Category`.
    public static let decorationKeysAreTheBareFour: QuirkID = "decoration-keys-are-the-bare-four"
    /// An item served as a symlink is a real symlink in the mount, drawn as an alias.
    public static let systemMakesRealSymlinksUnderCloudStorage: QuirkID =
        "system-makes-real-symlinks-under-cloud-storage"
    /// A dangling symlink is drawn exactly as a live one.
    public static let aDanglingSymlinkPresentsIdentically: QuirkID =
        "a-dangling-symlink-presents-identically"
    /// A refused `ln -s` exits 0 and comes back as the item's `uploadingError`.
    public static let aRefusedCreateSurfacesAsUploadingError: QuirkID =
        "a-refused-create-surfaces-as-uploading-error"
    /// A tag change answered with an unchanged metadata version is not offered again.
    public static let aFrozenMetadataVersionStillEndsTheModify: QuirkID =
        "a-frozen-metadata-version-still-ends-the-modify"

    // The trash, launchd and LaunchServices

    /// `supportsSyncingTrash` defaults to YES, so every domain gets a trash.
    public static let supportsSyncingTrashDefaultsYes: QuirkID =
        "supports-syncing-trash-defaults-yes"
    /// `.noSuchItem` for the trash container loops once a second, for ever.
    public static let noSuchItemOnTheTrashLoopsForEver: QuirkID =
        "no-such-item-on-the-trash-loops-for-ever"
    /// `NSFeatureUnsupportedError` for the trash makes the system give up after
    /// two attempts.
    public static let featureUnsupportedRetiresTheTrash: QuirkID =
        "feature-unsupported-retires-the-trash"
    /// No plugin of a quarantined bundle nobody has launched is registered.
    public static let quarantineBlocksPluginRegistration: QuirkID =
        "quarantine-blocks-plugin-registration"
    /// `register()` does not repair a registration whose bundle was replaced.
    public static let registerDoesNotRepairAReplacedBundle: QuirkID =
        "register-does-not-repair-a-replaced-bundle"
    /// `unregister()` returns before launchd has dropped the job.
    public static let unregisterReturnsBeforeLaunchdDrops: QuirkID =
        "unregister-returns-before-launchd-drops"
    /// The system creates the trash node itself at `add(domain)` time.
    public static let systemCreatesTheTrashNode: QuirkID = "system-creates-the-trash-node"
}

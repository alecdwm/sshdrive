import Foundation
import XCTest
@testable import AgentCore

/// The root-set rules (docs/design/root-set.md), rule by rule. The orders are arguments,
/// so the rotation and the cap are exact and nothing sleeps.
final class RootSetTests: XCTestCase {

    private func path(_ text: String) -> Data { Data(text.utf8) }

    private func entry(_ text: String, _ reasons: Set<RootReason>,
                       seenOrder: Int64 = 0, listedOrder: Int64 = 0) -> RootSet.Entry {
        RootSet.Entry(
            path: path(text), reasons: reasons, seenOrder: seenOrder, listedOrder: listedOrder)
    }

    // MARK: The tier 0 rotation

    func testACycleTakesAtMostSixtyFourMaterializedOnlyRoots() {
        let entries = (0..<200).map { entry("m/\($0)", [.materialized], listedOrder: Int64($0)) }
        let set = RootSet(entries: entries)
        let cycle = set.tier0Cycle()
        XCTAssertEqual(cycle.count, RootSet.materializedPerCycle)
        // Round-robin "in order of least recent listing": the sixty-four oldest.
        XCTAssertEqual(cycle, (0..<64).map { path("m/\($0)") })
    }

    func testTheRotationPicksTheLeastRecentlyListedAndNotTheOrderOfTheTable() {
        let set = RootSet(entries: [
            entry("a", [.materialized], listedOrder: 300),
            entry("b", [.materialized], listedOrder: 100),
            entry("c", [.materialized], listedOrder: 200),
        ])
        XCTAssertEqual(set.tier0Cycle(perCycle: 2), [path("b"), path("c")])
    }

    func testViewedAndPinnedRootsAreAlwaysInTheCycle() {
        var entries = (0..<100).map { entry("m/\($0)", [.materialized], listedOrder: Int64($0)) }
        entries.append(entry("Photos", [.pinned]))
        entries.append(entry("Docs", [.viewed], seenOrder: 5))
        // A directory that holds cached files *and* has been enumerated is not rotated:
        // it is in every cycle for its `viewed` reason and takes no rotation slot.
        entries.append(entry("Both", [.materialized, .viewed], seenOrder: 5))
        let set = RootSet(entries: entries)
        let cycle = set.tier0Cycle(perCycle: 4)
        XCTAssertEqual(Array(cycle.prefix(3)), [path("Photos"), path("Docs"), path("Both")])
        XCTAssertEqual(cycle.count, 3 + 4)
        XCTAssertTrue(cycle.contains(path("m/0")))
        XCTAssertFalse(cycle.contains(path("m/50")))
    }

    func testAFullSweepSuspendsTheRotationForThatOneCycle() {
        let entries = (0..<200).map { entry("m/\($0)", [.materialized], listedOrder: Int64($0)) }
        let set = RootSet(entries: entries)
        // A full sweep does a tier 0 readdir of every root, with the rotation suspended
        // for that one cycle (docs/design/change-detection.md).
        XCTAssertEqual(set.tier0Cycle(fullSweep: true).count, 200)
        XCTAssertEqual(set.tier0Cycle(fullSweep: false).count, 64)
    }

    func testRotationPeriodIsCeilingOfMOverSixtyFour() {
        func period(_ count: Int) -> Int {
            RootSet(entries: (0..<count).map { entry("m/\($0)", [.materialized]) }).rotationPeriod()
        }
        XCTAssertEqual(period(0), 0)
        XCTAssertEqual(period(1), 1)
        XCTAssertEqual(period(64), 1)
        XCTAssertEqual(period(65), 2)
        XCTAssertEqual(period(128), 2)
        XCTAssertEqual(period(129), 3)
        // Only materialized-only roots rotate, so a viewed one does not lengthen it.
        let mixed = RootSet(entries: (0..<64).map { entry("m/\($0)", [.materialized]) }
            + [entry("v", [.viewed])])
        XCTAssertEqual(mixed.rotationPeriod(), 1)
    }

    // MARK: The 256-entry viewed cap

    func testTheViewedCapEvictsTheLeastRecentlyEnumerated() {
        // 260 enumerated directories, `seenOrder` ascending with the index.
        let entries = (0..<260).map { entry("v/\($0)", [.viewed], seenOrder: Int64($0)) }
        let set = RootSet(entries: entries)
        let evicted = set.viewedEvictions()
        XCTAssertEqual(evicted.count, 4)
        // Least recently enumerated first.
        XCTAssertEqual(evicted, (0..<4).map { path("v/\($0)") })
    }

    func testTheViewedCapEvictsNothingUnderIt() {
        let entries = (0..<RootSet.viewedCap).map { entry("v/\($0)", [.viewed], seenOrder: Int64($0)) }
        XCTAssertEqual(RootSet(entries: entries).viewedEvictions(), [])
    }

    func testOnlyTheViewedReasonIsCounted() {
        // A thousand materialized roots do not push a single viewed one out: the viewed
        // set is capped (docs/design/root-set.md), and the materialized reason is not,
        // since dropping a directory from it would leave cached files in it unwatched.
        let entries = (0..<1000).map { entry("m/\($0)", [.materialized]) } + [entry("v", [.viewed])]
        XCTAssertEqual(RootSet(entries: entries).viewedEvictions(cap: 4), [])
    }

    // MARK: Pin roots

    func testADirectoryUnderAPinRootIsExcludedFromViewedAndMaterialized() {
        let set = RootSet(entries: [entry("Photos", [.pinned])])
        // A directory under a recursive pin root is never added to the root set, since
        // the pin's recursive watch already covers it (docs/design/root-set.md), and the
        // same for materialized.
        XCTAssertTrue(set.isUnderPinRoot(path("Photos/2024")))
        XCTAssertTrue(set.isUnderPinRoot(path("Photos/2024/June")))
        // The pin root itself is in the set on its own account, not under itself.
        XCTAssertFalse(set.isUnderPinRoot(path("Photos")))
        // The separator test: a sibling that shares a prefix is not under it.
        XCTAssertFalse(set.isUnderPinRoot(path("Photos2")))
        XCTAssertFalse(set.isUnderPinRoot(path("Photos2/2024")))
        XCTAssertFalse(set.isUnderPinRoot(path("Docs")))
    }

    /// What a listing error is kept for: a directory a change can still get listed. That
    /// is an entry of any reason, a directory a pin's recursive watch covers, and one
    /// directly in a shallow root, whose watch sees its entry; not one the pin's walk
    /// prunes, nor one deeper in a shallow root.
    func testTheSetWatchesItsRootsWhatAPinCoversAndWhatSitsInAShallowRoot() {
        let set = RootSet(
            entries: [
                entry("Photos", [.pinned]), entry("Docs", [.viewed]),
                entry("Photos/raw/kept", [.viewed]),
            ],
            exclusions: [path("Photos/raw")])
        XCTAssertTrue(set.watches(path("Photos")))
        XCTAssertTrue(set.watches(path("Photos/2024/June")))
        XCTAssertTrue(set.watches(path("Docs")))
        XCTAssertTrue(set.watches(path("Docs/drafts")), "directly in a shallow root")
        XCTAssertFalse(set.watches(path("Docs/drafts/old")), "two levels below one")
        XCTAssertTrue(set.watches(path("Photos/raw/kept")))
        XCTAssertTrue(
            set.watches(path("Photos/raw/kept/2019")),
            "directly in a shallow root inside an excluded subtree")
        XCTAssertFalse(set.watches(path("Photos/raw")), "pruned by the pin's walk")
        XCTAssertFalse(set.watches(path("Photos/raw/other")))
        XCTAssertFalse(set.watches(path("Music")), "the location root is no entry here")
        XCTAssertFalse(set.watches(Data()))
    }

    func testTheLocationRootAsAPinRootContainsEverythingButItself() {
        let set = RootSet(entries: [entry("", [.pinned])])
        XCTAssertTrue(set.isUnderPinRoot(path("anything")))
        XCTAssertTrue(set.isUnderPinRoot(path("a/b/c")))
        XCTAssertFalse(set.isUnderPinRoot(Data()))
    }

    func testContainmentIsByteWiseAndSurvivesANameThatIsNotUTF8() {
        // 0xFF is not valid UTF-8, and neither is 0xFE. Decoded lossily both become U+FFFD
        // and the two directories would compare equal, so a String comparison here would
        // put one directory's children under the other's pin.
        let pin = Data([0x70, 0xFF])
        let child = Data([0x70, 0xFF, 0x2F, 0x78])
        let other = Data([0x70, 0xFE, 0x2F, 0x78])
        let set = RootSet(entries: [RootSet.Entry(path: pin, reasons: [.pinned])])
        XCTAssertTrue(set.isUnderPinRoot(child))
        XCTAssertFalse(set.isUnderPinRoot(other))
        XCTAssertEqual(String(decoding: Data([0x70, 0xFF]), as: UTF8.self),
                       String(decoding: Data([0x70, 0xFE]), as: UTF8.self))
    }

    func testContainmentOnASliceThatDoesNotStartAtZero() {
        // Data slices keep their parent's indices, so a comparison written with integer
        // subscripts would read the wrong bytes here.
        let backing = Data("xxxxPhotos/2024".utf8)
        let sliced = backing.dropFirst(4)
        XCTAssertTrue(RootSet.isStrictlyUnder(sliced, root: path("Photos")))
        XCTAssertFalse(RootSet.isStrictlyUnder(sliced, root: path("Docs")))
    }

    // MARK: Tier 1

    func testSweepRootsSplitsShallowFromRecursive() {
        let set = RootSet(entries: [
            entry("Docs", [.viewed]),
            entry("Cache", [.materialized]),
            entry("Photos", [.pinned]),
            entry("Mixed", [.materialized, .viewed]),
            entry("Pinned2", [.pinned, .materialized]),
        ])
        let roots = set.sweepRoots()
        // Shallow roots take -maxdepth 1; the pin roots are the recursive ones.
        XCTAssertEqual(roots.shallow, [path("Docs"), path("Cache"), path("Mixed")])
        XCTAssertEqual(roots.recursive, [path("Photos"), path("Pinned2")])
    }

    /// A pin root (docs/design/root-set.md) is never rotated and is never dropped from a
    /// cycle, however long ago it was listed, and it takes none of the sixty-four rotation
    /// slots from the directories that do rotate. The orders are arguments, so "however
    /// long ago" is exact.
    func testAPinRootIsSweptEveryCycleAndTakesNoRotationSlot() {
        var entries = (0..<200).map { entry("m/\($0)", [.materialized], listedOrder: 1_000 + Int64($0)) }
        // Listed longer ago than anything else in the set, and holding cached files too.
        entries.append(entry("Photos", [.pinned, .materialized], listedOrder: 0))
        let set = RootSet(entries: entries)
        let cycle = set.tier0Cycle()
        XCTAssertTrue(cycle.contains(path("Photos")))
        // 64 rotating roots plus the pin root: the pin does not eat a slot.
        XCTAssertEqual(cycle.count, RootSet.materializedPerCycle + 1)
        XCTAssertEqual(set.rotationPeriod(), 200 / RootSet.materializedPerCycle + 1)
        // And it is still there on the next cycle, whatever the rotation did.
        XCTAssertTrue(set.tier0Cycle().contains(path("Photos")))
    }

    func testAShallowRootUnderAPinRootIsNotSentTwice() {
        // The pin-root exclusion (docs/design/root-set.md) should have kept it out of
        // the set at all; if it slipped in, the recursive find already walks it.
        let set = RootSet(entries: [
            entry("Photos", [.pinned]),
            entry("Photos/2024", [.materialized]),
            entry("Docs", [.materialized]),
        ])
        let roots = set.sweepRoots()
        XCTAssertEqual(roots.shallow, [path("Docs")])
        XCTAssertEqual(roots.recursive, [path("Photos")])
    }

    // MARK: Pins, read from the markers

    private func markers(_ pairs: [(String, PinPolicy.Marker)]) -> PinMarkerSet {
        PinMarkerSet(markers: Dictionary(uniqueKeysWithValues: pairs.map { (path($0.0), $0.1) }))
    }

    /// A pinned file is never a root: `readdir`, `find -maxdepth 1` and the helper's
    /// watches are all things done to a directory. It is watched through its parent,
    /// which is a shallow root listed every cycle (docs/design/root-set.md).
    func testAPinnedFileIsWatchedThroughItsParentAndNeverAsARoot() {
        let set = RootSet(
            stored: [], markers: markers([("Docs/report.pdf", .pinned)]), directoryPins: [])

        XCTAssertEqual(set.entries.map(\.path), [path("Docs")])
        XCTAssertEqual(set.entries.first?.reasons, [.holdsPin])

        let roots = set.sweepRoots()
        XCTAssertEqual(roots.shallow, [path("Docs")])
        XCTAssertTrue(roots.recursive.isEmpty)
        XCTAssertEqual(set.tier0Cycle(), [path("Docs")])
    }

    /// A pinned directory is the recursive root, and its parent is a shallow one: the
    /// recursive watch starts inside the directory, so the directory's own deletion or
    /// rename is only in its parent's listing.
    func testAPinnedDirectoryIsARecursiveRootAndItsParentAShallowOne() {
        let set = RootSet(
            stored: [], markers: markers([("Media/Photos", .pinned)]),
            directoryPins: [path("Media/Photos")])

        XCTAssertEqual(set.entries.map(\.path), [path("Media"), path("Media/Photos")])
        XCTAssertEqual(set.entries.map(\.reasons), [[.holdsPin], [.pinned]])
        let roots = set.sweepRoots()
        XCTAssertEqual(roots.shallow, [path("Media")])
        XCTAssertEqual(roots.recursive, [path("Media/Photos")])
        XCTAssertEqual(Set(set.tier0Cycle()), [path("Media"), path("Media/Photos")])
    }

    /// A pin whose directory a recursive watch already walks adds no entry for it. The
    /// pin policy never writes one pin directly under another, but markers move with
    /// their paths: a pinned file the helper sees renamed into a pinned directory is one.
    func testAPinInsideAWalkedSubtreeAddsNoEntryForItsDirectory() {
        let set = RootSet(
            stored: [],
            markers: markers([("Photos", .pinned), ("Photos/2024/best.dng", .pinned)]),
            directoryPins: [path("Photos")])
        XCTAssertEqual(set.entries.map(\.path), [Data(), path("Photos")])
        XCTAssertEqual(set.sweepRoots().shallow, [Data()])
        XCTAssertEqual(set.sweepRoots().recursive, [path("Photos")])
    }

    /// The pinned file's directory is listed every cycle, like a pin root, and takes no
    /// rotation slot: a kept file is downloaded eagerly, so it is the one the user has
    /// said must not go stale.
    func testADirectoryHoldingAPinnedFileIsNeverRotated() {
        var stored = (0..<200).map { entry("m/\($0)", [.materialized], listedOrder: 1_000 + Int64($0)) }
        // Holding cached files too, and listed longer ago than anything else.
        stored.append(entry("Docs", [.materialized], listedOrder: 0))
        let set = RootSet(
            stored: stored, markers: markers([("Docs/report.pdf", .pinned)]), directoryPins: [])

        let docs = set.entries.first { $0.path == path("Docs") }
        XCTAssertEqual(docs?.reasons, [.materialized, .holdsPin])
        XCTAssertEqual(docs?.isMaterializedOnly, false)
        let cycle = set.tier0Cycle()
        XCTAssertTrue(cycle.contains(path("Docs")))
        XCTAssertEqual(cycle.count, RootSet.materializedPerCycle + 1)
    }

    /// Two reason rows for one directory merge into one entry with the later of each order,
    /// and with the wall-clock reading taken at that same moment: the wall clock may have
    /// stepped back between the two, so the larger reading need not be the later one.
    func testAMergeKeepsTheLaterOfEachOrderWithItsOwnWallClockReading() {
        let set = RootSet(
            stored: [
                RootSet.Entry(
                    path: path("Docs"), reasons: [.viewed], seenOrder: 40, listedOrder: 12,
                    lastSeen: 1_000, lastListed: 900),
                RootSet.Entry(
                    path: path("Docs"), reasons: [.materialized], seenOrder: 41, listedOrder: 12,
                    lastSeen: 400, lastListed: 900),
            ],
            markers: markers([]), directoryPins: [])
        let docs = set.entries.first { $0.path == path("Docs") }
        XCTAssertEqual(docs?.reasons, [.viewed, .materialized])
        XCTAssertEqual(docs?.seenOrder, 41)
        XCTAssertEqual(docs?.lastSeen, 400, "the reading of the later refresh, not the larger one")
        XCTAssertEqual(docs?.listedOrder, 12)
        XCTAssertEqual(docs?.lastListed, 900)
    }

    /// Several pinned files in one directory are one root, and a pinned file at the top
    /// level makes the location root a shallow root.
    func testPinnedFilesShareTheirParentAndATopLevelOneUsesTheLocationRoot() {
        let set = RootSet(
            stored: [entry("Docs", [.viewed], seenOrder: 7, listedOrder: 9)],
            markers: markers([
                ("Docs/a.pdf", .pinned), ("Docs/b.pdf", .pinned), ("notes.txt", .pinned),
            ]),
            directoryPins: [])
        XCTAssertEqual(set.entries.map(\.path), [Data(), path("Docs")])
        XCTAssertEqual(set.entries[0].reasons, [.holdsPin])
        XCTAssertEqual(set.entries[1].reasons, [.viewed, .holdsPin])
        // The stored row's bookkeeping survives the merge.
        XCTAssertEqual(set.entries[1].seenOrder, 7)
        XCTAssertEqual(set.entries[1].listedOrder, 9)
        XCTAssertEqual(set.sweepRoots().shallow, [Data(), path("Docs")])
        XCTAssertTrue(set.sweepRoots().recursive.isEmpty)
    }

    /// The markers are the one authority. A stored `pinned` row, which an index written
    /// by an earlier version holds for every pin, is not a pin: with no marker behind it,
    /// the path is not in the set at all.
    func testAStoredPinnedRowIsNotAPin() {
        let set = RootSet(
            stored: [entry("gone.txt", [.pinned]), entry("Docs", [.pinned, .viewed])],
            markers: PinMarkerSet(), directoryPins: [])
        XCTAssertEqual(set.entries.map(\.path), [path("Docs")])
        XCTAssertEqual(set.entries.first?.reasons, [.viewed])
        XCTAssertTrue(set.sweepRoots().recursive.isEmpty)
    }

    /// The location root is a directory whatever the caller says about it, and it sits
    /// in nothing, so nothing holds it.
    func testAPinOnTheLocationRootIsAlwaysRecursive() {
        let set = RootSet(stored: [], markers: markers([("", .pinned)]), directoryPins: [])
        XCTAssertEqual(set.entries.map(\.reasons), [[.pinned]])
        XCTAssertEqual(set.sweepRoots().recursive, [Data()])
        XCTAssertTrue(set.sweepRoots().shallow.isEmpty)
    }

    /// A recursive watch prunes an excluded subtree, so a directory at or under the
    /// exclusion is not covered by it and keeps its own reasons: one opened in Finder is
    /// a shallow root as it would be with no pin at all, and a file re-pinned inside the
    /// exclusion is watched through its parent (docs/design/pinning.md's re-pin). The
    /// location root holds the pinned `Photos`.
    func testADirectoryInsideAnExcludedSubtreeIsNotCoveredByThePin() {
        let set = RootSet(
            stored: [
                entry("Photos/Raw", [.viewed]),
                entry("Photos/Raw/2024", [.materialized]),
                entry("Photos/Edited", [.viewed]),
            ],
            markers: markers([
                ("Photos", .pinned), ("Photos/Raw", .excluded),
                ("Photos/Raw/2023/best.dng", .pinned),
            ]),
            directoryPins: [path("Photos")])

        XCTAssertEqual(set.exclusions, [path("Photos/Raw")])
        XCTAssertFalse(set.isUnderPinRoot(path("Photos/Raw")))
        XCTAssertFalse(set.isUnderPinRoot(path("Photos/Raw/2023")))
        XCTAssertTrue(set.isUnderPinRoot(path("Photos/Edited")))
        // The separator test applies to the exclusion too.
        XCTAssertTrue(set.isUnderPinRoot(path("Photos/Raw2")))

        let roots = set.sweepRoots()
        XCTAssertEqual(roots.recursive, [path("Photos")])
        XCTAssertEqual(
            roots.shallow,
            [Data(), path("Photos/Raw"), path("Photos/Raw/2023"), path("Photos/Raw/2024")])
    }

    /// A directory re-pinned inside an exclusion is a recursive root of its own, and what
    /// is under it is covered by it. The excluded directory it sits in is not walked by
    /// the outer pin, so it is the shallow root that sees the inner one's own name.
    func testARePinnedDirectoryInsideAnExclusionCoversItsOwnSubtree() {
        let set = RootSet(
            stored: [entry("Photos/Raw/Keep/a", [.viewed]), entry("Photos/Raw/b", [.viewed])],
            markers: markers([
                ("Photos", .pinned), ("Photos/Raw", .excluded), ("Photos/Raw/Keep", .pinned),
            ]),
            directoryPins: [path("Photos"), path("Photos/Raw/Keep")])
        XCTAssertTrue(set.isUnderPinRoot(path("Photos/Raw/Keep/a")))
        XCTAssertFalse(set.isUnderPinRoot(path("Photos/Raw/b")))
        let roots = set.sweepRoots()
        XCTAssertEqual(roots.recursive, [path("Photos"), path("Photos/Raw/Keep")])
        XCTAssertEqual(roots.shallow, [Data(), path("Photos/Raw"), path("Photos/Raw/b")])
        XCTAssertEqual(
            set.entries.first { $0.path == path("Photos/Raw") }?.reasons, [.holdsPin])
    }

    func testTheParentOfAPath() {
        XCTAssertEqual(RootSet.parent(of: path("a/b/c.txt")), path("a/b"))
        XCTAssertEqual(RootSet.parent(of: path("c.txt")), Data())
        XCTAssertEqual(RootSet.parent(of: Data([0x61, 0xFF, 0x2F, 0x62])), Data([0x61, 0xFF]))
    }
}

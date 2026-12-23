import XCTest
import AgentCore
import Config
import Index
import ProviderCore
import SystemModel

/// **Eviction and pinning** (docs/design/testing.md).
///
/// The agent-side halves of the atime, effective-policy and lazy-child scenarios run in
/// `Tests/AgentRuntimeTests` against `FakeReplica`; these are the same scenarios
/// against the **model**, so that what refuses an eviction is measured fileproviderd
/// behaviour rather than a scripted answer. The two menu scenarios cover what the
/// catalogue had marked VM-only: what Finder draws is not modellable, but which entries
/// the *rules* produce is. Every behaviour here was measured on macOS 26.4, on
/// 2026-09-04 or 2026-09-05.
final class EvictionAndPinningScenarios: XCTestCase {

    // MARK: atime is not in the TTL's `max`

    /// A file fetched 280 s ago under a 60 s TTL, whose atime the system advanced 23 s ago
    /// with no read of ours near it.
    ///
    /// The model produces the measured situation - one deferred advance after the fetch,
    /// following the `relatime` rule - and the **shipping** decision,
    /// `AgentCore.EvictionPlan`, is asked. It evicts, because last use is the later of the
    /// fetch and the save and atime is not in it. Then the eviction moves atime, which is
    /// why the loop reads it first.
    func testAtimeIsReadLoggedAndNotDecidedOn() throws {
        let harness = try ScenarioHarness()
        let file = try harness.serverCreates("stale.txt")
        let domain = try harness.addDomain()
        domain.openFolder()

        harness.finder.read(harness.id(file))
        let fetchedAt = harness.clock.now()
        harness.system.advance(280)

        let item = try XCTUnwrap(domain.replica.item(harness.id(file)))
        XCTAssertEqual(
            harness.clock.now() - item.atime, 23, accuracy: 0.001,
            "the system advanced atime 23 s ago, with no read of ours near it")
        XCTAssertEqual(item.lastFetch, fetchedAt)

        let candidate = EvictionPlan.Candidate(
            identifier: file, path: "stale.txt", size: item.size,
            lastFetch: item.lastFetch, mtime: item.mtime, atime: item.atime)
        let decision = try XCTUnwrap(
            EvictionPlan.decide([candidate], ttl: 60, now: harness.clock.now()).first)
        XCTAssertTrue(decision.evict, "280 s under a 60 s TTL is stale whatever the atime says")
        XCTAssertEqual(decision.ageSeconds, 280, accuracy: 0.001)

        // And the eviction moves the atime, so a loop that read it afterwards would
        // see a fresh one on a file it had just made dataless.
        XCTAssertTrue(domain.evictItem(harness.id(file)).didEvict)
        XCTAssertEqual(domain.replica.item(harness.id(file))?.atime, harness.clock.now())
    }

    /// **The bite-proof.** The same candidate through a rule that puts atime in the
    /// `max`. It survives the TTL for ever: the TTL silently becomes "time since
    /// whatever last touched the replica".
    func testAtimeInTheMaxWouldHaveSparedTheFile() throws {
        let harness = try ScenarioHarness()
        let file = try harness.serverCreates("stale.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        harness.finder.read(harness.id(file))
        harness.system.advance(280)
        let item = try XCTUnwrap(domain.replica.item(harness.id(file)))

        // The old rule, kept here and only here: `max(mtime, lastFetch, atime)`.
        let legacyLastUse = max(max(item.mtime, item.lastFetch ?? 0), item.atime)
        XCTAssertLessThan(
            harness.clock.now() - legacyLastUse, 60,
            "with atime in the max the file is 23 s old and never evicted")
    }

    // MARK: A link is never evicted

    /// A link the server holds beside a file, both past their TTL. The system lists both
    /// as materialized, evicts the file and refuses the link `-2008`, so the shipping
    /// decision offers it the file alone.
    func testALinkIsListedAsMaterializedAndNeverOffered() throws {
        let harness = try ScenarioHarness()
        let file = try harness.serverCreates("notes.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        harness.finder.read(harness.id(file))
        harness.finder.symlink("latest", target: "notes.txt")
        harness.system.advance(3600)
        domain.signalWorkingSet()

        let link = try XCTUnwrap(domain.replica.identifier(atPath: "latest"))
        XCTAssertTrue(domain.replica.downloadedIdentifiers.contains(link))
        XCTAssertEqual(domain.evictItem(link).code, -2008)
        XCTAssertTrue(domain.replica.downloadedIdentifiers.contains(link))

        let candidates = [harness.id(file), link].compactMap { domain.replica.item($0) }.map {
            EvictionPlan.Candidate(
                identifier: $0.identifier.rawValue, path: $0.filename, isSymlink: $0.isSymlink,
                size: $0.size, lastFetch: $0.lastFetch, mtime: $0.mtime)
        }
        XCTAssertEqual(
            EvictionPlan.identifiersToEvict(candidates, ttl: 60, now: harness.clock.now()),
            [file])
        XCTAssertTrue(domain.evictItem(harness.id(file)).didEvict)
    }

    // MARK: `evict --all` falls back to a walk

    /// A pin in place, then straight after `--unpin-all`.
    ///
    /// The single root call fails as a whole while anything under it is kept - it meets
    /// the kept child and returns rather than evicting the rest. For 5-10 s after the
    /// unpin the system has not re-read the rows whose policy changed and the call fails
    /// naming no reason, and the **root** did not become evictable within the minute
    /// that was measured. The walk is the fallback, and the failures are logged and
    /// never interpreted.
    func testTheRootCallFailsWithAPinAndJustAfterAnUnpin() throws {
        let harness = try ScenarioHarness()
        let folder = try harness.serverCreatesDirectory("Documents")
        let inside = try harness.serverCreates("keep.txt", in: folder)
        let loose = try harness.serverCreates("loose.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        domain.openFolder(harness.id(folder))
        harness.finder.read(harness.id(inside))
        harness.finder.read(harness.id(loose))

        try harness.agent.pin(identifier: folder)
        domain.signalWorkingSet()
        XCTAssertEqual(domain.evictItem(.rootContainer).code, -2008, "as a whole")
        XCTAssertTrue(try XCTUnwrap(domain.replica.item(harness.id(loose))).isDownloaded)

        try harness.agent.unpin(identifier: folder)
        domain.signalWorkingSet()
        XCTAssertEqual(
            domain.evictItem(.rootContainer).code, 256,
            "the rows whose policy changed have not been re-read")
        harness.system.advance(59)
        XCTAssertEqual(
            domain.evictItem(.rootContainer).code, 256,
            "and the root was still refused a minute later")

        // The walk: every unkept file, one at a time, with the doubling backoff.
        var evicted: [ProviderItemIdentifier] = []
        for item in domain.replica.descendants(of: .rootContainer) where !item.isDirectory {
            if domain.evictWithBackoff(item.identifier).outcome.didEvict {
                evicted.append(item.identifier)
            }
        }
        XCTAssertEqual(Set(evicted), [harness.id(inside), harness.id(loose)])
        XCTAssertEqual(domain.replica.downloadedCount, 0)
    }

    // MARK: `-2008` says nothing about why

    /// A pending item and a kept item, evicted in turn.
    ///
    /// Both refuse `-2008`, so the loop must not read a pin out of it -
    /// `NSFileProviderErrorUnsyncedEdits` (-2007) never appeared. The *parent
    /// directory* of the pending item fails differently and opaquely, as
    /// `NSCocoaErrorDomain` 4101 with an underlying `contentVersionMismatch`, and not
    /// as the `-2006` the header promises.
    func testTheSameCodeComesBackForAPendingUploadAndAKeptItem() throws {
        let harness = try ScenarioHarness()
        let folder = try harness.serverCreatesDirectory("Documents")
        let pendingFile = try harness.serverCreates("pending.txt", in: folder)
        let keptFile = try harness.serverCreates("kept.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        domain.openFolder(harness.id(folder))
        harness.finder.read(harness.id(pendingFile))
        harness.finder.read(harness.id(keptFile))

        try harness.agent.pin(identifier: keptFile)
        domain.signalWorkingSet()
        harness.agent.isReachable = false
        harness.finder.save(harness.id(pendingFile))
        XCTAssertEqual(domain.pendingIdentifiers, [harness.id(pendingFile)])

        XCTAssertEqual(
            domain.evictItem(harness.id(pendingFile)).code, -2008, "a pending upload refuses")
        XCTAssertEqual(
            domain.evictItem(harness.id(keptFile)).code, -2008, "a kept item gets the same code")
        XCTAssertEqual(
            domain.evictItem(harness.id(folder)).code, 4101,
            "the parent directory fails differently again")
    }

    // MARK: The policy refuses, not the capability

    /// A file that merely **inherits** a pin, still serving `allowsEvicting`.
    ///
    /// The effective `contentPolicy` is what refuses the eviction. The capability we serve
    /// is ignored anyway - the system puts `allowsEvicting` back and the bit it reports
    /// follows `isDownloaded` - so dropping it would be no second belt.
    func testTheEffectivePolicyRefusesAndTheCapabilityIsIgnored() throws {
        let harness = try ScenarioHarness()
        let folder = try harness.serverCreatesDirectory("Documents")
        let inside = try harness.serverCreates("inherits.txt", in: folder)
        let domain = try harness.addDomain()
        domain.openFolder()
        domain.openFolder(harness.id(folder))
        harness.finder.read(harness.id(inside))

        try harness.agent.pin(identifier: folder)
        domain.signalWorkingSet()

        let item = try XCTUnwrap(domain.replica.item(harness.id(inside)))
        XCTAssertTrue(item.kept, "kept is derived from the parent's marker, not a marker of its own")
        XCTAssertTrue(
            item.reportsAllowsEvicting,
            "the bit the system reports follows isDownloaded, whatever we serve")
        XCTAssertEqual(
            domain.replica.effectivePolicy(of: harness.id(inside)),
            .downloadEagerlyAndKeepDownloaded)
        XCTAssertEqual(
            domain.evictItem(harness.id(inside)).code, -2008, "the inherited policy refuses")
    }

    // MARK: An explicit lazy child wins

    /// `Documents/Reports` excluded inside a pinned `Documents`.
    ///
    /// The explicit `.downloadLazily` **overrides the eager ancestor** - only the direct
    /// sibling under the eager folder is fetched and the excluded subtree stays dataless.
    /// `.inherited` forces nothing, which is why an unmarked tree downloads none of itself.
    func testAnExplicitLazyChildBeatsAnEagerAncestor() throws {
        let harness = try ScenarioHarness()
        let documents = try harness.serverCreatesDirectory("Documents")
        let sibling = try harness.serverCreates("sibling.txt", in: documents)
        let reports = try harness.serverCreatesDirectory(
            "Reports", identifier: "id-Reports", parent: documents)
        let excluded = try harness.serverCreates("deep.txt", in: reports)
        let domain = try harness.addDomain()
        domain.openFolder()
        domain.openFolder(harness.id(documents))
        domain.openFolder(harness.id(reports))

        try harness.agent.pin(identifier: documents)
        try harness.agent.exclude(identifier: reports)
        domain.signalWorkingSet()
        domain.runEagerPass()

        XCTAssertTrue(try XCTUnwrap(domain.replica.item(harness.id(sibling))).isDownloaded)
        XCTAssertFalse(
            try XCTUnwrap(domain.replica.item(harness.id(excluded))).isDownloaded,
            "nine files inside the excluded subtree stayed dataless")
        XCTAssertEqual(domain.fetchesIssued, [harness.id(sibling)], "one fetch, the direct sibling")
    }

    // MARK: A pin on an unseen path

    /// A path with no rows the replica has ever seen.
    ///
    /// Listing the ancestors and anchoring them is **not enough** - reporting them through
    /// the working set starts nothing, reproduced three times. What starts it is
    /// `getUserVisibleURL` plus one `lstat` of the replica. Once it starts, the eager
    /// policy pulls the whole subtree including a subfolder nothing has ever listed.
    func testAPinOnAnUnseenPathNeedsTheReplicaLookup() throws {
        let harness = try ScenarioHarness()
        let domain = try harness.addDomain()
        domain.openFolder()

        // The agent lists the ancestors, writes the rows and anchors each of them, exactly
        // as the five pin steps do (docs/design/pinning.md).
        let documents = try harness.serverCreatesDirectory("Documents")
        let reports = try harness.serverCreatesDirectory(
            "Reports", identifier: "id-Reports", parent: documents)
        let unopened = try harness.serverCreatesDirectory(
            "Never-Listed", identifier: "id-Never", parent: reports)
        for index in 0..<8 {
            try harness.serverCreates("f\(index).txt", in: unopened, identifier: "id-deep-\(index)")
        }
        try harness.agent.pin(identifier: documents)
        domain.signalWorkingSet()
        domain.runEagerPass()

        XCTAssertGreaterThan(
            domain.replicaDroppedContainers, 0, "the working set ingested no new ancestor")
        XCTAssertEqual(domain.fetchesIssued, [], "the signal alone downloads nothing")
        XCTAssertNil(domain.replica.item(harness.id(documents)))

        // `getUserVisibleURL` plus one `lstat`, which is what the agent does next.
        XCTAssertNotNil(domain.userVisibleURL(of: .rootContainer))
        XCTAssertNotNil(domain.lstatUserVisible(harness.id(documents)))
        domain.runEagerPass()

        XCTAssertEqual(domain.fetchesIssued.count, 8, "including the never-listed subfolder")
        XCTAssertTrue(
            domain.enumeratedContainers.contains(harness.id(unopened)),
            "which the system had to ask us to enumerate")
        XCTAssertEqual(domain.replica.downloadedCount, 8)
    }

    // MARK: Six fetches, and the seventh

    /// A 30-file eager subtree, then eight concurrent opens.
    ///
    /// The eager pass fetches in strict batches of **six**, never seven, over 38
    /// transfers with each held 5 s. Eight files opened at once from a shell arrive as
    /// eight **simultaneous foreground** calls, all admitted and none refused - so the
    /// ceiling is the eager pass's and not the agent's queue.
    func testTheEagerCeilingIsSixAndForegroundOpensAreAllAdmitted() throws {
        let harness = try ScenarioHarness()
        let folder = try harness.serverCreatesDirectory("Bulk")
        var identifiers: [String] = []
        for index in 0..<30 {
            identifiers.append(
                try harness.serverCreates("b\(index).txt", in: folder, identifier: "id-b-\(index)"))
        }
        let domain = try harness.addDomain()
        domain.openFolder()
        domain.openFolder(harness.id(folder))
        harness.agent.fetchDelay = 5

        try harness.agent.pin(identifier: folder)
        domain.signalWorkingSet()
        domain.runEagerPass()

        XCTAssertEqual(domain.fetchBatchSizes, [6, 6, 6, 6, 6], "strict batches of six")
        XCTAssertEqual(domain.peakFetchesInFlight, 6, "never seven")
        XCTAssertEqual(domain.replica.downloadedCount, 30)

        // Eight opens from a shell, all at once.
        domain.evictItem(harness.id(folder))
        domain.peakFetchesInFlight = 0
        harness.finder.openAtOnce(identifiers.prefix(8).map(harness.id))
        XCTAssertEqual(domain.peakFetchesInFlight, 8, "all eight admitted at once")
        XCTAssertTrue(domain.fetchFailures.isEmpty, "and none refused")
    }

    // MARK: `evictItem` is recursive

    /// A materialized tree, evicted from the root container.
    ///
    /// One call takes a directory **recursively** - 11 materialized items to 0 - and the
    /// root is not a special case. That is what `evict --all` is, and why the TTL loop
    /// still goes file by file: a TTL is per file.
    func testEvictOnTheRootContainerIsRecursive() throws {
        let harness = try ScenarioHarness()
        let folder = try harness.serverCreatesDirectory("Tree")
        let nested = try harness.serverCreatesDirectory("Nested", identifier: "id-Nested", parent: folder)
        var files: [String] = []
        for index in 0..<5 {
            files.append(try harness.serverCreates("a\(index).txt", in: folder, identifier: "id-a-\(index)"))
            files.append(try harness.serverCreates("n\(index).txt", in: nested, identifier: "id-n-\(index)"))
        }
        let domain = try harness.addDomain()
        domain.openFolder()
        domain.openFolder(harness.id(folder))
        domain.openFolder(harness.id(nested))
        for file in files { harness.finder.read(harness.id(file)) }
        XCTAssertEqual(domain.replica.downloadedCount, 10)

        let outcome = domain.evictItem(.rootContainer)
        XCTAssertEqual(outcome, .evicted(count: 10))
        XCTAssertEqual(domain.replica.downloadedCount, 0, "directories included")
        XCTAssertEqual(
            domain.replica.listing(of: .rootContainer), ["Tree"], "and nothing was removed")
    }

    // MARK: Finder's own two entries

    /// Finder's own File Provider entries are exactly two, chosen by `isDownloaded` and
    /// **nothing else** - `Download Now` when the item is dataless, `Remove Download`
    /// when it is materialized - and `Remove Download` is still offered on a kept item,
    /// where it fails. It draws no built-in "Keep Downloaded" for a third-party provider,
    /// which is why our labels do not clash.
    ///
    /// What Finder *puts on the screen* is a VM measurement (docs/design/eviction.md);
    /// this asserts the rule that decides which entry exists.
    func testFinderOwnsDownloadNowAndRemoveDownloadByDownloadState() throws {
        let harness = try ScenarioHarness()
        let file = try harness.serverCreates("doc.txt")
        let domain = try harness.addDomain()
        domain.openFolder()

        var titles = harness.finder.contextMenu(.items([harness.id(file)])).map(\.title)
        XCTAssertEqual(titles.first, "Download Now", "dataless")

        harness.finder.read(harness.id(file))
        titles = harness.finder.contextMenu(.items([harness.id(file)])).map(\.title)
        XCTAssertEqual(titles.first, "Remove Download", "materialized")

        // And on a kept item it is still offered, and still ours to let fail.
        try harness.agent.pin(identifier: file)
        domain.signalWorkingSet()
        titles = harness.finder.contextMenu(.items([harness.id(file)])).map(\.title)
        XCTAssertEqual(titles.first, "Remove Download", "offered on a kept item too")
        XCTAssertEqual(domain.evictItem(harness.id(file)).code, -2008, "where it fails")
        XCTAssertFalse(titles.contains("Keep Downloaded and Finder's own"), "no built-in of its own")
    }

    // MARK: Our two custom actions

    /// Our actions appear exactly **one of the pair** at a time, at the **top level**,
    /// offered on the window background - where the item is the folder being shown - and
    /// **never on the sidebar row**, which is why a whole location is pinned only from
    /// the CLI.
    ///
    /// The declaration the rules come from is the shipped `Info.plist`, read here rather
    /// than paraphrased, so the model cannot drift from what the appex actually declares.
    func testOneOfThePairTopLevelWindowBackgroundYesSidebarNo() throws {
        let harness = try ScenarioHarness()
        let folder = try harness.serverCreatesDirectory("Documents")
        let file = try harness.serverCreates("plain.txt")
        let domain = try harness.addDomain()
        domain.openFolder()

        let declared = try Self.declaredActions()
        XCTAssertEqual(declared, ActionDeclaration.shipped, "the model reads the shipped plist")

        let unkept = harness.finder.contextMenu(.items([harness.id(file)]), actions: declared)
        XCTAssertEqual(unkept.filter { $0.actionIdentifier != nil }.map(\.title), ["Keep Downloaded"])
        XCTAssertTrue(unkept.filter { $0.actionIdentifier != nil }.allSatisfy(\.isTopLevel))

        try harness.agent.pin(identifier: file)
        domain.signalWorkingSet()
        let kept = harness.finder.contextMenu(.items([harness.id(file)]), actions: declared)
        XCTAssertEqual(
            kept.filter { $0.actionIdentifier != nil }.map(\.title), ["Don't Keep Downloaded"],
            "exactly one of the pair")

        // The window background, evaluated against the folder being shown.
        let background = harness.finder.contextMenu(
            .windowBackground(harness.id(folder)), actions: declared)
        XCTAssertEqual(
            background.filter { $0.actionIdentifier != nil }.map(\.title), ["Keep Downloaded"])

        // The sidebar row offers nothing of ours, on any state.
        let sidebar = harness.finder.contextMenu(.sidebarRow, actions: declared)
        XCTAssertTrue(
            sidebar.allSatisfy { $0.actionIdentifier == nil },
            "never on the sidebar row")

        // An empty selection matches neither entry: the "at least one" form is false,
        // where the "all selected items" form would be `0 == nil-count` and show both.
        XCTAssertTrue(harness.finder.contextMenu(.items([]), actions: declared).isEmpty)
    }

    /// **The bite-proof for the activation rule's binding.** The bound key is
    /// `fileproviderItems`, lower-case p, as a **key path**. Either mistake - the
    /// capital-P spelling Apple's documentation uses, or a `$` substitution variable
    /// against an empty bindings dictionary - drops the entry **silently**, with nothing
    /// in any log. Both are one character from the shipped rule and both are asserted to
    /// produce no menu entry at all.
    func testEitherMisspellingOfTheBindingDropsTheEntrySilently() throws {
        let harness = try ScenarioHarness()
        let file = try harness.serverCreates("plain.txt")
        let domain = try harness.addDomain()
        domain.openFolder()
        let items = [try XCTUnwrap(domain.replica.item(harness.id(file)))]

        let shipped = ActionDeclaration.shipped[0].activationRule
        XCTAssertEqual(ActivationRule.evaluate(shipped, items: items), true)

        for wrong in [
            shipped.replacingOccurrences(of: "fileproviderItems", with: "fileProviderItems"),
            shipped.replacingOccurrences(of: "fileproviderItems", with: "$fileproviderItems"),
        ] {
            XCTAssertNil(
                ActivationRule.evaluate(wrong, items: items),
                "the rule is dropped, not answered false")
            let menu = harness.finder.contextMenu(
                .items([harness.id(file)]),
                actions: [
                    ActionDeclaration(
                        identifier: "org.shirls.sshdrive.action.pin", name: "Keep Downloaded",
                        activationRule: wrong)
                ])
            XCTAssertTrue(
                menu.filter { $0.actionIdentifier != nil }.isEmpty,
                "and the entry never appears, with nothing to say why")
        }
    }

    /// The appex's own `NSExtensionFileProviderActions`, read from the repository, so that
    /// a change to the plist that the model does not know about fails here rather than in
    /// a menu nobody can see.
    static func declaredActions() throws -> [ActionDeclaration] {
        let plist = repositoryRoot()
            .appendingPathComponent("Apps/FileProvider/Info.plist")
        let data = try Data(contentsOf: plist)
        let root =
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let extensionDictionary = root?["NSExtension"] as? [String: Any]
        let actions = extensionDictionary?["NSExtensionFileProviderActions"] as? [[String: Any]] ?? []
        return actions.map {
            ActionDeclaration(
                identifier: $0["NSExtensionFileProviderActionIdentifier"] as? String ?? "",
                name: $0["NSExtensionFileProviderActionName"] as? String ?? "",
                activationRule: $0["NSExtensionFileProviderActionActivationRule"] as? String ?? "")
        }
    }

    /// `Packages/SSHDriveCore/Tests/SystemModelTests/<file>` -> the repository root.
    static func repositoryRoot(file: StaticString = #filePath) -> URL {
        var url = URL(fileURLWithPath: "\(file)")
        for _ in 0..<5 { url = url.deletingLastPathComponent() }
        return url
    }
}

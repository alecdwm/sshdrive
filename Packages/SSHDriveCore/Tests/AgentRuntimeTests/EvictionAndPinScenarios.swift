import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import Logging
import SFTP
import Testing
import XPCProtocols

/// Eviction and pinning on the agent's side: the TTL loop against a driven clock, and
/// the pinning inheritance rules of docs/design/pinning.md
/// (`docs/design/testing.md`).
extension AgentScenarios {

    @Suite struct EvictionAndPinScenarios {

        /// atime is not in the TTL's `max`.
        ///
        /// A file fetched 280 s ago under a 60 s TTL, with the replica's atime advanced 23
        /// s ago by something that is not a read of ours, is evicted. The atime is read
        /// **before** the eviction, because an eviction moves it, it is logged beside the
        /// age the decision used, and it changes nothing.
        @Test func atimeIsReadBeforeEvictionAndDecidesNothing() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(
                nickname: "nas", backend: .fake, cacheTTL: .oneHour)
            let fake = FakeTransport(root: "/srv/fake")
            try await fake.seedSample(fileCount: 2)
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)

            // One file, fetched, so the index has a `last_fetch` to measure from.
            let (identifier, _) = try await runtime.identifier(forPath: "README.txt")
            let destination = harness.container.appendingPathComponent("atime-fetch.tmp")
            _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destination)
            _ = try await runtime.fetchContents(
                identifier: identifier, into: handle, transferID: "atime-fetch", kind: .foreground)
            try? handle.close()
            let rows = try await runtime.evictionRows(identifiers: [identifier])
            let fetchedAt = try #require(rows.first?.lastFetch)

            // The system says it holds the content; the replica's atime moved 23 s ago and its
            // mtime is the fetch.
            harness.replica.setMaterialized([identifier], locationID: location.id)
            harness.replica.setReplicaTimes(
                identifier: identifier, atime: fetchedAt + 257, mtime: fetchedAt,
                locationID: location.id)

            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)
            await evictor.setTTLOverride(seconds: 60)
            let pass = await evictor.runPass(reason: "atime", now: fetchedAt + 280)

            #expect(pass["evicted"] as? Int == 1, "280 s unused under a 60 s TTL is evicted")
            #expect(harness.replica.evictedIdentifiers == [identifier])

            // The atime was read first: the `getUserVisibleURL` for this item comes before the
            // `evictItem` for it.
            let calls = harness.replica.calls
            let lookedUp = try #require(
                calls.firstIndex { if case .userVisibleURL = $0 { return true } else { return false } })
            let evicted = try #require(
                calls.firstIndex { if case .evict = $0 { return true } else { return false } })
            #expect(lookedUp < evicted, "an eviction moves atime, so it is read before")

            // And the row's `last_fetch` is cleared, so the next pass does not trip over it.
            let after = try await runtime.evictionRows(identifiers: [identifier])
            #expect(after.first?.lastFetch == nil)
        }

        /// The policy refuses, not the capability.
        ///
        /// A pin on a directory makes every known descendant `kept` without writing a
        /// marker on any of them: the minimal-markers rule (docs/design/pinning.md)
        /// says the *smallest* marker change that produces the asked-for effect is
        /// the one made. `evict <path>` on such a file is refused with "unpin it
        /// first" rather than left to fail opaquely, because the eager content policy
        /// would refuse it anyway and the code says nothing about why.
        @Test func aPinIsInheritedByEveryDescendant() async throws {
            let harness = try AgentHarness()
            let (location, runtime) = try await Self.tree(harness)

            let report = try await runtime.applyPin(pathString: "Documents", request: .keep)
            #expect(report["changed"] as? Bool == true)

            let markers = try await runtime.pinMarkers()
            #expect(
                markers.pinRoots.map { String(decoding: $0, as: UTF8.self) } == ["Documents"],
                "one marker, at the root of the pin: the smallest marker change is the one made")
            #expect(markers.exclusions.isEmpty)

            for path in ["Documents", "Documents/notes.txt", "Documents/Reports",
                         "Documents/Reports/q1.txt"] {
                let (_, row) = try await runtime.identifier(forPath: path)
                #expect(row.kept, "\(path) inherits the pin with no marker of its own")
            }
            let (_, outside) = try await runtime.identifier(forPath: "Media")
            #expect(!outside.kept, "nothing above it, nothing inherited")

            // The refusal is a sentence, not an opaque `-2008`.
            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)
            do {
                _ = try await evictor.evictPath("Documents/Reports/q1.txt")
                Issue.record("a kept file must be refused")
            } catch {
                #expect(error.localizedDescription.contains("unpin"))
            }
            #expect(harness.replica.evictedIdentifiers.isEmpty)
        }

        /// An explicit lazy child beats an eager ancestor.
        ///
        /// `Documents/Reports` excluded inside a pinned `Documents`: the excluded
        /// subtree stops being kept, the direct sibling stays kept, and the pin above
        /// it is untouched (the five situations of docs/design/pinning.md).
        @Test func anExplicitExclusionBeatsThePinAboveIt() async throws {
            let harness = try AgentHarness()
            let (_, runtime) = try await Self.tree(harness)
            _ = try await runtime.applyPin(pathString: "Documents", request: .keep)

            _ = try await runtime.setPinState(pathString: "Documents/Reports", marker: -1)

            let markers = try await runtime.pinMarkers()
            #expect(markers.pinRoots.map { String(decoding: $0, as: UTF8.self) } == ["Documents"])
            #expect(
                markers.exclusions.map { String(decoding: $0, as: UTF8.self) }
                    == ["Documents/Reports"])

            let (_, sibling) = try await runtime.identifier(forPath: "Documents/notes.txt")
            #expect(sibling.kept, "the direct sibling is still kept")
            for path in ["Documents/Reports", "Documents/Reports/q1.txt"] {
                let (_, row) = try await runtime.identifier(forPath: path)
                #expect(!row.kept, "\(path) stays lazy and the TTL can take it")
            }
        }

        /// `Documents/{notes.txt, Reports/q1.txt}` and a `Media` outside the pin, all listed.
        static func tree(_ harness: AgentHarness) async throws -> (Location, LocationRuntime) {
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: "Documents"), mode: 0o755))
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: "Documents/Reports"), mode: 0o755))
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: "Media"), mode: 0o755))
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "Documents/notes.txt"),
                    contents: Data("notes".utf8), mode: 0o644))
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "Documents/Reports/q1.txt"),
                    contents: Data("q1".utf8), mode: 0o644))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in ["Documents", "Documents/Reports", "Media"] {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            return (location, runtime)
        }

        // MARK: The TTL, `evict --all`, the eviction refusals, `pins.json` and the mount's stat

        /// The TTL is measured from the last fetch **or the last save**, and four
        /// things are never evicted at all.
        ///
        /// `atimeIsReadBeforeEvictionAndDecidesNothing` checks that atime is outside the
        /// `max`. Here the rule itself: last use is `max(last_fetch, mtime)`, and the
        /// replica's mtime counts beside the row's because a save in the mount moves the
        /// replica's before the upload finishes and the row's only afterwards
        /// (docs/design/eviction.md, "The loop"). A file saved since its fetch is
        /// spared; one fetched long ago and never touched is taken.
        ///
        /// The skips of `EvictionPlan.Skip` are asserted where they are observable -
        /// at the seam: `cacheTTL = never` evicts nothing, and a directory, a local-only
        /// row (the `.DS_Store` handling of docs/design/names-and-attributes.md) and a
        /// kept item are decided without so much as a `getUserVisibleURL`, let alone an
        /// `evictItem`. A directory is skipped because a TTL is per file, not because
        /// `evictItem` cannot take one.
        @Test func theTTLIsTheLaterOfTheFetchAndTheSave() async throws {
            let harness = try AgentHarness()
            let (location, runtime) = try await Self.evictionTree(harness)

            let (readme, _) = try await runtime.identifier(forPath: "README.txt")
            let (clip, _) = try await runtime.identifier(forPath: "Media/clip.mov")
            let (notes, _) = try await runtime.identifier(forPath: "Documents/notes.txt")
            let (documents, _) = try await runtime.identifier(forPath: "Documents")
            let (media, _) = try await runtime.identifier(forPath: "Media")
            for (identifier, name) in [(readme, "readme"), (clip, "clip"), (notes, "notes")] {
                try await Self.fetch(runtime, identifier, into: harness, named: name)
            }
            let fetchedAt = try #require(
                try await runtime.evictionRows(identifiers: [readme]).first?.lastFetch)

            // The local-only row for Finder's `.DS_Store` (docs/design/names-and-attributes.md),
            // which is never uploaded
            // and has nothing on the server to fetch back.
            let dsStore = try await runtime.createItem(
                parentIdentifier: IndexWriter.rootIdentifier, filename: ".DS_Store",
                isDirectory: false, symlinkTarget: nil, contents: nil)
            // A pin over `Documents`, so `notes.txt` is kept by inheritance.
            _ = try await runtime.applyPin(pathString: "Documents", request: .keep)

            // `README.txt` was fetched and never touched again; `Media/clip.mov` was saved
            // in the mount five seconds ago, which is a use.
            harness.replica.setReplicaTimes(
                identifier: readme, atime: fetchedAt + 257, mtime: fetchedAt,
                locationID: location.id)
            harness.replica.setReplicaTimes(
                identifier: clip, atime: fetchedAt, mtime: fetchedAt + 275,
                locationID: location.id)
            harness.replica.setReplicaTimes(
                identifier: notes, atime: fetchedAt, mtime: fetchedAt, locationID: location.id)

            harness.replica.setMaterialized(
                [readme, clip, notes, documents, media, dsStore.identifier],
                locationID: location.id)
            harness.replica.resetCalls()

            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)
            await evictor.setTTLOverride(seconds: 60)
            let pass = await evictor.runPass(reason: "ttl", now: fetchedAt + 280)

            #expect(
                pass["evicted"] as? Int == 1,
                "only the file whose last fetch **and** last save are older than the TTL")
            #expect(harness.replica.evictedIdentifiers == [readme])
            #expect(
                pass["skippedKept"] as? Int == 1,
                "the kept file is skipped by us, not refused by the system")

            let evicts = harness.replica.calls.compactMap { call -> String? in
                if case let .evict(_, identifier) = call { return identifier }
                return nil
            }
            #expect(
                evicts == [readme],
                "the saved file, the directories, the local-only row and the kept file are never even offered to `evictItem`")

            // "A directory, a kept item and a local-only row are all decided without a
            // `stat`" - the loop does not pay for a replica lookup it cannot use.
            let statted = harness.replica.calls.compactMap { call -> String? in
                if case let .userVisibleURL(_, identifier) = call { return identifier }
                return nil
            }
            #expect(Set(statted) == Set([readme, clip]))
            #expect(!statted.contains(documents) && !statted.contains(media))
            #expect(!statted.contains(dsStore.identifier) && !statted.contains(notes))

            // `cacheTTL = never` (docs/design/eviction.md: the loop runs only for a domain
            // without it): the pass runs and evicts nothing, no matter how old the content is.
            harness.replica.setMaterialized([clip], locationID: location.id)
            harness.replica.resetCalls()
            let never = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .never,
                environment: harness.environment)
            let neverPass = await never.runPass(
                reason: "ttl never", now: fetchedAt + 86_400 * 365)
            #expect(neverPass["evicted"] as? Int == 0)
            #expect(
                !harness.replica.calls.contains {
                    if case .evict = $0 { return true } else { return false }
                }, "`never` makes no `evictItem` call at all")
            #expect(harness.replica.evictedIdentifiers == [readme])
        }

        /// A link in the mount is listed as materialized for as long as it is there, and the
        /// system refuses to evict it. No route offers it: a pass, the walk of `--all`, and a
        /// path naming it, which is refused with a sentence of ours. It is in neither count
        /// of what is cached, and the file beside it goes as it would without the link.
        @Test func aLinkIsNeverOfferedForEviction() async throws {
            let harness = try AgentHarness()
            harness.clock.autoAdvance = true
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "notes.txt"), contents: Data("notes".utf8),
                    mode: 0o644))
            try await fake.apply(
                .createSymlink(path: try RelativePath(string: "latest"), target: "notes.txt"))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (link, row) = try await runtime.identifier(forPath: "latest")
            #expect(row.type == "symlink" && row.hidden == 0, "shown in the mount as a link")
            let (notes, _) = try await runtime.identifier(forPath: "notes.txt")
            try await Self.fetch(runtime, notes, into: harness, named: "notes")

            harness.replica.setMaterialized([link, notes], locationID: location.id)
            harness.replica.refuseEviction(
                identifier: link, report: Self.nonEvictableRefusal(), times: 100)
            harness.replica.resetCalls()
            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)

            let fetchedAt = try #require(
                try await runtime.evictionRows(identifiers: [notes]).first?.lastFetch)
            let pass = await evictor.runPass(reason: "ttl", now: fetchedAt + 86_400)
            #expect(pass["evicted"] as? Int == 1)
            #expect((pass["refused"] as? [[String: Any]])?.isEmpty == true, "\(pass)")
            #expect(pass["materializedFiles"] as? Int == 1, "the link is not a cached file")
            #expect(harness.replica.evictedIdentifiers == [notes])

            // A pin elsewhere makes `--all` walk instead of evicting the root in one call.
            _ = try await runtime.applyPin(pathString: "notes.txt", request: .keep)
            harness.replica.setMaterialized([link], locationID: location.id)
            let all = try await evictor.evictAll(unpinAll: false)
            #expect(all["refusedCount"] as? Int == 0, "\(all)")

            await #expect(throws: (any Error).self) { try await evictor.evictPath("latest") }
            #expect(Self.evictAttempts(harness, link).isEmpty, "no route offered the link")
            #expect(!Self.lookups(harness).contains(link), "nor looked it up in the mount")
        }

        /// `evict --all` falls back to a walk.
        ///
        /// The one call on the root container is an optimisation and not the contract
        /// (docs/design/eviction.md, "`evict` on demand"). Two measurements say so: with a
        /// pin in place the call meets a kept child and fails as a whole, and for 5-10 s
        /// after an unpin it fails as `NSCocoaErrorDomain` "The file couldn't be opened",
        /// which names no reason, because the system has not re-read the rows whose policy
        /// just changed. Either way `--all` walks the materialized set and evicts the
        /// unkept files one by one, each with the doubling backoff described in
        /// docs/design/writes.md.
        ///
        /// Three arrangements, because the runtime has two ways of not evicting the root:
        /// when it *knows* the call is doomed - a pin is in place, or `--unpin-all` has
        /// just removed one - it does not spend the call, and logs why; when it does not
        /// know, it makes the call, is refused, logs the refusal and walks anyway. The
        /// last two arrangements are the same command refused with the two different
        /// measured errors, and **everything the code does afterwards is identical**,
        /// which is what "logged, never interpreted" means: no branch anywhere reads the
        /// domain, the code or the sentence.
        @Test func evictAllFallsBackToAWalk() async throws {
            let capture = LogCapture()
            capture.install()
            defer { capture.uninstall() }

            let harness = try AgentHarness()
            // The backoff is exercised at its real numbers and costs no real time
            // (docs/design/testing.md).
            harness.clock.autoAdvance = true
            let (location, runtime) = try await Self.evictionTree(harness)

            let (readme, _) = try await runtime.identifier(forPath: "README.txt")
            let (clip, _) = try await runtime.identifier(forPath: "Media/clip.mov")
            let (notes, _) = try await runtime.identifier(forPath: "Documents/notes.txt")
            let (q1, _) = try await runtime.identifier(forPath: "Documents/Reports/q1.txt")
            let (documents, _) = try await runtime.identifier(forPath: "Documents")
            let (reports, _) = try await runtime.identifier(forPath: "Documents/Reports")
            let (media, _) = try await runtime.identifier(forPath: "Media")
            let everything = [readme, clip, notes, q1, documents, reports, media]

            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)

            // 1. A pin is in place: the call on the root container meets a kept child and
            //    fails as a whole.
            _ = try await runtime.applyPin(pathString: "Documents", request: .keep)
            harness.replica.setMaterialized(everything, locationID: location.id)
            // One refusal, of the kind a file gives for a few seconds after its policy
            // changed, then the item goes: the doubling backoff is what carries a
            // still-settling file over.
            harness.replica.refuseEviction(
                identifier: readme, report: Self.justAfterAnUnpinRefusal(), times: 1)
            harness.replica.resetCalls()
            var sleepsSoFar = harness.clock.requestedSleeps.count

            let withAPin = try await evictor.evictAll(unpinAll: false)

            #expect(withAPin["mode"] as? String == "file by file (pins are in place)")
            #expect(
                !Self.evictAttempts(harness, IndexWriter.rootIdentifier).isEmpty == false,
                "the doomed call on the root container is not spent when a pin is in place")
            #expect(withAPin["evicted"] as? Int == 2, "both unkept files")
            #expect(withAPin["keptSkipped"] as? Int == 2, "and neither kept one")
            #expect(withAPin["refusedCount"] as? Int == 0)
            #expect(harness.replica.evictedIdentifiers.contains(readme))
            #expect(harness.replica.evictedIdentifiers.contains(clip))
            #expect(!harness.replica.evictedIdentifiers.contains(notes))
            #expect(!harness.replica.evictedIdentifiers.contains(q1))
            #expect(
                Array(harness.clock.requestedSleeps.dropFirst(sleepsSoFar)) == [0.25],
                "the first backoff step, and the retry took it")

            // 2. Straight after `--unpin-all`: for 5-10 s the system has not re-read the
            //    rows whose policy changed, and the call fails naming no reason.
            harness.replica.refuseEviction(
                identifier: notes, report: Self.justAfterAnUnpinRefusal(), times: 4)
            harness.replica.resetCalls()
            sleepsSoFar = harness.clock.requestedSleeps.count

            let afterUnpinAll = try await evictor.evictAll(unpinAll: true)

            #expect(afterUnpinAll["pinsRemoved"] as? Int == 1)
            #expect(
                afterUnpinAll["mode"] as? String == "file by file (the pins were just removed)")
            #expect(
                Self.evictAttempts(harness, IndexWriter.rootIdentifier).isEmpty,
                "nor is it spent in the window after an unpin")
            #expect(afterUnpinAll["evicted"] as? Int == 2, "what the pin had been keeping")
            #expect(afterUnpinAll["keptSkipped"] as? Int == 0)
            #expect(
                Array(harness.clock.requestedSleeps.dropFirst(sleepsSoFar))
                    == [0.25, 0.5, 1, 2],
                "the doubling backoff, at its real numbers, five attempts after an unpin")
            #expect(try await runtime.pinMarkers().isEmpty, "`--unpin-all` left no marker")

            // 3a. Nothing is pinned any more, so the call *is* made - and refused, the way
            // it is refused while a kept child is still under the container.
            harness.replica.setMaterialized(everything, locationID: location.id)
            harness.replica.refuseEviction(
                identifier: IndexWriter.rootIdentifier, report: Self.rootWithAKeptChildRefusal())
            harness.replica.resetCalls()
            sleepsSoFar = harness.clock.requestedSleeps.count

            let refusedByAKeptChild = try await evictor.evictAll(unpinAll: false)

            #expect(
                refusedByAKeptChild["mode"] as? String
                    == "file by file (the root container was refused)")
            #expect(
                Self.evictAttempts(harness, IndexWriter.rootIdentifier).count == 3,
                "three attempts on the container, then the walk")
            #expect(refusedByAKeptChild["evicted"] as? Int == 4, "every unkept file")
            #expect(
                Array(harness.clock.requestedSleeps.dropFirst(sleepsSoFar)) == [0.25, 0.5, 1])

            // 3b. The same command, refused with the *other* measured error.
            harness.replica.setMaterialized(everything, locationID: location.id)
            harness.replica.refuseEviction(
                identifier: IndexWriter.rootIdentifier, report: Self.justAfterAnUnpinRefusal())
            harness.replica.resetCalls()
            sleepsSoFar = harness.clock.requestedSleeps.count

            let refusedBySettlingRows = try await evictor.evictAll(unpinAll: false)

            #expect(
                Self.evictAttempts(harness, IndexWriter.rootIdentifier).count == 3)
            #expect(
                Array(harness.clock.requestedSleeps.dropFirst(sleepsSoFar)) == [0.25, 0.5, 1])

            // Nothing branches on the error: a different domain, a different code and a
            // different sentence produce a byte-for-byte identical outcome, and the only
            // field that differs is the one that carries the sentence through to the user.
            var keptChild = Self.shape(refusedByAKeptChild)
            var settlingRows = Self.shape(refusedBySettlingRows)
            #expect(keptChild["rootContainerError"] != settlingRows["rootContainerError"])
            keptChild.removeValue(forKey: "rootContainerError")
            settlingRows.removeValue(forKey: "rootContainerError")
            #expect(
                keptChild == settlingRows,
                "the two measured refusals are told apart by nothing in our code")

            // And the failure is logged. On Darwin `Log.*` is `os.Logger`, whose lines go
            // to the unified log and never to a capture (`Logging/LogCapture.swift`), so
            // this half of the assertion is the Linux build's.
            #if !canImport(os)
                let lines = capture.messages(category: Log.Category.agent)
                #expect(
                    lines.contains {
                        $0.contains("a pin is in place") && $0.contains("meets a kept child")
                    })
                #expect(
                    lines.contains {
                        $0.contains("were just removed") && $0.contains("after an unpin")
                    })
                #expect(
                    lines.contains {
                        $0.contains("the root container refused eviction")
                            && $0.contains("nothing is read from it")
                    }, "the refusal reaches the log with its sentence intact")
                #expect(
                    !lines.contains {
                        let text = $0.lowercased()
                        return text.contains("because it is pinned")
                            || text.contains("because it is kept")
                            || text.contains("unsynced")
                    }, "and no line claims to know why it was refused")
            #endif
        }

        /// `-2008` says nothing about why.
        ///
        /// An item with a pending upload and a kept item are both refused
        /// `NSFileProviderErrorNonEvictable` (-2008), never the documented
        /// `NSFileProviderErrorUnsyncedEdits` (-2007), so the eviction loop cannot tell a
        /// pin from a pending write by error code and must not try. The loop's contract is
        /// docs/design/eviction.md's: ignore the refusal, log it, pass the item over and
        /// carry on to the next one; the pass comes round again in five minutes.
        ///
        /// The same rule holds one level up: evicting the **parent directory** of a
        /// pending item fails as `NSCocoaErrorDomain` 4101 with a `libfssync`
        /// `contentVersionMismatch` underneath rather than
        /// `NSFileProviderErrorNonEvictableChildren` (-2006). That is reported verbatim
        /// and likewise not interpreted.
        @Test func theNonEvictableCodeSaysNothingAboutWhy() async throws {
            let harness = try AgentHarness()
            harness.clock.autoAdvance = true
            let (location, runtime) = try await Self.evictionTree(harness)

            let (readme, _) = try await runtime.identifier(forPath: "README.txt")
            let (clip, _) = try await runtime.identifier(forPath: "Media/clip.mov")
            let (notes, _) = try await runtime.identifier(forPath: "Documents/notes.txt")
            let (media, _) = try await runtime.identifier(forPath: "Media")
            for (identifier, name) in [(readme, "readme"), (clip, "clip"), (notes, "notes")] {
                try await Self.fetch(runtime, identifier, into: harness, named: name)
            }
            let fetchedAt = try #require(
                try await runtime.evictionRows(identifiers: [readme]).first?.lastFetch)
            _ = try await runtime.applyPin(pathString: "Documents", request: .keep)

            // `README.txt` has a pending upload; `Documents/notes.txt` is kept. The system
            // answers both with the same dictionary.
            harness.replica.setPending([readme], locationID: location.id)
            harness.replica.refuseEviction(identifier: readme, report: Self.nonEvictableRefusal())
            harness.replica.refuseEviction(identifier: notes, report: Self.nonEvictableRefusal())

            let pendingRefusal = await harness.replica.evict(
                locationID: location.id, identifier: readme)
            let keptRefusal = await harness.replica.evict(
                locationID: location.id, identifier: notes)
            #expect(pendingRefusal["errorCode"] as? Int == -2008)
            #expect(keptRefusal["errorCode"] as? Int == -2008)
            #expect(
                Self.shape(pendingRefusal) == Self.shape(keptRefusal),
                "the two refusals are the same value; -2007 never appears")

            // The bite-proof that the error code says nothing about why: a check reading
            // "a -2008 means the item is kept" out of the error code, injected here as a
            // copy, against the two reports the system really returns. It labels the
            // pending upload exactly as it labels the pin, so any code that reads a pin
            // out of the error code is reading a coin flip.
            func aPinReadOutOfTheErrorCode(_ report: [String: Any]) -> Bool {
                (report["errorCode"] as? Int) == -2008
            }
            #expect(
                aPinReadOutOfTheErrorCode(pendingRefusal)
                    == aPinReadOutOfTheErrorCode(keptRefusal),
                "the old logic cannot tell a pending upload from a pin, so nothing may")

            // The pass: the pending item is refused and passed over, and the loop carries
            // on to the next file.
            harness.replica.setReplicaTimes(
                identifier: readme, atime: fetchedAt, mtime: fetchedAt, locationID: location.id)
            harness.replica.setReplicaTimes(
                identifier: clip, atime: fetchedAt, mtime: fetchedAt + 10,
                locationID: location.id)
            harness.replica.setMaterialized([readme, clip, notes], locationID: location.id)
            harness.replica.resetCalls()

            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)
            await evictor.setTTLOverride(seconds: 60)
            let pass = await evictor.runPass(reason: "non-evictable", now: fetchedAt + 280)

            let attempted = harness.replica.calls.compactMap { call -> String? in
                if case let .evict(_, identifier) = call { return identifier }
                return nil
            }
            #expect(
                attempted == [readme, clip],
                "the refused item is passed over, in order, and the pass continues")
            #expect(pass["evicted"] as? Int == 1)
            #expect(harness.replica.evictedIdentifiers == [clip])
            #expect(pass["skippedKept"] as? Int == 1, "the kept item never reached the system")

            let refused = try #require(pass["refused"] as? [[String: Any]])
            #expect(refused.count == 1)
            #expect(refused[0]["path"] as? String == "README.txt")
            #expect(refused[0]["code"] as? Int == -2008)
            #expect(
                Set(refused[0].keys) == Set(["path", "error", "code"]),
                "the report carries the error and no conclusion drawn from it")

            // Nothing was written to the row: no pin, no kept, and the content is still
            // recorded as downloaded, so the next pass tries again.
            let (_, after) = try await runtime.identifier(forPath: "README.txt")
            #expect(after.pinState == 0, "a -2008 is not a pin")
            #expect(!after.kept)
            #expect(after.lastFetch != nil, "nothing was evicted, so nothing was cleared")

            // The parent directory of a pending item, refused opaquely.
            harness.replica.refuseEviction(
                identifier: media, report: Self.parentOfAPendingItemRefusal())
            let directory = try await evictor.evictPath("Media")
            #expect(directory["evicted"] as? Bool == false)
            #expect(directory["errorDomain"] as? String == "NSCocoaErrorDomain")
            #expect(directory["errorCode"] as? Int == 4101)
            #expect(
                directory["underlyingReason"] as? String == "contentVersionMismatch",
                "the underlying reason is carried through and read by nobody")
            #expect(directory["attempts"] as? Int == 5)
            #expect(
                directory["kept"] == nil && directory["pinned"] == nil,
                "4101 is not turned into a statement about a pin either")
        }

        /// `pins --export` / `pins --import` and the `pins.json` sidecar
        /// (docs/design/pinning.md).
        ///
        /// Driven through the real command handler, because the import is the handler's:
        /// it applies the markers shortest path first, so a pin above an exclusion is
        /// written before the exclusion that setting the pin would otherwise wipe,
        /// because a change to a path clears every explicit state beneath it. What is
        /// asserted is the pinning algebra (docs/design/pinning.md) surviving a round
        /// trip: the exported set is the *smallest* one that produces the effect, an
        /// exclusion nested under a pin comes back nested under it, an import clears
        /// every explicit state beneath a path it sets, and a second import of the same
        /// file changes nothing.
        ///
        /// The markers are the index's, never the sidecar's: `pins.json` is "a write-only
        /// copy for recovery, never read while the index is healthy"
        /// (docs/design/item-index.md), and this asserts it is written and that it
        /// matches - not that anything reads it. No macOS measurement is involved in the
        /// round trip itself; what makes the nested exclusion worth preserving is that an
        /// explicit lazy child was measured overriding an eager ancestor.
        @Test func pinsExportAndImportRoundTrip() async throws {
            let harness = try AgentHarness()
            let added = try await harness.control("debug.fake.add", ["name": "nas", "files": "3"])
            let spareAdded = try await harness.control(
                "debug.fake.add", ["name": "spare", "files": "3"])
            let nasID = try #require(added["id"] as? String)
            _ = try #require(spareAdded["id"] as? String)

            // A pin with an exclusion nested inside it.
            _ = try await harness.control("pin", ["name": "nas", "path": "Documents"])
            _ = try await harness.control("unpin", ["name": "nas", "path": "Documents/Reports"])

            let exported = try await harness.control("pins", ["name": "nas", "export": "true"])
            #expect(
                Self.markerPairs(exported) == [
                    ("Documents", "pinned"), ("Documents/Reports", "excluded"),
                ].map { [$0.0, $0.1] },
                "two markers, and the exclusion is the one under the pin")

            // The smallest marker set in the export: nothing redundant was ever written.
            // The three files under the pin are kept by inheritance and carry no marker of
            // their own.
            let pins = try #require(exported["pins"] as? [[String: Any]])
            #expect(pins.count == 2, "a marker per *change*, not per kept path")

            // The sidecar beside the index holds the same list (docs/design/item-index.md).
            let sidecarURL = try harness.environment.container.pinsURL(locationID: nasID)
            let sidecar = try #require(
                try JSONSerialization.jsonObject(with: try Data(contentsOf: sidecarURL))
                    as? [String: Any])
            #expect(sidecar["location"] as? String == nasID)
            #expect(Self.markerPairs(sidecar) == Self.markerPairs(exported))

            // The round trip: the exported file, imported onto a location with no markers
            // at all, reproduces the set exactly.
            let payload = try Self.json(["pins": pins])
            let imported = try await harness.control(
                "pins", ["name": "spare", "import": payload])
            #expect((imported["failed"] as? [String])?.isEmpty == true)
            #expect((imported["imported"] as? [String])?.count == 2)
            let spare = try await harness.control("pins", ["name": "spare", "export": "true"])
            #expect(
                Self.markerPairs(spare) == Self.markerPairs(exported),
                "the marker set round-trips exactly, exclusions nested under pins included")

            // Importing the same file again is a no-op: the markers already match.
            let again = try await harness.control("pins", ["name": "spare", "import": payload])
            #expect((again["failed"] as? [String])?.isEmpty == true)
            let spareAgain = try await harness.control(
                "pins", ["name": "spare", "export": "true"])
            #expect(
                Self.markerPairs(spareAgain) == Self.markerPairs(exported),
                "idempotent when the file matches what the location already has")

            // A change clears what is beneath it, on import too: a file that sets
            // `Documents` clears every explicit state beneath it, exclusion included,
            // as if nothing below had ever been marked.
            let justThePin = try Self.json(
                ["pins": [["path": "Documents", "state": "pinned"]]])
            _ = try await harness.control("pins", ["name": "spare", "import": justThePin])
            let cleared = try await harness.control("pins", ["name": "spare", "export": "true"])
            #expect(
                Self.markerPairs(cleared) == [["Documents", "pinned"]],
                "the nested exclusion is gone, not merged")

            // The smallest marker change through the handler: "keep this" on the excluded
            // folder inside the still-pinned parent removes the exclusion rather than
            // writing a pin, so the exported set stays the smallest one.
            let smallest = try await harness.control(
                "pin", ["name": "nas", "path": "Documents/Reports"])
            #expect(smallest["situation"] as? String == "exclusionRoot")
            #expect(
                smallest["marker"] as? Int == 0,
                "the exclusion is removed; no pin is written inside a kept subtree")
            let afterward = try await harness.control("pins", ["name": "nas", "export": "true"])
            #expect(Self.markerPairs(afterward) == [["Documents", "pinned"]])
        }

        /// The agent's own `stat` under `~/Library/CloudStorage` is allowed.
        ///
        /// Measured on macOS 26.4, 2026-09-04: a launchd agent's `stat` and `open` under
        /// its **own** domain's mount draw no TCC prompt and no `EPERM`. `tccd` denies the
        /// agent `kTCCServiceSystemPolicyAllFiles`, which it does not need, and then
        /// allows the access as `kTCCServiceFileProviderDomain` with our own domain as the
        /// indirect object, silently. The rule in the model is therefore a **no-op**: the
        /// TTL loop's `getUserVisibleURL` and the `lstat` behind it just work, and
        /// `sshdrive doctor` carries no line for it (docs/design/eviction.md).
        ///
        /// **Confidence.** TCC cannot be modelled: it is a VM-only measurement
        /// (`docs/design/testing.md`), so nothing here proves what macOS does - the
        /// measurement in docs/quirks/macos.md does, and a new macOS release is a new
        /// column in that table, not a new test. What this scenario defends is the half we
        /// control: that our code does not *add* a guard, a permission probe, a prompt
        /// path or a fallback around an access that is not gated. The second half asks the
        /// counterfactual - what if the rule changed? - through `FakeReplica`'s scripted
        /// denial, purely to pin down the answer the code already gives: the `stat` is
        /// absent, so the TTL is decided from the index's own `last_fetch` and mtime, and
        /// the pin's replica lookup reports the error and leaves the markers alone.
        /// Neither is a claim about macOS.
        @Test func theAgentsOwnStatUnderItsMountIsNotGated() async throws {
            let harness = try AgentHarness()
            let (location, runtime) = try await Self.evictionTree(harness)
            let (readme, _) = try await runtime.identifier(forPath: "README.txt")
            let (clip, _) = try await runtime.identifier(forPath: "Media/clip.mov")
            for (identifier, name) in [(readme, "readme"), (clip, "clip")] {
                try await Self.fetch(runtime, identifier, into: harness, named: name)
            }
            let fetchedAt = try #require(
                try await runtime.evictionRows(identifiers: [readme]).first?.lastFetch)
            for identifier in [readme, clip] {
                harness.replica.setReplicaTimes(
                    identifier: identifier, atime: fetchedAt + 257, mtime: fetchedAt,
                    locationID: location.id)
            }

            // The mount is the domain's own, under `~/Library/CloudStorage`.
            #expect(harness.replica.mountRoot.lastPathComponent == "CloudStorage")
            let url = try await harness.environment.replica.userVisibleURL(
                locationID: location.id, identifier: readme)
            #expect(url.path.hasPrefix(harness.replica.mountRoot.path))

            harness.replica.setMaterialized([readme], locationID: location.id)
            harness.replica.resetCalls()
            let evictor = CacheEvictor(
                locationID: location.id, runtime: runtime, ttl: .oneHour,
                environment: harness.environment)
            await evictor.setTTLOverride(seconds: 60)
            let pass = await evictor.runPass(reason: "own mount", now: fetchedAt + 280)

            #expect(pass["evicted"] as? Int == 1, "the loop reaches its own mount")
            #expect(
                Self.lookups(harness).count == 1,
                "one lookup, with no permission probe in front of it and no retry behind it - the access is not gated, so there is nothing to guard")

            // The whole conversation with the system, for one candidate, is the
            // enumerator, the lookup and the eviction - in that order and with nothing
            // else in it. No pre-flight probe, no permission request, no second path for
            // a denial, which is also why `sshdrive doctor` carries no line for this and
            // why there is nothing for a user to grant (docs/design/eviction.md).
            #expect(
                harness.replica.calls.map(Self.name(of:))
                    == ["materialized", "userVisibleURL", "evict"],
                "an ungated access, with nothing wrapped around it")

            // The counterfactual. If the rule ever changed, this is the answer the code
            // already has - and it is not a prompt, a probe or a retry.
            harness.replica.setTCCDenial(true)
            harness.replica.setMaterialized([clip], locationID: location.id)
            harness.replica.resetCalls()
            let denied = await evictor.runPass(reason: "access denied", now: fetchedAt + 280)
            #expect(
                denied["evicted"] as? Int == 1,
                "the TTL falls back to the index's own last_fetch and mtime, which is the same answer the loop gives for a file the system has not written yet")
            #expect(
                Self.lookups(harness).count == 1,
                "one attempt, swallowed; the loop does not re-ask or escalate")
            #expect(harness.replica.evictedIdentifiers == [readme, clip])

            // The replica lookup that ends a pin (docs/design/pinning.md, "Store the
            // pin") under the same denial: reported, and the markers - which are the
            // index's, not the system's - are written regardless.
            let report = try await runtime.applyPin(pathString: "Media", request: .keep)
            #expect(report["changed"] as? Bool == true)
            let (_, mediaRow) = try await runtime.identifier(forPath: "Media")
            #expect(mediaRow.kept, "the pin is the index's; the lookup is only what starts the download")
            let lookup = await harness.environment.replica.lookUpInReplica(
                locationID: location.id, identifier: mediaRow.identifier)
            #expect(lookup["errorDomain"] as? String == NSPOSIXErrorDomain)
            #expect(lookup["errorCode"] as? Int == Int(EPERM))
            #expect(lookup["lstat"] == nil, "the stat never happened, and nothing pretends it did")

            // Back to the measured world.
            harness.replica.setTCCDenial(false)
            let times = harness.environment.replica.replicaTimes(url: url)
            #expect(times?.mtime == fetchedAt)
        }

        // MARK: Deleting a pinned item takes its pin

        /// A pinned item deleted by any route takes its marker, its roots and its line in
        /// `pins.json` with it, and a path created again in its place is a new item that
        /// nothing keeps.
        ///
        /// The marker is a column of the item's row (docs/design/pinning.md), so it goes
        /// wherever the row goes. What has to go with it is what is derived from it outside
        /// the row: the root set's `pinned` and `holdsPin` reasons, read from the markers
        /// each time the set is built, and `pins.json`, the recovery copy a restore reads
        /// the markers back from (docs/design/item-index.md). Left stale, a restore would
        /// pin whatever is created at that path next. There are no tombstones, so the path
        /// created again is a new identifier with no marker.
        ///
        /// Every route a deletion takes into the index, for a pinned file and for a pinned
        /// directory with a file in it: the extension's `deleteItem`, a tier 0 listing, a
        /// sweep hit on the directory it was in, a helper `delete` event, the guard holding
        /// a pending item until `accept-deletions`, and a reconnect's catch-up sweep.
        @Test func deletingAPinnedItemTakesItsPin() async throws {
            for target in ["Documents/Reports/report-000.txt", "Media/Photos"] {
                for route in DeletionRoute.allCases {
                    try await Self.deletePinned(target, by: route)
                }
            }
        }

        /// The ways a deletion reaches the index.
        enum DeletionRoute: String, CaseIterable {
            /// The user deletes it in Finder: the extension's `deleteItem`.
            case finder
            /// Deleted on the server, and a tier 0 listing of its directory finds it gone.
            case poll
            /// Deleted on the server, and a sweep reports the directory it was in.
            case sweep
            /// Deleted on the server, and the helper reports a `delete` event for it.
            case helper
            /// Deleted on the server while the system lists it as pending: the guard holds
            /// the deletion and `accept-deletions` applies it.
            case acceptDeletions
            /// Deleted on the server, and a reconnect's catch-up sweep finds it gone.
            case catchUp
        }

        /// One target and one deletion route of `deletingAPinnedItemTakesItsPin`, on
        /// a location of its own.
        static func deletePinned(_ target: String, by route: DeletionRoute) async throws {
            let what = "deleting pinned \(target) by \(route.rawValue)"
            let harness = try AgentHarness()
            let (id, runtime) = try await Self.pinnedTree(harness)
            _ = try await harness.control("pin", ["name": "nas", "path": target])
            // Lists what the pin did not, so the cycles below start from a quiet index.
            _ = await runtime.runPollCycle(fullSweep: true)
            let path = try RelativePath(string: target)
            let (identifier, row) = try await runtime.identifier(forPath: target)
            #expect(row.pinState == 1, "\(what): pinned")
            let gone = FakeMutation.delete(path: path, recursive: true)

            switch route {
            case .finder:
                try await runtime.deleteItem(identifier: identifier, recursive: true)
            case .poll:
                _ = try await runtime.applyFakeMutation(gone)
                let cycle = await runtime.runPollCycle(fullSweep: false)
                #expect(cycle.deleted > 0 && cycle.errors.isEmpty, "\(what): \(cycle.errors)")
            case .sweep:
                _ = try await runtime.applyFakeMutation(gone)
                let directory = Data("./".utf8) + (path.parent ?? .root).bytes
                let hits = await runtime.applySweepHits([SweepHit(path: directory, type: "d")])
                #expect(hits.deleted > 0 && hits.errors.isEmpty, "\(what): \(hits.errors)")
            case .helper:
                _ = try await runtime.applyFakeMutation(gone)
                var event = HelperEvent(kind: .delete)
                event.path = path.bytes
                let events = await runtime.applyHelperEvents([event])
                #expect(events.deleted > 0 && events.errors.isEmpty, "\(what): \(events.errors)")
            case .acceptDeletions:
                await runtime.setPendingPaths([path.bytes])
                _ = try await runtime.applyFakeMutation(gone)
                let cycle = await runtime.runPollCycle(fullSweep: false)
                #expect(cycle.held == 1, "\(what): a pending item's deletion is held")
                #expect(
                    try await runtime.pinMarkers().pinRoots == [path.bytes],
                    "\(what): and keeps its pin while it is held")
                let applied = try await runtime.acceptDeletions(pathString: target)
                #expect(applied == 1)
            case .catchUp:
                await runtime.setCatchUpSweep(enabled: true)
                let changes = try await runtime.applyFakeMutation(gone)
                #expect(changes > 0, "\(what): the catch-up sweep found it gone")
            }

            // The row and its marker went together.
            #expect((try? await runtime.identifier(forPath: target)) == nil, "\(what): the row")
            #expect(try await runtime.pinMarkers().pinRoots.isEmpty, "\(what): the marker")
            // The root set reads the markers, so nothing is left there for the pin, and no
            // stored root outlives the row.
            let set = try await runtime.currentRootSet()
            #expect(
                set.entries.allSatisfy { $0.reasons.isDisjoint(with: [.pinned, .holdsPin]) },
                "\(what): no root is left for the pin: \(set.entries.map(\.reasons))")
            #expect(
                !(try await runtime.dumpRoots()).contains { $0.path == path.bytes },
                "\(what): no stored root at the path")
            let sidecar = try JSONSerialization.jsonObject(
                with: try Data(
                    contentsOf: try harness.environment.container.pinsURL(locationID: id)))
            #expect(
                Self.markerPairs(sidecar as? [String: Any] ?? [:]).isEmpty,
                "\(what): pins.json was rewritten without it")

            // Nothing lists what is gone. The Finder route deletes over SFTP, which moves
            // the mtime of the directory the item was in. A row holds whole seconds, so when
            // the deletion falls in another second than the directory's last change, the
            // next listing of its parent rewrites the directory's row, as it would after a
            // change made on the server. The fake's own mutations move no directory's mtime,
            // so on every other route the cycle changes nothing.
            let directory = try #require(row.parent)
            let before = try await Self.rowsByIdentifier(runtime)
            let idle = await runtime.runPollCycle(fullSweep: false)
            let after = try await Self.rowsByIdentifier(runtime)
            #expect(
                idle.deleted == 0 && idle.held == 0 && idle.released == 0 && idle.errors.isEmpty,
                "\(what): \(idle.errors)")
            #expect(Set(after.keys) == Set(before.keys), "\(what): no row comes or goes")
            let rewritten = Set(after.keys.filter { after[$0] != before[$0] })
            let rewrittenPaths = rewritten.compactMap { after[$0] }
                .map { String(decoding: $0.path, as: UTF8.self) }
            #expect(
                rewritten.isSubset(of: route == .finder ? [directory] : []),
                "\(what): rewrote \(rewrittenPaths)")
            #expect(idle.changed == rewritten.count, "\(what): and reports what it rewrote")

            // Created again on the server: a new item, kept by nothing.
            await runtime.setCatchUpSweep(enabled: false)
            _ = try await runtime.applyFakeMutation(
                row.type == "directory"
                    ? .createDirectory(path: path, mode: 0o755)
                    : .createFile(path: path, contents: Data("again\n".utf8), mode: 0o644))
            _ = try await runtime.materializeAncestors(of: path)
            let (again, fresh) = try await runtime.identifier(forPath: target)
            #expect(again != identifier, "\(what): a new identifier")
            #expect(fresh.pinState == 0 && !fresh.kept, "\(what): nothing keeps the new item")
            await harness.manager.dropRuntime(locationID: id)
        }

        // MARK: A stored `pinned` root is dropped when the agent starts

        /// An index that stores a `pinned` root for every pin, as one written by 0.1.17 or
        /// earlier does, starts with no root the markers do not give: the stored row goes,
        /// a pinned file is watched through the directory it sits in, and nothing reads the
        /// file as a directory.
        ///
        /// The pin reasons are read from `pin_state` whenever the set is built, and the
        /// `roots` table holds `materialized` and `viewed` only (docs/design/root-set.md).
        /// A stored `pinned` row read as a reason makes its file a recursive root, which
        /// the sweep and the helper take as a directory to walk, and a tier 0 listing that
        /// reads the file as a directory is refused on every cycle it is due (`… is no
        /// longer a directory (file); refusing to descend`). For a file deleted in Finder
        /// the stored row outlives the item and the marker it stood for, because the
        /// deletion took those and not the root.
        ///
        /// The index has the shape of a real install's: the location root, `docs`, `local`
        /// with a directory and a PDF in it, and `node_modules` with two directories under
        /// it, every directory `viewed` and all but `docs` holding a downloaded file. The
        /// PDF was pinned. In the first case it has been deleted in Finder since, which
        /// left its `pinned` row and nothing else; in the second it is still there and
        /// still pinned. The agent is started on that index through `DomainManager`, and
        /// its first cycle, the full pass every start runs, is the one under test.
        @Test func aStoredPinnedRootIsDroppedWhenTheAgentStarts() async throws {
            for pdfOnServer in [false, true] {
                try await Self.startOnAStoredPinRoot(pdfOnServer: pdfOnServer)
            }
        }

        /// A pinned directory's refused listing is retried when the subdirectory changes.
        ///
        /// A pin makes the system list each directory beneath it that it has never
        /// enumerated, and a listing of a subdirectory the account cannot read fails
        /// `.cannotSynchronize`, which the system holds until the provider signals
        /// that error resolved. The pending set lists the subdirectory as a download
        /// with no error at all (both measured on macOS 27.2, 2026-12-08). The cycle
        /// that sees the subdirectory change signals, and once it is readable the
        /// retried listing brings in what it holds; a cycle that changed nothing near
        /// it signals nothing.
        @Test func aPinnedDirectorysRefusedListingIsRetried() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let sub = try RelativePath(string: "Pinned/sub")
            for directory in ["Pinned", "Pinned/sub"] {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "Pinned/sub/b.txt"), contents: Data("b".utf8),
                    mode: 0o644))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (pinned, _) = try await runtime.identifier(forPath: "Pinned")
            _ = try await runtime.enumerateItems(container: pinned, pageToken: nil)
            let (subID, _) = try await runtime.identifier(forPath: "Pinned/sub")
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            _ = await detector.runCycle()

            // `chmod a-r Pinned/sub`, and then the pin: its eager listing of `sub` fails.
            try await fake.apply(.chmod(path: sub, mode: 0o311))
            await fake.refuseListing(of: [sub])
            _ = try await runtime.applyPin(pathString: "Pinned", request: .keep)
            let list: FakeReplica.Retry = {
                (try? await runtime.enumerateItems(container: subID, pageToken: nil)) != nil
            }
            #expect(await !list(), "the listing is refused")
            harness.replica.setPendingItems(
                [
                    PendingItem(
                        identifier: subID, parentIdentifier: pinned, isUploading: false,
                        isDownloading: true)
                ],
                locationID: location.id)
            harness.replica.throttle(subID, locationID: location.id, retry: list)

            // The cycle that finds the `chmod a-r` signals; the retried listing is refused
            // again.
            _ = await detector.runCycle()
            #expect(harness.replica.cannotSynchronizeResolvedCount == 1, "sub changed")
            #expect(harness.replica.throttledIdentifiers(locationID: location.id) == [subID])
            _ = await detector.runCycle()
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 1,
                "a cycle that changed nothing near it sends nothing")
            #expect(
                (try? await runtime.identifier(forPath: "Pinned/sub/b.txt")) == nil,
                "nothing under sub is known")

            // `chmod a+r Pinned/sub`: the next cycle signals and the listing goes through.
            await fake.refuseListing(of: [])
            try await fake.apply(.chmod(path: sub, mode: 0o755))
            let application = await detector.runCycle()
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(harness.replica.cannotSynchronizeResolvedCount == 2)
            #expect(harness.replica.cannotSynchronizeRetries == [subID, subID])
            #expect(harness.replica.throttledIdentifiers(locationID: location.id).isEmpty)
            #expect(
                (try? await runtime.identifier(forPath: "Pinned/sub/b.txt")) != nil,
                "the listing brought in what sub holds")
        }

        /// The same refusal where the subdirectory's row never shows it: the `chmod a-r`
        /// came between the parent's listing and the pin, or the server refuses for a
        /// reason the mode does not carry, such as an ACL. Once the listing goes through,
        /// neither the subdirectory's row nor its parent's moves; what changes is what
        /// the subdirectory holds, and a change to what a directory holds is a change to
        /// the directory.
        @Test func aRefusedListingTheRowDoesNotShowIsRetriedOnceItGoesThrough() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let sub = try RelativePath(string: "Pinned/sub")
            for directory in ["Pinned", "Pinned/sub"] {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "Pinned/sub/b.txt"), contents: Data("b".utf8),
                    mode: 0o644))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (pinned, _) = try await runtime.identifier(forPath: "Pinned")
            _ = try await runtime.enumerateItems(container: pinned, pageToken: nil)
            let (subID, _) = try await runtime.identifier(forPath: "Pinned/sub")
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            _ = await detector.runCycle()

            await fake.refuseListing(of: [sub])
            _ = try await runtime.applyPin(pathString: "Pinned", request: .keep)
            let list: FakeReplica.Retry = {
                (try? await runtime.enumerateItems(container: subID, pageToken: nil)) != nil
            }
            #expect(await !list(), "the listing is refused")
            harness.replica.setPendingItems(
                [
                    PendingItem(
                        identifier: subID, parentIdentifier: pinned, isUploading: false,
                        isDownloading: true)
                ],
                locationID: location.id)
            harness.replica.throttle(subID, locationID: location.id, retry: list)

            let quiet = await detector.runCycle()
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 0,
                "nothing changed near sub: \(quiet.changedIdentifiers)")
            let (_, before) = try await runtime.identifier(forPath: "Pinned/sub")

            await fake.refuseListing(of: [])
            let application = await detector.runCycle()
            #expect(application.errors.isEmpty, "\(application.errors)")
            let (_, after) = try await runtime.identifier(forPath: "Pinned/sub")
            #expect(after.metadataVersion == before.metadataVersion, "sub's row is as it was")
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 1,
                "what sub holds changed: \(application.changedIdentifiers)")
            #expect(harness.replica.cannotSynchronizeRetries == [subID])
            #expect(harness.replica.throttledIdentifiers(locationID: location.id).isEmpty)
        }

        /// One case of `aStoredPinnedRootIsDroppedWhenTheAgentStarts`, on a location of
        /// its own. With `pdfOnServer` false the PDF was deleted in Finder: no row, no
        /// marker, and the stored root left behind.
        static func startOnAStoredPinRoot(pdfOnServer: Bool) async throws {
            let what = pdfOnServer
                ? "stored pin root, pinned file" : "stored pin root, pinned file deleted in Finder"
            let pdf = "local/report.pdf"
            let directories = [
                "docs", "local", "local/build", "node_modules", "node_modules/.bin",
                "node_modules/@scope",
            ]
            // One downloaded file in every directory but `docs`.
            let downloaded = [
                "package.json", "local/notes.txt", "local/build/run.log",
                "node_modules/.package-lock.json", "node_modules/.bin/tsc",
                "node_modules/@scope/index.js",
            ]
            let harness = try AgentHarness()
            let server = FakeTransport(root: "/srv/fake")
            for directory in directories {
                try await server.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            for file in downloaded + ["docs/README.md", pdf] {
                try await server.apply(
                    .createFile(
                        path: try RelativePath(string: file), contents: Data("\(file)\n".utf8),
                        mode: 0o644))
            }
            let location = try await harness.addLocation(
                nickname: "app", backend: .sftp, remotePath: server.root)

            // The index as that version left it: every directory listed, the PDF pinned
            // and, in the first case, deleted in Finder, and the `pinned` root it stored
            // for the pin.
            let seeding = try harness.makeRuntime(location: location, transport: server)
            try await seeding.start()
            _ = await seeding.probeRenameSemantics()
            _ = try await seeding.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in directories {
                let (identifier, _) = try await seeding.identifier(forPath: directory)
                _ = try await seeding.enumerateItems(container: identifier, pageToken: nil)
            }
            var materialized: [String] = []
            for file in downloaded {
                materialized.append(try await seeding.identifier(forPath: file).identifier)
            }
            _ = try await seeding.applyPin(pathString: pdf, request: .keep)
            let (pdfIdentifier, _) = try await seeding.identifier(forPath: pdf)
            if pdfOnServer {
                materialized.append(pdfIdentifier)
            } else {
                try await seeding.deleteItem(identifier: pdfIdentifier, recursive: false)
            }
            harness.replica.setMaterialized(materialized, locationID: location.id)
            do {
                let index = try harness.indexWriter(locationID: location.id)
                for directory in [""] + directories where directory != "docs" {
                    try index.addRoot(path: Data(directory.utf8), reason: "materialized")
                }
                try index.addRoot(path: Data(pdf.utf8), reason: "pinned")
                #expect(
                    try index.rootRows().contains {
                        $0.path == Data(pdf.utf8) && $0.reason == "pinned"
                    }, "\(what): the index starts with the stored root")
            }

            // The agent starts on it. Its first cycle is a full pass over the root set.
            let capture = LogCapture()
            capture.install()
            defer { capture.uninstall() }
            let recorder = PathRecordingTransport(server)
            harness.launcher.transportFactory = { _ in recorder }
            let runtime = try await harness.manager.runtime(for: location)
            let detector = try #require(await harness.manager.detector(locationID: location.id))
            await harness.settle { (await detector.status()["cycles"] as? Int ?? 0) >= 1 }
            await harness.quiesceConnects()
            await detector.stop()
            let first = await detector.status()
            #expect((first["cycles"] as? Int ?? 0) >= 1, "\(what): the first cycle ran")
            #expect(
                (first["lastCycle"] as? [String: Any])?["errors"] == nil,
                "\(what): \(first["lastCycle"] ?? "no cycle")")

            // The stored root is gone, and what is stored is `materialized` and `viewed`.
            let stored = try await runtime.dumpRoots()
            #expect(
                !stored.contains { $0.path == Data(pdf.utf8) }, "\(what): the stored root is gone")
            #expect(
                stored.allSatisfy { $0.reason == "materialized" || $0.reason == "viewed" },
                "\(what): \(stored.map(\.reason))")

            // The PDF is not a root. Its directory is, for the reasons it has, and the pin
            // adds `holdsPin` while the PDF is there and pinned.
            let report = try await harness.control("debug.roots", ["name": "app"])
            var roots: [String: [String: Any]] = [:]
            for root in report["roots"] as? [[String: Any]] ?? [] {
                roots[root["path"] as? String ?? ""] = root
            }
            #expect(roots[pdf] == nil, "\(what): the PDF is not a root")
            #expect(
                Set(roots.keys) == Set([""] + directories),
                "\(what): every directory and nothing else: \(roots.keys.sorted())")
            #expect(
                roots["local"]?["reasons"] as? [String]
                    == (pdfOnServer
                        ? ["holdsPin", "materialized", "viewed"] : ["materialized", "viewed"]),
                "\(what): \(roots["local"]?["reasons"] ?? "no root at local")")
            #expect(roots["local"]?["watch"] as? String == "shallow")
            let split = try await runtime.currentRootSet().sweepRoots()
            #expect(split.recursive.isEmpty, "\(what): no recursive root: \(split.recursive)")
            #expect(Set(split.shallow) == Set(([""] + directories).map { Data($0.utf8) }))
            #expect(
                try await runtime.pinMarkers().pinRoots == (pdfOnServer ? [Data(pdf.utf8)] : []),
                "\(what): the marker is as it was")

            // Nothing read the PDF's path, and its directory was listed.
            let touched = await recorder.paths
            let listed = await recorder.listed
            #expect(!touched.contains(pdf), "\(what): nothing listed or stat'd the PDF")
            #expect(listed.contains("local"), "\(what): \(listed)")

            // Idle cycles find nothing, refuse nothing and write no anchor.
            let quiet = try await runtime.currentSequence()
            for _ in 0 ..< 2 {
                let idle = await detector.runCycle()
                #expect(idle.isEmpty && idle.errors.isEmpty, "\(what): \(idle.errors)")
            }
            #expect(
                try await runtime.currentSequence() == quiet,
                "\(what): no anchor while nothing changed")
            #expect(!(await recorder.paths).contains(pdf))

            // On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture
            // (`Logging/LogCapture.swift`), so this half is the Linux build's.
            #if !canImport(os)
                let refusals = capture.messages(category: Log.Category.agent).filter {
                    $0.contains("report.pdf") && $0.contains("no longer a directory")
                }
                #expect(refusals.isEmpty, "\(what): \(refusals)")
            #endif

            await harness.manager.dropRuntime(locationID: location.id)
        }

        // MARK: What the scenarios above stage

        /// A pending upload and a kept item are refused with **this** value, and -2007
        /// never appears.
        static func nonEvictableRefusal() -> [String: Any] {
            [
                "errorDomain": "NSFileProviderErrorDomain",
                "errorCode": -2008,
                "errorDescription": "The item could not be evicted.",
            ]
        }

        /// The parent directory of a pending item, refused as `NSCocoaErrorDomain`
        /// 4101 with a `libfssync` reason underneath - not -2006.
        static func parentOfAPendingItemRefusal() -> [String: Any] {
            [
                "errorDomain": "NSCocoaErrorDomain",
                "errorCode": 4101,
                "errorDescription": "Couldn't communicate with a helper application.",
                "underlyingDomain": "libfssync.VFSFileTree.ItemNotFoundReason",
                "underlyingCode": 5,
                "underlyingReason": "contentVersionMismatch",
            ]
        }

        /// The root container meets a kept child and fails as a whole. The measurement
        /// records the behaviour and not a code - -2006 is what the system reserves for
        /// a child that refuses - which is exactly why nothing reads one.
        static func rootWithAKeptChildRefusal() -> [String: Any] {
            [
                "errorDomain": "NSFileProviderErrorDomain",
                "errorCode": -2006,
                "errorDescription": "The item could not be evicted because of its children.",
            ]
        }

        /// For 5-10 s after an unpin, `NSCocoaErrorDomain` "The file couldn't be opened",
        /// naming no reason at all.
        static func justAfterAnUnpinRefusal() -> [String: Any] {
            [
                "errorDomain": "NSCocoaErrorDomain",
                "errorCode": 256,
                "errorDescription": "The file couldn't be opened.",
            ]
        }

        /// A report as a comparable value, so two runs can be asserted identical without
        /// caring what type each field happens to be.
        static func shape(_ report: [String: Any]) -> [String: String] {
            report.mapValues { "\($0)" }
        }

        static func evictAttempts(_ harness: AgentHarness, _ identifier: String) -> [String] {
            harness.replica.calls.compactMap { call in
                if case let .evict(_, asked) = call, asked == identifier { return asked }
                return nil
            }
        }

        /// A call named the way the assertions above spell it.
        static func name(of call: FakeReplica.Call) -> String {
            switch call {
            case .domains: return "domains"
            case .addDomain: return "addDomain"
            case .removeDomain: return "removeDomain"
            case .disconnect: return "disconnect"
            case .reconnect: return "reconnect"
            case .signalEnumerator: return "signalEnumerator"
            case .signalErrorResolved: return "signalErrorResolved"
            case .signalCannotSynchronizeResolved: return "signalCannotSynchronizeResolved"
            case .materialized: return "materialized"
            case .pending: return "pending"
            case .evict: return "evict"
            case .userVisibleURL: return "userVisibleURL"
            case .identifierForFile: return "identifierForFile"
            case .stabilize: return "stabilize"
            case .testingOperations: return "testingOperations"
            }
        }

        static func lookups(_ harness: AgentHarness) -> [String] {
            harness.replica.calls.compactMap { call in
                if case let .userVisibleURL(_, identifier) = call { return identifier }
                return nil
            }
        }

        /// Every row of the index, by identifier.
        static func rowsByIdentifier(_ runtime: LocationRuntime) async throws -> [String: IndexItem] {
            Dictionary(uniqueKeysWithValues: try await runtime.dumpIndex().map { ($0.identifier, $0) })
        }

        /// `[[path, state], …]`, sorted, from anything that carries a `pins` array - the
        /// export, the sidecar, or a hand-written file.
        static func markerPairs(_ payload: [String: Any]) -> [[String]] {
            ((payload["pins"] as? [[String: Any]]) ?? [])
                .map { [$0["path"] as? String ?? "", $0["state"] as? String ?? ""] }
                .sorted { $0.lexicographicallyPrecedes($1) }
        }

        static func json(_ object: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }

        /// One materialized file, so the row has a `last_fetch` for the TTL to measure
        /// from.
        static func fetch(
            _ runtime: LocationRuntime, _ identifier: String, into harness: AgentHarness,
            named: String
        ) async throws {
            let destination = harness.container.appendingPathComponent("\(named).tmp")
            _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destination)
            _ = try await runtime.fetchContents(
                identifier: identifier, into: handle, transferID: named, kind: .foreground)
            try? handle.close()
        }

        /// `README.txt`, `Media/clip.mov`, `Documents/notes.txt` and
        /// `Documents/Reports/q1.txt`, every directory listed: two files a pin on
        /// `Documents` keeps and two it does not.
        static func evictionTree(_ harness: AgentHarness) async throws -> (Location, LocationRuntime) {
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            for directory in ["Documents", "Documents/Reports", "Media"] {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            for (path, body) in [
                ("README.txt", "readme"), ("Media/clip.mov", "clip"),
                ("Documents/notes.txt", "notes"), ("Documents/Reports/q1.txt", "q1"),
            ] {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: path), contents: Data(body.utf8),
                        mode: 0o644))
            }
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in ["Documents", "Documents/Reports", "Media"] {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            return (location, runtime)
        }

        /// `debug.fake.add` with two files in `Documents/Reports` and a
        /// `Media/Photos/p1.jpg` beside them, with the change detector stopped and the
        /// catch-up sweep off, so nothing lists the location but the scenario. Only the
        /// location root is `viewed`.
        static func pinnedTree(_ harness: AgentHarness) async throws
            -> (id: String, runtime: LocationRuntime)
        {
            let added = try await harness.control("debug.fake.add", ["name": "nas", "files": "2"])
            let id = try #require(added["id"] as? String)
            let detector = await harness.manager.detector(locationID: id)
            await detector?.stop()
            let runtime = try await harness.manager.runtime(domainIdentifier: id)
            await runtime.setCatchUpSweep(enabled: false)
            _ = try await runtime.applyFakeMutation(
                .createDirectory(path: try RelativePath(string: "Media/Photos"), mode: 0o755))
            _ = try await runtime.applyFakeMutation(
                .createFile(
                    path: try RelativePath(string: "Media/Photos/p1.jpg"),
                    contents: Data("p1".utf8), mode: 0o644))
            return (id, runtime)
        }
    }
}

/// The fake server, with every `lstat` and `readdir` recorded by path, for a scenario
/// that checks which paths the agent asked about. Everything is forwarded unchanged
/// except the listings a scenario refuses (`refuseListing`).
actor PathRecordingTransport: SFTPTransport {
    private let inner: FakeTransport
    /// Every path `lstat`ed or `readdir`ed, in the order asked, as index paths ("" is
    /// the location root).
    private(set) var paths: [String] = []
    /// The `readdir`s alone.
    private(set) var listed: [String] = []
    /// The listings answered with an error instead, by index path.
    private var refusals: [String: any Error] = [:]
    /// Set by a refusal that is `.connectionLost`. Every `lstat` and `readdir` after it
    /// fails `.noConnection`, as a transport whose connection has gone fails them until
    /// the reconnect.
    private var connectionGone = false

    init(_ inner: FakeTransport) { self.inner = inner }

    /// Answer the listing of `path` with `error` from now on; nil lists it again.
    func refuseListing(of path: String, with error: SFTPError?) { refusals[path] = error }

    /// Answer the listing of `path` with an error that is not the wire's: one the agent
    /// raises itself, which reaches the listing's caller as it is rather than through
    /// `LocationRuntime.mapped`.
    func refuseListing(of path: String, withError error: any Error) { refusals[path] = error }

    /// The connection is back: requests reach the server again.
    func reconnect() { connectionGone = false }

    /// Drops every path recorded so far.
    func forget() {
        paths.removeAll()
        listed.removeAll()
    }

    var extensions: SFTPServerExtensions {
        get async { await inner.extensions }
    }

    func realpath(_ path: RelativePath) async throws -> String { try await inner.realpath(path) }

    func lstat(_ path: RelativePath) async throws -> SFTPFileAttributes {
        paths.append(path.description)
        if connectionGone { throw SFTPError.noConnection }
        return try await inner.lstat(path)
    }

    func readdir(_ path: RelativePath) async throws -> [SFTPDirectoryEntry] {
        paths.append(path.description)
        listed.append(path.description)
        if connectionGone { throw SFTPError.noConnection }
        if let refusal = refusals[path.description] {
            if (refusal as? SFTPError) == .connectionLost { connectionGone = true }
            throw refusal
        }
        return try await inner.readdir(path)
    }

    func read(_ path: RelativePath, offset: UInt64, length: Int?) async throws -> Data {
        try await inner.read(path, offset: offset, length: length)
    }

    func write(_ path: RelativePath, contents: Data, mode: UInt32) async throws {
        try await inner.write(path, contents: contents, mode: mode)
    }

    func writeExclusive(
        _ path: RelativePath, mode: UInt32, window: Int,
        source: @Sendable @escaping () throws -> Data,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try await inner.writeExclusive(
            path, mode: mode, window: window, source: source, progress: progress)
    }

    func mkdir(_ path: RelativePath, mode: UInt32) async throws {
        try await inner.mkdir(path, mode: mode)
    }

    func remove(_ path: RelativePath) async throws { try await inner.remove(path) }

    func rmdir(_ path: RelativePath) async throws { try await inner.rmdir(path) }

    func rename(_ source: RelativePath, to destination: RelativePath) async throws {
        try await inner.rename(source, to: destination)
    }

    func posixRename(_ source: RelativePath, to destination: RelativePath) async throws {
        try await inner.posixRename(source, to: destination)
    }

    func setstat(_ path: RelativePath, mode: UInt32?, mtime: Int64?) async throws {
        try await inner.setstat(path, mode: mode, mtime: mtime)
    }

    func symlink(target: String, at path: RelativePath) async throws {
        try await inner.symlink(target: target, at: path)
    }

    func readlink(_ path: RelativePath) async throws -> String { try await inner.readlink(path) }

    func statvfs(_ path: RelativePath) async throws -> SFTPFilesystemStats {
        try await inner.statvfs(path)
    }
}

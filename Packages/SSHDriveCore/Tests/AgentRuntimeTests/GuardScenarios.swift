import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import ProviderCore
import SFTP
import ServerModel
import Testing
import XPCProtocols

/// Suite D's guard half on the agent's side (`docs/design/testing.md` section 5).
extension AgentScenarios {

    @Suite struct GuardScenarios {

        /// **D5** - the guard holds pending items and their ancestors.
        ///
        /// 40 files, 30 deleted, and a pending edit inside a *different* directory that the
        /// same listing says has gone. Both halves of the mass-deletion guard
        /// (docs/design/change-detection.md) fire: the 30 are held in bulk, and the directory
        /// holding the pending edit is held **as an ancestor**, because a listing infers the
        /// deletion of the directory and not of the file inside it. Matching pending paths
        /// exactly would let the directory through and strand the save (measured 2026-09-04).
        @Test func d5TheGuardHoldsPendingItemsAndTheirAncestors() async throws {
            let harness = try AgentHarness()
            let (location, fake, runtime) = try await Self.tree(harness)

            // 30 of the 40 photos, and the whole of the directory with the pending edit.
            for index in 0 ..< 30 {
                try await fake.apply(
                    .delete(path: try RelativePath(string: Self.photo(index)), recursive: false))
            }
            try await fake.apply(.delete(path: try RelativePath(string: "Work"), recursive: true))

            let (noteIdentifier, _) = try await runtime.identifier(forPath: "Work/note.txt")
            await runtime.setPendingPaths(
                await runtime.paths(forIdentifiers: [noteIdentifier]))

            let application = await runtime.runPollCycle(fullSweep: true)
            #expect(application.deleted == 0, "D5: nothing is reported deleted")
            #expect(application.held == 31, "D5: 30 in bulk plus the ancestor of the pending edit")

            let held = try await runtime.heldReport()
            let heldPaths = Set(held.compactMap { $0["path"] as? String })
            #expect(heldPaths.contains("Work"), "D5: held as an ancestor of Work/note.txt")
            #expect(heldPaths.contains(Self.photo(0)))
            #expect(!heldPaths.contains(Self.photo(35)), "the ten that are still there are not held")

            // A fetch of a held item is `.cannotSynchronize`, never `.noSuchItem`: `.noSuchItem`
            // from `item(for:)` deletes the user's file, which is the whole thing the hold
            // exists to prevent (`MQ-011`, `MQ-012`).
            let destination = harness.container.appendingPathComponent("fetch.tmp")
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            let (photoIdentifier, _) = try await runtime.identifier(forPath: Self.photo(0))
            do {
                _ = try await runtime.fetchContents(
                    identifier: photoIdentifier, into: handle, transferID: "d5b", kind: .foreground)
                Issue.record("a held item must not fetch")
            } catch {
                #expect(
                    (error as NSError).code == SSHDriveAgentError.cannotSynchronize.rawValue,
                    "D5: `.cannotSynchronize` leaves the item in place")
            }
            _ = location
        }

        /// **D5**, second half - `accept-deletions` applies what the guard is holding, now.
        ///
        /// docs/design/cli.md: with no path, everything; with one, that path and its subtree. Everything
        /// beneath a held directory goes with it, and the `held` rows are released either way.
        @Test func d5AcceptDeletionsAppliesTheHolds() async throws {
            let harness = try AgentHarness()
            let (_, fake, runtime) = try await Self.tree(harness)
            for index in 0 ..< 30 {
                try await fake.apply(
                    .delete(path: try RelativePath(string: Self.photo(index)), recursive: false))
            }
            try await fake.apply(.delete(path: try RelativePath(string: "Work"), recursive: true))
            let (noteIdentifier, _) = try await runtime.identifier(forPath: "Work/note.txt")
            await runtime.setPendingPaths(
                await runtime.paths(forIdentifiers: [noteIdentifier]))
            _ = await runtime.runPollCycle(fullSweep: true)
            #expect(try await runtime.heldReport().count == 31)

            // One directory first, to prove the scope is honoured.
            let scoped = try await runtime.acceptDeletions(pathString: "Work")
            #expect(scoped == 1, "the held directory itself")
            #expect(try await runtime.heldReport().count == 30)
            // And its child went with it, because those paths are gone whatever now sits at
            // the name (docs/design/item-index.md, no tombstones).
            await #expect(throws: (any Error).self) {
                _ = try await runtime.identifier(forPath: "Work/note.txt")
            }

            let rest = try await runtime.acceptDeletions(pathString: nil)
            #expect(rest == 30)
            #expect(try await runtime.heldReport().isEmpty)
            await #expect(throws: (any Error).self) {
                _ = try await runtime.identifier(forPath: Self.photo(0))
            }
        }

        /// **D13** (`MQ-086`) - a pending download does not hold a deletion.
        ///
        /// The system's pending set lists more than edits: an item whose download has not
        /// finished is in it too, downloading and not uploading, and it answers `isUploaded`
        /// false as an edit does. A pinned directory's eager download is one, and when the
        /// directory is deleted on the server that download cannot finish, because the
        /// extension's listing of a path that is gone fails for as long as the row is
        /// there. A hold for it would last for ever. So the pinned directory goes, its pin
        /// with it, while the directory beside it with an edit the server has not had is
        /// held. The two go through one detector cycle, which is where the system's answer
        /// becomes the guard's.
        @Test func d13APendingDownloadDoesNotHoldADeletion() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let directories = ["Docs", "Pinned", "Pinned/sub", "Work"]
            for directory in directories {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            for file in ["Docs/a.txt", "Pinned/sub/b.txt", "Work/note.txt"] {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: file), contents: Data(file.utf8),
                        mode: 0o644))
            }
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in directories {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            _ = try await runtime.applyPin(pathString: "Pinned", request: .keep)

            // Both directories go on the server. Under each, the system lists one item as
            // pending: the download of the pinned directory's `sub`, and an edit to the
            // note.
            for directory in ["Pinned", "Work"] {
                try await fake.apply(
                    .delete(path: try RelativePath(string: directory), recursive: true))
            }
            let (sub, _) = try await runtime.identifier(forPath: "Pinned/sub")
            let (note, _) = try await runtime.identifier(forPath: "Work/note.txt")
            harness.replica.setPendingItems(
                [
                    PendingItem(identifier: sub, isUploading: false, isDownloading: true),
                    PendingItem(identifier: note, isUploading: true, isDownloading: false),
                ],
                locationID: location.id)

            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment, now: harness.clock.now())
            #expect(await detector.currentTier() == .poll)
            let application = await detector.runCycle(now: harness.clock.now())
            #expect(application.errors.isEmpty, "D13: \(application.errors)")

            #expect(
                (try? await runtime.identifier(forPath: "Pinned")) == nil,
                "D13: the pinned directory's deletion is applied")
            #expect(
                try await runtime.pinMarkers().pinRoots.isEmpty, "D13: and its pin went with it")
            let held = Set(try await runtime.heldReport().compactMap { $0["path"] as? String })
            #expect(held == ["Work"], "D13: the directory with the edit is held")

            // Only an item that says both is left out. One that leaves either flag
            // unanswered, or is downloading a new version under an edit, holds: a hold
            // loses nothing.
            let holding: [(Bool?, Bool?)] = [(nil, nil), (nil, true), (true, true), (false, false)]
            for (uploading, downloading) in holding {
                #expect(
                    PendingItem(
                        identifier: note, isUploading: uploading, isDownloading: downloading
                    ).awaitsUpload,
                    "D13: uploading \(String(describing: uploading)), downloading \(String(describing: downloading))")
            }
        }

        /// **D14** (`MQ-087`) - a deleted directory's stuck download is retried.
        ///
        /// A pinned directory's eager listing of a subdirectory the account cannot read
        /// fails `.cannotSynchronize`, which the system never retries on its own, and the
        /// system keeps a deleted directory in the mount until that listing has finished.
        /// So once a deletion takes the pinned directory, the agent signals
        /// `.cannotSynchronize` resolved, after the working-set signal that carries the
        /// deletion. It does so once, and not for a download whose row is still there, a
        /// deletion that takes nothing pending, or an edit.
        @Test func d14ADeletedDirectorysStuckDownloadIsRetried() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let directories = ["Docs", "Old", "Pinned", "Pinned/sub", "Work"]
            for directory in directories {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            for file in ["Docs/a.txt", "Old/c.txt", "Pinned/sub/b.txt", "Work/note.txt"] {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: file), contents: Data(file.utf8),
                        mode: 0o644))
            }
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in directories {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            _ = try await runtime.applyPin(pathString: "Pinned", request: .keep)

            // The system lists the download of the pinned directory's `sub`, whose
            // listing failed, and an edit to the note.
            let (sub, _) = try await runtime.identifier(forPath: "Pinned/sub")
            let (note, _) = try await runtime.identifier(forPath: "Work/note.txt")
            harness.replica.setPendingItems(
                [
                    PendingItem(identifier: sub, isUploading: false, isDownloading: true),
                    PendingItem(identifier: note, isUploading: true, isDownloading: false),
                ],
                locationID: location.id)
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment, now: harness.clock.now())

            try await fake.apply(.delete(path: try RelativePath(string: "Old"), recursive: true))
            var application = await detector.runCycle(now: harness.clock.now())
            #expect(application.errors.isEmpty, "D14: \(application.errors)")
            #expect(
                (try? await runtime.identifier(forPath: "Old")) == nil,
                "D14: a directory nothing pending sits in goes")
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 0,
                "D14: and neither that nor a download whose row is there is signalled")

            for directory in ["Pinned", "Work"] {
                try await fake.apply(
                    .delete(path: try RelativePath(string: directory), recursive: true))
            }
            harness.replica.resetCalls()
            application = await detector.runCycle(now: harness.clock.now())
            #expect(application.errors.isEmpty, "D14: \(application.errors)")
            #expect(
                (try? await runtime.identifier(forPath: "Pinned/sub")) == nil,
                "D14: the deletion takes the pending download's row")
            let held = Set(try await runtime.heldReport().compactMap { $0["path"] as? String })
            #expect(held == ["Work"], "D14: the edit holds its directory, as in D13")
            let calls = harness.replica.calls
            let resolved = calls.indices.filter {
                if case .signalCannotSynchronizeResolved(location.id) = calls[$0] { return true }
                return false
            }
            #expect(resolved.count == 1, "D14: one signal: \(calls)")
            let workingSet = calls.firstIndex {
                if case .signalEnumerator(location.id, ProviderItemIdentifier.workingSet.rawValue) = $0 {
                    return true
                }
                return false
            }
            #expect(
                workingSet != nil && resolved.first.map { workingSet! < $0 } == true,
                "D14: after the working-set signal that carries the deletion: \(calls)")

            // The system still lists the item until it has retried it.
            _ = await detector.runCycle(now: harness.clock.now())
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 1,
                "D14: and not again on the next cycle")
        }

        /// **D15** (`MQ-087`) - D14 at tier 2. The helper reports the pinned directory's
        /// deletion as an event, which is applied at once and can come ten minutes before
        /// the next cycle; the signal follows the event, with no sweep and no cycle.
        @Test func d15AHelperDeletionRetriesAStuckDownload() async throws {
            let harness = try ResilienceHarness()
            do {
                try await harness.start()
                let host = harness.host
                for path in ["work", "work/pinned", "work/pinned/sub"] {
                    host.makeDirectory(path)
                }
                host.writeFile("work/pinned/sub/b.txt", text: "bravo\n")
                let base = harness.base
                _ = try await harness.perform("sshdrive pin nas work/pinned") {
                    _ = try await base.control("pin", ["name": "nas", "path": "work/pinned"])
                }
                let runtime = try await harness.currentRuntime()
                try await harness.perform("listing work/pinned") {
                    for path in ["work", "work/pinned"] {
                        _ = await runtime.listOne(Data(path.utf8))
                    }
                }
                // The next cycle hands the helper the pin's root set.
                try await harness.run(for: 70)
                #expect(await harness.helperIsRunning(), "D15: at tier 2")

                let sub = try await runtime.identifier(forPath: "work/pinned/sub").identifier
                harness.replica.setPendingItems(
                    [PendingItem(identifier: sub, isUploading: false, isDownloading: true)],
                    locationID: harness.location.id)
                // No cycle may run in the window: only the event can make the signal.
                let detector = try #require(
                    await harness.manager.detector(locationID: harness.location.id))
                await detector.setPaused(true)
                let sweeps = host.sweepCount
                host.delete("work/pinned")
                let signalled = try await harness.run(
                    until: { harness.replica.cannotSynchronizeResolvedCount == 1 }, within: 10)
                #expect(signalled, "D15: the deletion's event is followed by the signal")
                #expect(
                    await harness.indexRow("work/pinned/sub") == nil,
                    "D15: the event took the pending download's row")
                #expect(
                    host.helperEvents.contains("delete work/pinned"),
                    "D15: from the helper: \(host.helperEvents)")
                #expect(host.sweepCount == sweeps, "D15: with no sweep")
                await detector.setPaused(false)
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        // MARK: The tree both halves start from

        static func photo(_ index: Int) -> String {
            String(format: "Photos/img-%03d.jpg", index)
        }

        /// 40 photos in one directory, and a second directory holding the file the system will
        /// say has a pending edit. Both are listed, so the index knows all 42 rows and both
        /// directories are `viewed` roots.
        static func tree(_ harness: AgentHarness) async throws
            -> (Location, FakeTransport, LocationRuntime)
        {
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            try await fake.apply(.createDirectory(path: try RelativePath(string: "Photos"), mode: 0o755))
            for index in 0 ..< 40 {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: photo(index)),
                        contents: Data("photo \(index)".utf8), mode: 0o644))
            }
            try await fake.apply(.createDirectory(path: try RelativePath(string: "Work"), mode: 0o755))
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "Work/note.txt"),
                    contents: Data("draft".utf8), mode: 0o644))

            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in ["Photos", "Work"] {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            return (location, fake, runtime)
        }
    }
}

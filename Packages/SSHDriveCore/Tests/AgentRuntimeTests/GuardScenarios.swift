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

/// The mass-deletion guard and the retry of what the system holds
/// `.cannotSynchronize`, on the agent's side (`docs/design/testing.md`).
extension AgentScenarios {

    @Suite struct GuardScenarios {

        /// The guard holds pending items and their ancestors.
        ///
        /// 40 files, 30 deleted, and a pending edit inside a *different* directory that the
        /// same listing says has gone. Both halves of the mass-deletion guard
        /// (docs/design/change-detection.md) fire: the 30 are held in bulk, and the directory
        /// holding the pending edit is held **as an ancestor**, because a listing infers the
        /// deletion of the directory and not of the file inside it. Matching pending paths
        /// exactly would let the directory through and strand the save (measured 2026-09-04).
        @Test func theGuardHoldsPendingItemsAndTheirAncestors() async throws {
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
            #expect(application.deleted == 0, "nothing is reported deleted")
            #expect(application.held == 31, "30 in bulk plus the ancestor of the pending edit")

            let held = try await runtime.heldReport()
            let heldPaths = Set(held.compactMap { $0["path"] as? String })
            #expect(heldPaths.contains("Work"), "held as an ancestor of Work/note.txt")
            #expect(heldPaths.contains(Self.photo(0)))
            #expect(!heldPaths.contains(Self.photo(35)), "the ten that are still there are not held")

            // A fetch of a held item is `.cannotSynchronize`, never `.noSuchItem`:
            // `.noSuchItem` from `item(for:)` deletes the user's file, which is the whole
            // thing the hold exists to prevent.
            let destination = harness.container.appendingPathComponent("fetch.tmp")
            _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            let (photoIdentifier, _) = try await runtime.identifier(forPath: Self.photo(0))
            do {
                _ = try await runtime.fetchContents(
                    identifier: photoIdentifier, into: handle, transferID: "held-fetch",
                    kind: .foreground)
                Issue.record("a held item must not fetch")
            } catch {
                #expect(
                    (error as NSError).code == SSHDriveAgentError.cannotSynchronize.rawValue,
                    "`.cannotSynchronize` leaves the item in place")
            }
            _ = location
        }

        /// `accept-deletions` applies what the guard is holding, now.
        ///
        /// docs/design/cli.md: with no path, everything; with one, that path and its subtree. Everything
        /// beneath a held directory goes with it, and the `held` rows are released either way.
        @Test func acceptDeletionsAppliesTheHolds() async throws {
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

        /// A pending download does not hold a deletion.
        ///
        /// The system's pending set lists more than edits: an item whose download has
        /// not finished is in it too, downloading and not uploading, and it answers
        /// `isUploaded` false as an edit does (measured on macOS 27.2, 2026-12-08). A
        /// pinned directory's eager download is one, and when the directory is deleted
        /// on the server that download cannot finish, because the extension's listing
        /// of a path that is gone fails for as long as the row is there. A hold for it
        /// would last for ever. So the pinned directory goes, its pin with it, while
        /// the directory beside it with an edit the server has not had is held. The two
        /// go through one detector cycle, which is where the system's answer becomes
        /// the guard's.
        @Test func aPendingDownloadDoesNotHoldADeletion() async throws {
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
                environment: harness.environment)
            #expect(await detector.currentTier() == .poll)
            let application = await detector.runCycle()
            #expect(application.errors.isEmpty, "\(application.errors)")

            #expect(
                (try? await runtime.identifier(forPath: "Pinned")) == nil,
                "the pinned directory's deletion is applied")
            #expect(
                try await runtime.pinMarkers().pinRoots.isEmpty, "and its pin went with it")
            let held = Set(try await runtime.heldReport().compactMap { $0["path"] as? String })
            #expect(held == ["Work"], "the directory with the edit is held")

            // Only an item that says both is left out. One that leaves either flag
            // unanswered, or is downloading a new version under an edit, holds: a hold
            // loses nothing.
            let holding: [(Bool?, Bool?)] = [(nil, nil), (nil, true), (true, true), (false, false)]
            for (uploading, downloading) in holding {
                #expect(
                    PendingItem(
                        identifier: note, isUploading: uploading, isDownloading: downloading
                    ).awaitsUpload,
                    "uploading \(String(describing: uploading)), downloading \(String(describing: downloading))")
            }
        }

        /// A deleted directory's stuck download is retried.
        ///
        /// A pinned directory's eager listing of a subdirectory the account cannot read
        /// fails `.cannotSynchronize`, which the system never retries on its own, and the
        /// system keeps a deleted directory in the mount until that listing has finished.
        /// So once a deletion takes the pinned directory, the agent signals
        /// `.cannotSynchronize` resolved, after the working-set signal that carries the
        /// deletion. It does so once, and not for a download whose row is still there, a
        /// deletion that takes nothing pending, or an edit.
        @Test func aDeletedDirectorysStuckDownloadIsRetried() async throws {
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
                environment: harness.environment)

            try await fake.apply(.delete(path: try RelativePath(string: "Old"), recursive: true))
            var application = await detector.runCycle()
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(
                (try? await runtime.identifier(forPath: "Old")) == nil,
                "a directory nothing pending sits in goes")
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 0,
                "and neither that nor a download whose row is there is signalled")

            for directory in ["Pinned", "Work"] {
                try await fake.apply(
                    .delete(path: try RelativePath(string: directory), recursive: true))
            }
            harness.replica.resetCalls()
            application = await detector.runCycle()
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(
                (try? await runtime.identifier(forPath: "Pinned/sub")) == nil,
                "the deletion takes the pending download's row")
            let held = Set(try await runtime.heldReport().compactMap { $0["path"] as? String })
            #expect(held == ["Work"], "the edit holds its directory, as a pending edit always does")
            let calls = harness.replica.calls
            let resolved = calls.indices.filter {
                if case .signalCannotSynchronizeResolved(location.id) = calls[$0] { return true }
                return false
            }
            #expect(resolved.count == 1, "one signal: \(calls)")
            let workingSet = calls.firstIndex {
                if case .signalEnumerator(location.id, ProviderItemIdentifier.workingSet.rawValue) = $0 {
                    return true
                }
                return false
            }
            #expect(
                workingSet != nil && resolved.first.map { workingSet! < $0 } == true,
                "after the working-set signal that carries the deletion: \(calls)")

            // The system still lists the item until it has retried it.
            _ = await detector.runCycle()
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 1,
                "and not again on the next cycle")
        }

        /// A deleted directory's stuck download is retried at tier 2 too. The helper
        /// reports the pinned directory's deletion as an event, which is applied at once
        /// and can come ten minutes before the next cycle; the signal follows the event,
        /// with no sweep and no cycle.
        @Test func aHelperDeletionRetriesAStuckDownload() async throws {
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
                #expect(await harness.helperIsRunning(), "at tier 2")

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
                #expect(signalled, "the deletion's event is followed by the signal")
                #expect(
                    await harness.indexRow("work/pinned/sub") == nil,
                    "the event took the pending download's row")
                #expect(
                    host.helperEvents.contains("delete work/pinned"),
                    "from the helper: \(host.helperEvents)")
                #expect(host.sweepCount == sweeps, "with no sweep")
                await detector.setPaused(false)
            } catch {
                Issue.record(error)
            }
            await harness.tearDown()
        }

        /// A refused upload is retried when its cause may have gone.
        ///
        /// A save into a directory the account cannot write to fails `.cannotSynchronize`,
        /// and the system holds it until the provider signals that error resolved, which
        /// retries it once. The agent cannot see the cause, only the pending set and what
        /// changed on the server, so it signals while the set lists the upload: at the end
        /// of a cycle that changed the item or its directory, after a reconnect, and every
        /// 30 minutes on the clock that counts sleep. A cycle that changed nothing near it
        /// signals nothing, and a signal while the directory is still read-only costs one
        /// retry that fails again.
        @Test func aRefusedUploadIsRetriedWhenItsCauseMayHaveGone() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let work = try RelativePath(string: "Work")
            for directory in ["Docs", "Work"] {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: directory), mode: 0o755))
            }
            for file in ["Docs/a.txt", "Work/note.txt"] {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: file), contents: Data(file.utf8),
                        mode: 0o644))
            }
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            for directory in ["Docs", "Work"] {
                let (identifier, _) = try await runtime.identifier(forPath: directory)
                _ = try await runtime.enumerateItems(container: identifier, pageToken: nil)
            }
            let (workID, _) = try await runtime.identifier(forPath: "Work")
            let (note, _) = try await runtime.identifier(forPath: "Work/note.txt")
            let detector = ChangeDetector(
                locationID: location.id, runtime: runtime, location: location,
                capabilities: ChangeDetectionLadder.ServerCapabilities(),
                environment: harness.environment)
            _ = await detector.runCycle()

            // `chmod a-w Work`, and the save is refused. The system lists the edit with
            // the error it failed with and holds the `modifyItem` for the signal.
            try await fake.apply(.chmod(path: work, mode: 0o555))
            await fake.refuseWrites(under: [work])
            let edit = Data("saved while the directory was read-only".utf8)
            let save: FakeReplica.Retry = {
                guard
                    let contents = try? AgentScenarios.WriteScenarios.handle(
                        harness, name: "refused-save", bytes: edit)
                else { return false }
                return (try? await runtime.modifyItem(
                    identifier: note, changedFields: [.contents], newParentIdentifier: nil,
                    newFilename: nil, newExtendedAttributes: nil, contents: contents)) != nil
            }
            #expect(await !save(), "the server refuses the save")
            let refusal = PendingItem.Failure(
                domain: ProviderFailure.cannotSynchronize.appleErrorDomain,
                code: ProviderFailure.cannotSynchronize.appleErrorCode)
            harness.replica.setPendingItems(
                [
                    PendingItem(
                        identifier: note, parentIdentifier: workID, isUploading: true,
                        isDownloading: false, uploadingError: refusal)
                ],
                locationID: location.id)
            harness.replica.throttle(note, locationID: location.id, retry: save)

            // The cycle that finds the `chmod a-w` signals, and the retry it buys fails
            // again: the cost of a signal while the cause is still there.
            var application = await detector.runCycle()
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(harness.replica.cannotSynchronizeResolvedCount == 1, "the directory changed")
            #expect(harness.replica.cannotSynchronizeRetries == [note], "one retry")
            #expect(
                harness.replica.throttledIdentifiers(locationID: location.id) == [note],
                "which failed, and the save is held again")
            _ = await detector.runCycle()
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 1,
                "a cycle that changed nothing near it sends nothing")

            // `chmod u+w Work`: the next cycle sees the directory change, and the retry
            // lands the save.
            await fake.refuseWrites(under: [])
            try await fake.apply(.chmod(path: work, mode: 0o755))
            application = await detector.runCycle()
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(harness.replica.cannotSynchronizeResolvedCount == 2)
            #expect(harness.replica.cannotSynchronizeRetries == [note, note])
            #expect(
                try await fake.read(try RelativePath(string: "Work/note.txt"), offset: 0, length: nil)
                    == edit,
                "the save reached the server")
            #expect(
                await harness.replica.pendingItems(locationID: location.id)?.isEmpty == true,
                "and left the pending set")
            _ = await detector.runCycle()
            #expect(harness.replica.cannotSynchronizeResolvedCount == 2, "nothing waits")

            // A cause the agent cannot see - a quota, a full disk - goes without changing
            // anything it watches. A reconnect signals, and so does the 30-minute timer,
            // which runs through a sleep.
            await fake.refuseWrites(under: [work])
            #expect(await !save())
            harness.replica.setPendingItems(
                [
                    PendingItem(
                        identifier: note, parentIdentifier: workID, isUploading: true,
                        isDownloading: false, uploadingError: refusal)
                ],
                locationID: location.id)
            harness.replica.throttle(note, locationID: location.id, retry: save)
            _ = await detector.runCycle()
            #expect(harness.replica.cannotSynchronizeResolvedCount == 2, "nothing changed")
            await detector.connectionResolved()
            #expect(harness.replica.cannotSynchronizeResolvedCount == 3, "a reconnect")
            #expect(
                harness.replica.throttledIdentifiers(locationID: location.id) == [note],
                "still refused")
            await fake.refuseWrites(under: [])
            harness.clock.advance(29 * 60)
            _ = await detector.runCycle()
            #expect(harness.replica.cannotSynchronizeResolvedCount == 3, "not before 30 minutes")
            harness.clock.advanceAsleep(2 * 60)
            _ = await detector.runCycle()
            #expect(
                harness.replica.cannotSynchronizeResolvedCount == 4,
                "30 minutes after the last signal, a sleep included")
            #expect(harness.replica.throttledIdentifiers(locationID: location.id).isEmpty)
            #expect(await harness.replica.pendingItems(locationID: location.id)?.isEmpty == true)

            // What may be waiting: an upload or a download that failed `.cannotSynchronize`,
            // and a download that reports no error, which is how a failed listing shows.
            let other = PendingItem.Failure(
                domain: ProviderFailure.serverUnreachable.appleErrorDomain,
                code: ProviderFailure.serverUnreachable.appleErrorCode)
            let cases: [(PendingItem, Bool)] = [
                (PendingItem(identifier: note, isUploading: true, isDownloading: false), false),
                (
                    PendingItem(
                        identifier: note, isUploading: true, isDownloading: false,
                        uploadingError: other), false
                ),
                (
                    PendingItem(
                        identifier: note, isUploading: true, isDownloading: false,
                        uploadingError: refusal), true
                ),
                (PendingItem(identifier: note, isUploading: false, isDownloading: true), true),
                (PendingItem(identifier: note, isUploading: nil, isDownloading: true), true),
                (
                    PendingItem(
                        identifier: note, isUploading: false, isDownloading: true,
                        downloadingError: other), false
                ),
                (
                    PendingItem(
                        identifier: note, isUploading: false, isDownloading: true,
                        downloadingError: refusal), true
                ),
                (PendingItem(identifier: note, isUploading: true, isDownloading: true), false),
            ]
            for (item, waits) in cases {
                #expect(item.mayAwaitCannotSynchronizeRetry == waits, "\(item)")
            }
        }

        /// The retry of a refused upload, at tier 1. A sweep that finds the `chmod` on a
        /// directory lists that directory and not its parent, so the listing rewrites
        /// the directory's own row from the `lstat` it starts with and builds the
        /// children against it. Without that the directory's mode, its children's
        /// capabilities and the retry of an upload refused there all wait for a listing
        /// of the parent, which no sweep hit on the directory makes.
        @Test func aSweepHitOnADirectoryRewritesTheDirectorysOwnRow() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let work = try RelativePath(string: "Work")
            try await fake.apply(.createDirectory(path: work, mode: 0o755))
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "Work/note.txt"), contents: Data("n".utf8),
                    mode: 0o644))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (workID, before) = try await runtime.identifier(forPath: "Work")
            _ = try await runtime.enumerateItems(container: workID, pageToken: nil)
            #expect((before.mode ?? 0) & 0o7777 == 0o755)
            let (_, noteBefore) = try await runtime.identifier(forPath: "Work/note.txt")
            #expect(
                ProviderCapabilities(rawValue: UInt(noteBefore.capabilities))
                    .contains(.allowsWriting))

            try await fake.apply(.chmod(path: work, mode: 0o555))
            let hit = SweepHit(path: Data("./Work".utf8), type: "d")
            let application = await runtime.applySweepHits([hit])
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(
                application.changedIdentifiers.contains(workID),
                "the directory's own row changed: \(application.changedIdentifiers)")
            let (_, after) = try await runtime.identifier(forPath: "Work")
            #expect(
                (after.mode ?? 0) & 0o7777 == 0o555,
                "to the mode the server has: \(String(describing: after.mode))")
            #expect(after.metadataVersion != before.metadataVersion)
            // The children are built against the new row: a file in a directory the
            // account cannot write to cannot be saved, and the system refuses the save
            // locally rather than queueing an upload the server will refuse.
            let (_, noteAfter) = try await runtime.identifier(forPath: "Work/note.txt")
            #expect(
                !ProviderCapabilities(rawValue: UInt(noteAfter.capabilities))
                    .contains(.allowsWriting),
                "\(noteAfter.capabilities)")

            // A hit on a directory whose attributes did not move rewrites nothing.
            let again = await runtime.applySweepHits([hit])
            #expect(again.changedIdentifiers.isEmpty, "\(again.changedIdentifiers)")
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

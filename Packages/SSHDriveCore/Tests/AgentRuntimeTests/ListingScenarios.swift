import AgentCore
import AgentRuntime
import AgentRuntimeTestSupport
import Config
import Foundation
import Index
import SFTP
import ServerModel
import Testing
import XPCProtocols

/// The index's listing scenarios (`docs/design/testing.md`): what one directory
/// listing writes, and what its transaction holds while it writes it.
extension AgentScenarios {

    @Suite struct ListingScenarios {

        /// What a second listing of a directory writes.
        ///
        /// A mix of every case one listing can meet at once: a file that has not moved, a
        /// file whose content version has, a file that is new, a file that has gone, a
        /// subdirectory, and a symlink inside the root. The rows and the anchors are the
        /// contract, and they are asserted exactly: an unchanged file keeps its
        /// identifier, its versions **and** its row, a changed one and a new one each get
        /// one `modified` anchor, the missing one gets one `deleted` anchor, and nothing
        /// else is anchored at all. This is what pins the row-building and the anchors
        /// down whatever moves in and out of the transaction.
        @Test func aSecondListingWritesExactlyWhatChanged() async throws {
            let harness = try AgentHarness()
            let (fake, runtime) = try await Self.tree(harness)

            let firstListing = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            #expect(
                Set(firstListing.items.map(\.filename))
                    == ["keep.txt", "move.txt", "gone.txt", "dir", "link"])

            let before = try await Self.rowsByPath(runtime)
            let link = try #require(before["link"])
            #expect(link.type == "symlink", "the link is a native item, never followed")
            #expect(link.hidden == 0, "a link to a sibling inside the root is shown (docs/design/symlinks.md)")
            #expect(link.linkTarget == Data("keep.txt".utf8))
            let anchorsBefore = try await runtime.dumpAnchors(limit: 500).count

            // One of each, in one listing: a new file, a changed file, a deleted file, and
            // three rows nothing touched.
            try await fake.apply(.touch(path: try RelativePath(string: "move.txt")))
            try await fake.apply(
                .delete(path: try RelativePath(string: "gone.txt"), recursive: false))
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "new.txt"), contents: Data("new".utf8),
                    mode: 0o644))

            let (changed, deleted) = try await runtime.enumerateChanges(
                container: IndexWriter.rootIdentifier)
            #expect(
                Set(changed.map(\.filename)) == ["move.txt", "new.txt"],
                "the unchanged rows, the directory and the link are not re-reported")
            #expect(deleted == [before["gone.txt"]?.identifier].compactMap { $0 })

            let after = try await Self.rowsByPath(runtime)
            #expect(
                Set(after.keys) == ["keep.txt", "move.txt", "new.txt", "dir", "dir/x.txt", "link"])

            // The rows nothing changed are the same rows: same identifier, and the same
            // versions, which is what stops the system re-reading every item in a
            // directory each time it is listed (docs/design/item-index.md).
            for path in ["keep.txt", "dir", "link"] {
                #expect(after[path] == before[path], "\(path) was not rewritten")
            }
            let moved = try #require(after["move.txt"])
            #expect(moved.identifier == before["move.txt"]?.identifier, "no tombstones, same row")
            #expect(moved.contentVersion != before["move.txt"]?.contentVersion)

            // Exactly three anchors, and the deletion is last: the deletion pass runs
            // after the entries, inside the same transaction.
            let anchors = try await runtime.dumpAnchors(limit: 500).reversed()
            let appended = Array(anchors.dropFirst(anchorsBefore))
            #expect(appended.count == 3, "one anchor per change and not one more")
            let modified = Set(appended.filter { $0.kind == .modified }.map(\.identifier))
            #expect(
                modified
                    == Set([after["move.txt"]?.identifier, after["new.txt"]?.identifier]
                        .compactMap { $0 }))
            #expect(appended.last?.kind == .deleted)
            #expect(appended.last?.identifier == before["gone.txt"]?.identifier)
        }

        /// A listing's transaction: one `BEGIN IMMEDIATE`, and the writes alone
        /// inside it.
        ///
        /// docs/design/item-index.md wants the listing written atomically; what it does not want is the
        /// row building held inside the write lock, because `LocationRuntime` is an actor
        /// and everything else about the location - `sshdrive status` included - waits
        /// behind it. The per-entry read (`SELECT ... WHERE path = ?1`) is the marker:
        /// once per entry, and only outside the transaction.
        @Test func theTransactionHoldsTheWritesAlone() async throws {
            let harness = try AgentHarness()
            let (fake, runtime) = try await Self.tree(harness)
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)

            for index in 0 ..< 20 {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: String(format: "f-%03d.txt", index)),
                        contents: Data("f\(index)".utf8), mode: 0o644))
            }

            let statements = Statements()
            await runtime.observeStatements { sql, depth in statements.record(sql, depth) }
            _ = try await runtime.enumerateChanges(container: IndexWriter.rootIdentifier)
            await runtime.observeStatements(nil)

            let recorded = statements.all()
            #expect(
                recorded.filter { $0.sql.hasPrefix("BEGIN IMMEDIATE") }.count == 1,
                "a directory listing is written in one transaction, not in chunks")
            #expect(recorded.filter { $0.sql.hasPrefix("COMMIT") }.count == 1)
            #expect(
                recorded.contains { $0.sql.contains("FROM items WHERE path = ?1") && $0.depth == 0 },
                "the incumbent rows are read before the transaction is taken")
            #expect(
                !recorded.contains { $0.sql.contains("FROM items WHERE path = ?1") && $0.depth > 0 },
                "no per-entry row read is issued inside the transaction")
            #expect(
                recorded.filter { $0.sql.hasPrefix("INSERT INTO items") && $0.depth > 0 }.count == 20,
                "every row the listing writes is written inside the transaction")
            #expect(
                !recorded.contains { $0.sql.hasPrefix("INSERT INTO items") && $0.depth == 0 },
                "and none of them outside it")
        }

        /// What a large first listing compiles.
        ///
        /// The rows are the contract above; this is the price of writing them. Compiled
        /// per execution, a listing of 2,000 entries is 8,006 compilations - the incumbent
        /// read, the row, the anchor and a `SELECT last_insert_rowid()` for every entry -
        /// plus a `SAVEPOINT` opened and released per anchor. The statement cache
        /// (docs/design/extension.md) makes the compilations a constant, the C API answers the rowid, and
        /// an anchor inside the listing's own transaction takes no savepoint, since a
        /// throw fails the whole batch either way.
        @Test func aLargeListingCompilesAConstantNumberOfStatements() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            for index in 0 ..< 2000 {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: String(format: "f-%05d.txt", index)),
                        contents: Data("x".utf8), mode: 0o644))
            }
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()

            let executed = Statements()
            let compiled = Statements()
            await runtime.observeStatements { sql, depth in executed.record(sql, depth) }
            await runtime.observeCompilations { sql, depth in compiled.record(sql, depth) }
            let listed = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            await runtime.observeStatements(nil)
            await runtime.observeCompilations(nil)

            #expect(listed.items.count == 2000)
            #expect(
                compiled.all().count <= 12,
                "a listing's compilations are a constant, not four per entry")
            #expect(
                executed.all().filter { $0.sql.hasPrefix("SAVEPOINT") }.isEmpty,
                "an anchor inside the listing's transaction takes no savepoint of its own")
            #expect(
                !executed.all().contains { $0.sql.contains("last_insert_rowid") },
                "the anchor's sequence number comes from the C API, not from a query")
            #expect(
                executed.all().count < 3 * 2000 + 50,
                "three statements an entry - the incumbent read, the row, the anchor")
        }

        /// A listing anchors its own directory only for what the directory grants.
        ///
        /// A listing rewrites its directory's row from the `lstat` it starts with, and
        /// every anchor on that row has the system re-read the directory. A directory's
        /// mtime moves with every entry added or removed, our own uploads included, so
        /// rewriting the row on that would anchor the directory, and signal the working
        /// set, after every save. The mtime waits for a listing of the parent instead and
        /// comes along whenever the row is rewritten for its mode, owner, capabilities,
        /// flags or kept state.
        @Test func aSaveAnchorsNothingForItsDirectory() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let work = try RelativePath(string: "Work")
            try await fake.apply(.createDirectory(path: work, mode: 0o755))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (workID, before) = try await runtime.identifier(forPath: "Work")
            _ = try await runtime.enumerateItems(container: workID, pageToken: nil)

            // A save of ours writes the new file's row itself and moves the directory's
            // mtime on the server. The fake stamps whole wall-clock seconds, so `touch`
            // makes the move certain.
            let source = harness.container.appendingPathComponent("save-\(UUID().uuidString)")
            try Data("mine\n".utf8).write(to: source)
            _ = try await runtime.createItem(
                parentIdentifier: workID, filename: "mine.txt", isDirectory: false,
                symlinkTarget: nil, contents: try FileHandle(forReadingFrom: source))
            try await fake.apply(.touch(path: work))
            let sequence = try await runtime.currentSequence()

            // The sweep finds the directory and the file in it, and lists the directory.
            let application = await runtime.applySweepHits([
                SweepHit(path: Data("./Work".utf8), type: "d"),
                SweepHit(path: Data("./Work/mine.txt".utf8), type: "f"),
            ])
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(application.listedDirectories == 1)
            #expect(
                application.isEmpty,
                "nothing to signal: \(application.changed) changed")
            #expect(
                application.changedIdentifiers.isEmpty,
                "nothing for a held operation to be retried on: \(application.changedIdentifiers)")
            let anchors = try await runtime.dumpAnchors(limit: 100)
                .filter { $0.sequence > sequence }
            #expect(anchors.isEmpty, "\(anchors)")
            let (_, listed) = try await runtime.identifier(forPath: "Work")
            #expect(listed.mtime == before.mtime, "the mtime waits for the parent")
            #expect(listed.metadataVersion == before.metadataVersion)

            // A `chmod` changes what the directory grants: one rewrite, one anchor, and the
            // mtime comes with it.
            try await fake.apply(.chmod(path: work, mode: 0o555))
            let chmodded = await runtime.applySweepHits([
                SweepHit(path: Data("./Work".utf8), type: "d")
            ])
            #expect(chmodded.errors.isEmpty, "\(chmodded.errors)")
            #expect(
                chmodded.changedIdentifiers.contains(workID),
                "\(chmodded.changedIdentifiers)")
            let (_, rewritten) = try await runtime.identifier(forPath: "Work")
            #expect((rewritten.mode ?? 0) & 0o7777 == 0o555)
            #expect(rewritten.mtime > before.mtime, "the row is the whole `lstat`")
            let workAnchors = try await runtime.dumpAnchors(limit: 100)
                .filter { $0.sequence > sequence && $0.identifier == workID }
            #expect(workAnchors.count == 1, "\(workAnchors)")
        }

        /// A sweep's hit on a folder nobody has opened changes that folder's row and nothing
        /// else.
        ///
        /// A one-level root prints every folder in it that changed, and the system asks for
        /// a folder's contents only when it is opened, once. Rows minted for them before
        /// that are changes the system reads and drops, again for each change inside. So
        /// `Logs`, never opened, is one changed item, with the server's evidence in the hit
        /// or without it, while `Work`, opened, is listed. Opening `Logs` afterwards lists
        /// it whole.
        @Test(arguments: [true, false])
        func aHitOnAFolderNobodyOpenedListsNothing(evidence: Bool) async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            for folder in ["Logs", "Work"] {
                try await fake.apply(
                    .createDirectory(path: try RelativePath(string: folder), mode: 0o755))
            }
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (logsID, before) = try await runtime.identifier(forPath: "Logs")
            let (workID, _) = try await runtime.identifier(forPath: "Work")
            _ = try await runtime.enumerateItems(container: workID, pageToken: nil)

            func change(_ folder: String, file: String) async throws -> SweepHit {
                let path = try RelativePath(string: folder)
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: "\(folder)/\(file)"),
                        contents: Data("x".utf8), mode: 0o644))
                try await fake.apply(.touch(path: path))
                let now = try await fake.lstat(path)
                let name = Data("./\(folder)".utf8)
                guard evidence else { return SweepHit(path: name) }
                return SweepHit(
                    path: name, type: "d", size: now.size, mtime: now.mtime,
                    mtimeNanoseconds: now.mtimeNanoseconds, inode: nil, mode: Int64(now.mode),
                    uid: Int64(now.uid), gid: Int64(now.gid))
            }
            let hits = [
                try await change("Logs", file: "one.log"), try await change("Work", file: "new.txt"),
            ]
            let sequence = try await runtime.currentSequence()
            let application = await runtime.applySweepHits(hits)
            #expect(application.errors.isEmpty, "\(application.errors)")
            #expect(application.listedDirectories == 1, "the folder that was opened")
            #expect((try? await runtime.identifier(forPath: "Work/new.txt")) != nil)
            #expect((try? await runtime.identifier(forPath: "Logs/one.log")) == nil)
            let (_, after) = try await runtime.identifier(forPath: "Logs")
            #expect(after.identifier == logsID && after.type == "directory")
            #expect(after.mtime > before.mtime, "the folder's own row has the change")
            let anchored = try await runtime.dumpAnchors(limit: 100)
                .filter { $0.sequence > sequence && $0.identifier == logsID }
            #expect(anchored.count == 1, "\(anchored)")

            // A folder with no row is minted by the listing of the directory it is in.
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: "Work/deep"), mode: 0o755))
            let minted = await runtime.applySweepHits(
                [SweepHit(path: Data("./Work/deep".utf8), type: "d")])
            #expect(minted.listedDirectories == 1)
            #expect((try? await runtime.identifier(forPath: "Work/deep")) != nil)

            let opened = try await runtime.enumerateItems(container: logsID, pageToken: nil)
            #expect(opened.items.map(\.filename) == ["one.log"])
            // Opened once, it is listed on a hit like any other.
            let again = await runtime.applySweepHits([try await change("Logs", file: "two.log")])
            #expect(again.listedDirectories == 1)
            #expect((try? await runtime.identifier(forPath: "Logs/two.log")) != nil)
        }

        /// Evidence that an item is another kind of thing than its row goes through the
        /// listing of the directory it is in, and so does the helper's word that a link
        /// changed: it reports a link as a file and carries no target, so a row rewritten
        /// from it would be served as an ordinary file.
        @Test func aChangedLinkOrKindListsTheParent() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            let note = try RelativePath(string: "note.txt")
            let latest = try RelativePath(string: "latest")
            let folder = try RelativePath(string: "Folder")
            try await fake.apply(.createFile(path: note, contents: Data("n".utf8), mode: 0o644))
            try await fake.apply(.createSymlink(path: latest, target: "note.txt"))
            try await fake.apply(.createDirectory(path: folder, mode: 0o755))
            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)

            var event = HelperEvent(kind: .modify)
            event.path = latest.bytes
            event.type = "f"
            event.size = 8
            event.mtimeNanoseconds = 1_800_000_000_000_000_000
            event.mode = 0o777
            let told = await runtime.applyHelperEvents([event])
            #expect(told.listedDirectories == 1 && told.errors.isEmpty, "\(told.errors)")
            let (_, link) = try await runtime.identifier(forPath: "latest")
            #expect(link.type == "symlink" && link.linkTarget == Data("note.txt".utf8))

            try await fake.apply(.delete(path: folder, recursive: true))
            try await fake.apply(.createFile(path: folder, contents: Data("f".utf8), mode: 0o644))
            _ = await runtime.applySweepHits([
                SweepHit(
                    path: Data("./Folder".utf8), type: "f", size: 8, mtime: 1_800_000_000,
                    mode: 0o644, uid: 0, gid: 0)
            ])
            let (_, file) = try await runtime.identifier(forPath: "Folder")
            #expect(file.type == "file" && file.size == 1, "as the server has it, not the hit")
        }

        /// The links in one listing are read through the window described in
        /// docs/design/sftp.md, not one at a time.
        ///
        /// SFTP v3's `readdir` carries attributes but no link target, so a directory of
        /// links is a `readlink` per link however it is written. What this pins is that
        /// they are *concurrent*: serially, a directory of a thousand links is a thousand
        /// round trips before the first row can be built, a first Finder listing whose
        /// length is the link count times the link latency. Measured here with a 20 ms
        /// answer per link: fifteen links take 0.48 s one at a time and 0.12 s through the
        /// window, with fifteen in flight.
        ///
        /// And the rows are the contract, not the speed: the same rows, in the same
        /// order, with a dangling link shown (docs/design/symlinks.md draws it as an alias, dangling
        /// or not), an escaping one hidden, and a link whose `readlink` was refused hidden
        /// too - one refusal cannot fail the listing it was found in.
        @Test func aLinkHeavyListingReadsItsTargetsThroughTheWindow() async throws {
            let harness = try AgentHarness()
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            // Over the **wire**, not over `FakeTransport`: `FakeTransport.readdir` hands
            // back the target it knows, and a listing that is given the targets asks no
            // `readlink` at all. SFTP v3's `readdir` carrying no link target is the
            // thing being tested, so it has to be the server that omits them.
            let server = FakeSFTPServer(profile: .debian, root: "/srv/fake")
            server.put("note.txt", contents: Data("x".utf8))
            for index in 0 ..< 12 {
                server.putSymlink(String(format: "link-%02d", index), target: "note.txt")
            }
            // The three that are not ordinary: a target nothing points at, a target that
            // leaves the location, and one the server will refuse to answer for.
            server.putSymlink("dangling", target: "gone.txt")
            server.putSymlink("escaping", target: "../secrets")
            server.putSymlink("refused", target: "note.txt")
            let wire = try await RealSFTPTransport.connect(
                stream: server.makeStream(), root: server.root)

            let connection = FakeLiveConnection(transport: wire)
            connection.readlinkDelay = .milliseconds(20)
            connection.readlinkFailures = ["refused"]
            let runtime = try harness.makeRuntime(location: location, transport: connection)
            try await runtime.start()

            let listing = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)

            #expect(connection.readlinkCount == 15, "one readlink per link, and no more")
            #expect(
                connection.peakReadlinksInFlight == 15,
                "docs/design/sftp.md: they go out through the window, not one at a time")
            #expect(
                connection.peakReadlinksInFlight <= LocationRuntime.readlinkWindow,
                "and never more than the window")

            // The rows: the twelve ordinary links and the dangling one are shown, the
            // escaping one and the refused one are not, and the file is untouched.
            let shown = Set(listing.items.map(\.filename))
            var expected = Set((0 ..< 12).map { String(format: "link-%02d", $0) })
            expected.insert("note.txt")
            expected.insert("dangling")
            #expect(shown == expected, "docs/design/symlinks.md: the escaping and the unreadable link are omitted")

            let rows = try await Self.rowsByPath(runtime)
            #expect(rows["link-00"]?.linkTarget == Data("note.txt".utf8))
            #expect(
                rows["dangling"]?.linkTarget == Data("gone.txt".utf8),
                "a link is never followed, so a target that does not exist is still a target")
            #expect(rows["escaping"]?.hidden == 1)
            #expect(rows["refused"]?.hidden == 1, "no target, no row anyone may see")
            #expect(rows["refused"]?.linkTarget == nil)
        }

        /// A statement log a `@Sendable` observer can write to from inside the actor.
        final class Statements: @unchecked Sendable {
            struct Entry {
                let sql: String
                let depth: Int
            }

            private let lock = NSLock()
            private var entries: [Entry] = []

            func record(_ sql: String, _ depth: Int) {
                lock.lock()
                entries.append(Entry(sql: sql, depth: depth))
                lock.unlock()
            }

            func all() -> [Entry] {
                lock.lock()
                defer { lock.unlock() }
                return entries
            }
        }

        // MARK: The tree both halves start from

        /// Five entries in the root - an unchanged file, a file that will change, a file
        /// that will go, a subdirectory with a child, and a symlink to a sibling - and a
        /// runtime that has started but listed nothing yet.
        static func tree(_ harness: AgentHarness) async throws -> (FakeTransport, LocationRuntime) {
            let location = try await harness.addLocation(nickname: "nas", backend: .fake)
            let fake = FakeTransport(root: "/srv/fake")
            for name in ["keep.txt", "move.txt", "gone.txt"] {
                try await fake.apply(
                    .createFile(
                        path: try RelativePath(string: name), contents: Data("\(name) v1".utf8),
                        mode: 0o644))
            }
            try await fake.apply(
                .createDirectory(path: try RelativePath(string: "dir"), mode: 0o755))
            try await fake.apply(
                .createFile(
                    path: try RelativePath(string: "dir/x.txt"), contents: Data("x".utf8),
                    mode: 0o644))
            try await fake.apply(
                .createSymlink(path: try RelativePath(string: "link"), target: "keep.txt"))

            let runtime = try harness.makeRuntime(location: location, transport: fake)
            try await runtime.start()
            // The subdirectory is listed once so its child has a row: the listing of the
            // root must leave both alone.
            _ = try await runtime.enumerateItems(
                container: IndexWriter.rootIdentifier, pageToken: nil)
            let (dir, _) = try await runtime.identifier(forPath: "dir")
            _ = try await runtime.enumerateItems(container: dir, pageToken: nil)
            return (fake, runtime)
        }

        static func rowsByPath(_ runtime: LocationRuntime) async throws -> [String: IndexItem] {
            var out: [String: IndexItem] = [:]
            for row in try await runtime.dumpIndex() where !row.path.isEmpty {
                out[String(decoding: row.path, as: UTF8.self)] = row
            }
            return out
        }
    }
}

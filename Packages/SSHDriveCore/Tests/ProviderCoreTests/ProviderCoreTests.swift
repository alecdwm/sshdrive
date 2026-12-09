import XCTest
import Logging
import ProviderCore
import XPCProtocols

/// The decisions behind the File Provider extension, kept in `ProviderCore` so
/// `swift test` can exercise them without building `Apps/FileProvider`.
final class ProviderCoreTests: XCTestCase {

    private func snapshot(
        identifier: String = "id-1", parent: String = ProviderItemIdentifier.rootContainer.rawValue,
        filename: String = "note.txt", isDirectory: Bool = false, isSymlink: Bool = false,
        linkTarget: String? = nil, kept: Bool = false,
        policy: SSHDriveContentPolicy = .unset
    ) -> SSHDriveItemSnapshot {
        SSHDriveItemSnapshot(
            identifier: identifier, parentIdentifier: parent, filename: filename,
            pathBytes: Data(filename.utf8), isDirectory: isDirectory, isSymlink: isSymlink,
            linkTarget: linkTarget, size: 12, mtime: 1_700_000_000, mode: 0o644, uid: 501,
            gid: 20, contentVersion: "12-1700000000-0", metadataVersion: "meta",
            capabilities: UInt64(ProviderCapabilities([.allowsReading, .allowsWriting]).rawValue),
            fileSystemFlags: UInt64(ProviderFileSystemFlags.userReadable.rawValue),
            kept: kept, contentPolicyRawValue: policy.rawValue, extendedAttributes: [:])
    }

    // MARK: ItemView

    /// The root's filename is the domain's display name; every other item's is its own
    /// (`MQ-050`).
    func testTheRootTakesTheDomainsDisplayName() {
        let root = snapshot(
            identifier: ProviderItemIdentifier.rootContainer.rawValue, filename: "",
            isDirectory: true)
        let view = ItemView(snapshot: root, rootDisplayName: "nas")
        XCTAssertEqual(view.filename, "nas")
        XCTAssertEqual(view.identifier, .rootContainer)
        XCTAssertEqual(view.contentTypeHint, .folder)
        XCTAssertNil(view.documentSize, "a folder has no document size")
    }

    /// The content type (docs/design/names-and-attributes.md): a directory is a folder,
    /// a symlink is a symlink (docs/design/symlinks.md), and everything else is named by
    /// its extension.
    func testTheContentTypeHintFollowsTheRow() {
        XCTAssertEqual(
            ItemView(snapshot: snapshot(), rootDisplayName: "nas").contentTypeHint,
            .filenameExtension("txt"))
        XCTAssertEqual(
            ItemView(snapshot: snapshot(filename: "README"), rootDisplayName: "nas")
                .contentTypeHint, .data)
        XCTAssertEqual(
            ItemView(snapshot: snapshot(isDirectory: true), rootDisplayName: "nas")
                .contentTypeHint, .folder)
        let link = ItemView(
            snapshot: snapshot(filename: "bin", isSymlink: true, linkTarget: "../lib"),
            rootDisplayName: "nas")
        XCTAssertEqual(link.contentTypeHint, .symbolicLink)
        XCTAssertEqual(link.symlinkTargetPath, "../lib")
    }

    /// The badge (docs/design/pinning.md) follows the *kept* state, not the marker, and
    /// its identifier is the one declared in the appex's Info.plist - an item that
    /// returns any other gets no badge and no error (`MQ-056`).
    func testTheDecorationFollowsTheKeptState() {
        XCTAssertEqual(ItemView(snapshot: snapshot(), rootDisplayName: "nas").decorations, [])
        let kept = ItemView(
            snapshot: snapshot(kept: true, policy: .downloadEagerlyAndKeepDownloaded),
            rootDisplayName: "nas")
        XCTAssertEqual(kept.decorations, [SSHDriveIdentifiers.keptDecorationID])
        XCTAssertTrue(kept.userInfoKept)
        XCTAssertEqual(kept.contentPolicy, .downloadEagerlyAndKeepDownloaded)
    }

    // MARK: Errors

    /// Every agent error has one answer, and a connection failure is `.serverUnreachable`
    /// so the system queues and retries rather than showing an error
    /// (docs/design/extension.md).
    func testEveryAgentErrorMapsToOneFailure() {
        XCTAssertEqual(ProviderFailure(agentError: .serverUnreachable), .serverUnreachable)
        XCTAssertEqual(ProviderFailure(agentError: .interfaceVersionMismatch), .serverUnreachable)
        XCTAssertEqual(ProviderFailure(agentError: .unknownDomain), .serverUnreachable)
        XCTAssertEqual(ProviderFailure(agentError: .notAuthenticated), .notAuthenticated)
        XCTAssertEqual(ProviderFailure(agentError: .noSuchItem), .noSuchItem)
        XCTAssertEqual(ProviderFailure(agentError: .filenameCollision), .filenameCollision)
        XCTAssertEqual(ProviderFailure(agentError: .insufficientQuota), .insufficientQuota)
        XCTAssertEqual(ProviderFailure(agentError: .deletionRejected), .deletionRejected)
        for held: SSHDriveAgentError in [
            .versionMismatch, .cannotSynchronize, .permissionDenied, .notImplemented,
        ] {
            XCTAssertEqual(ProviderFailure(agentError: held), .cannotSynchronize)
        }
    }

    /// `.syncAnchorExpired` off the working-set fallback is already the answer and has to
    /// survive the trip back through the adapter (docs/design/item-index.md).
    func testFailureCodesRoundTrip() {
        for failure: ProviderFailure in [
            .serverUnreachable, .noSuchItem, .cannotSynchronize, .syncAnchorExpired,
            .filenameCollision, .notAuthenticated, .insufficientQuota, .deletionRejected,
            .nonEvictable, .excludedFromSync,
        ] {
            XCTAssertEqual(ProviderFailure(appleErrorCode: failure.appleErrorCode), failure)
        }
        // Anything unrecognised leaves the item in place rather than deleting it.
        XCTAssertEqual(ProviderFailure(appleErrorCode: -1234), .cannotSynchronize)
    }

    // MARK: Ranges

    /// The range is widened to the alignment the system asked for, which is what lets it
    /// stitch neighbouring windows together rather than re-fetching them
    /// (docs/design/extension.md).
    func testAPartialFetchIsWidenedToTheAlignment() {
        let widened = ProviderService.alignedRange(
            location: 5_000, length: 100, alignment: 4_096)
        XCTAssertEqual(widened.location, 4_096)
        XCTAssertEqual(widened.length, 4_096)

        let spanning = ProviderService.alignedRange(
            location: 4_000, length: 200, alignment: 4_096)
        XCTAssertEqual(spanning.location, 0)
        XCTAssertEqual(spanning.length, 8_192)

        // An alignment of 0 must not divide by zero.
        let unaligned = ProviderService.alignedRange(location: 10, length: 5, alignment: 0)
        XCTAssertEqual(unaligned.location, 10)
        XCTAssertEqual(unaligned.length, 5)
    }

    // MARK: The trash contract

    /// The trash contract (docs/design/names-and-attributes.md) in three places: the
    /// enumerator refusal (`MQ-009`/`MQ-010`), the `item(for:)` refusal, and a `.Trash`
    /// create under the root.
    func testTheTrashContract() {
        let service = ProviderService(
            domainIdentifier: "d", displayName: "nas", reader: UnusableReader(),
            agent: RefusingAgent())

        XCTAssertThrowsError(try service.enumerator(for: .trashContainer)) {
            XCTAssertEqual($0 as? ProviderFailure, .featureUnsupported)
        }

        var itemAnswer: Result<ItemView, ProviderFailure>?
        service.item(for: .trashContainer) { itemAnswer = $0 }
        guard case .failure(let itemFailure) = itemAnswer else {
            return XCTFail("item(for: .trashContainer) must answer")
        }
        XCTAssertEqual(itemFailure, .noSuchItem)

        for spelling in [".Trash", ".trash", ".TRASH"] {
            var createAnswer: Result<CreatedItem, ProviderFailure>?
            service.createItem(
                template: ItemTemplate(
                    parentIdentifier: .rootContainer, filename: spelling, isDirectory: true,
                    isSymlink: false),
                contents: nil, transferID: "t"
            ) { createAnswer = $0 }
            guard case .failure(let createFailure) = createAnswer else {
                return XCTFail("a \(spelling) create must be refused")
            }
            XCTAssertEqual(createFailure, .featureUnsupported)
        }

        // And a `.Trash` anywhere else is an ordinary name the server may well have.
        var elsewhere: Result<CreatedItem, ProviderFailure>?
        service.createItem(
            template: ItemTemplate(
                parentIdentifier: ProviderItemIdentifier("id-dir"), filename: ".Trash",
                isDirectory: true, isSymlink: false),
            contents: nil, transferID: "t"
        ) { elsewhere = $0 }
        guard case .failure(let elsewhereFailure) = elsewhere else {
            return XCTFail("the agent must have been asked")
        }
        XCTAssertEqual(elsewhereFailure, .cannotSynchronize, "the agent answered, not the refusal")
    }

    // MARK: Creates

    /// No item makes the system remove the item from disk, so it reaches the system only
    /// for an item offered with `mayAlreadyExist` (docs/design/writes.md#reimported-items).
    /// An ordinary create the agent answers with nothing fails `.serverUnreachable`, and
    /// the system offers it again.
    func testOnlyAReimportedItemMayBeAnsweredWithNoItem() {
        let agent = RefusingAgent()
        agent.createAnswer = .success(CreatedItem(item: nil))
        let service = ProviderService(
            domainIdentifier: "d", displayName: "nas", reader: UnusableReader(), agent: agent)
        for mayAlreadyExist in [false, true] {
            var answer: Result<CreatedItem, ProviderFailure>?
            service.createItem(
                template: ItemTemplate(
                    parentIdentifier: ProviderItemIdentifier("id-dir"), filename: "gone.txt",
                    isDirectory: false, isSymlink: false, mayAlreadyExist: mayAlreadyExist),
                contents: nil, transferID: "t"
            ) { answer = $0 }
            XCTAssertEqual(
                answer,
                mayAlreadyExist ? .success(CreatedItem(item: nil)) : .failure(.serverUnreachable),
                "mayAlreadyExist \(mayAlreadyExist)")
        }
    }

    /// Contents the extension could not open fail the create `.serverUnreachable` before
    /// the agent is asked, reimported or not: a file never reaches the server empty, and
    /// a reimported one never reads as dataless and leaves the disk.
    func testContentsTheExtensionCouldNotOpenFailTheCreate() {
        let agent = RefusingAgent()
        agent.createAnswer = .success(
            CreatedItem(item: ItemView(snapshot: snapshot(), rootDisplayName: "nas")))
        let service = ProviderService(
            domainIdentifier: "d", displayName: "nas", reader: UnusableReader(), agent: agent)
        for mayAlreadyExist in [false, true] {
            for contentsOffered in [false, true] {
                var answer: Result<CreatedItem, ProviderFailure>?
                service.createItem(
                    template: ItemTemplate(
                        parentIdentifier: ProviderItemIdentifier("id-dir"),
                        filename: "doc.txt", isDirectory: false, isSymlink: false,
                        contentsOffered: contentsOffered, mayAlreadyExist: mayAlreadyExist),
                    contents: nil, transferID: "t"
                ) { answer = $0 }
                XCTAssertEqual(
                    answer, contentsOffered ? .failure(.serverUnreachable) : agent.createAnswer,
                    "mayAlreadyExist \(mayAlreadyExist), contentsOffered \(contentsOffered)")
            }
        }
    }

    // MARK: Modifies

    /// **D18** (`MQ-092`) - a content change whose contents the extension could not open
    /// fails `.serverUnreachable` before the agent is asked, so the server's file is never
    /// replaced by an empty one and the system offers the change again. A change whose
    /// contents opened, and one that came with none, reach the agent as they are, and
    /// the agent refuses the second (D19).
    func testD18ContentsTheExtensionCouldNotOpenFailTheModify() throws {
        let agent = RefusingAgent()
        let service = ProviderService(
            domainIdentifier: "d", displayName: "nas", reader: UnusableReader(), agent: agent)
        let opened = try XCTUnwrap(FileHandle(forReadingAtPath: "/dev/null"))
        defer { try? opened.close() }
        let cases: [(String, ProviderItemFields, Bool, FileHandle?, ProviderFailure)] = [
            ("contents that did not open", [.contents, .contentModificationDate], true, nil,
             .serverUnreachable),
            ("contents that opened", [.contents, .contentModificationDate], true, opened,
             .cannotSynchronize),
            ("no contents with the change", [.contents], false, nil, .cannotSynchronize),
            ("a new mtime alone", [.contentModificationDate], false, nil, .cannotSynchronize),
        ]
        for (name, fields, offered, contents, expected) in cases {
            let asked = agent.modifyCalls
            var answer: Result<ItemView, ProviderFailure>?
            service.modifyItem(
                identifier: ProviderItemIdentifier("id-doc"), baseVersion: "6-1796744873-0",
                changedFields: fields, changes: ItemChanges(contentsOffered: offered),
                contents: contents, transferID: "t"
            ) { answer = $0 }
            XCTAssertEqual(answer, .failure(expected), "D18: \(name)")
            XCTAssertEqual(
                agent.modifyCalls - asked, expected == .serverUnreachable ? 0 : 1,
                "D18: \(name) \(expected == .serverUnreachable ? "reached" : "did not reach") the agent")
        }
    }

    /// The system tearing an instance down shuts the reader down; `close()` is the
    /// restore's alone, and a teardown that called it would report the restore's `closed`
    /// to `doctor` for every location.
    func testInvalidateShutsTheReaderDownRatherThanClosingIt() {
        let reader = UnusableReader()
        let service = ProviderService(
            domainIdentifier: "d", displayName: "nas", reader: reader, agent: RefusingAgent())
        service.invalidate()
        XCTAssertEqual(reader.calls, ["shutdown"])
    }

    /// The working set is only a change stream: an `enumerateItems` on it returns nothing
    /// and finishes with no page token (`MQ-002`).
    func testTheWorkingSetEnumeratesNothing() throws {
        let service = ProviderService(
            domainIdentifier: "d", displayName: "nas", reader: UnusableReader(),
            agent: RefusingAgent())
        let enumerator = try service.enumerator(for: .workingSet)
        let observer = CollectingEnumerationObserver()
        enumerator.enumerateItems(for: observer, startingAt: nil)
        XCTAssertTrue(observer.items.isEmpty)
        XCTAssertTrue(observer.didFinish)
        XCTAssertNil(observer.finishedUpTo)
    }

    // MARK: Logging

    /// **N14**, the extension's half - every line the extension logs names the domain it
    /// serves, which is what `sshdrive logs <name>` finds it by (docs/design/cli.md). An
    /// instance starts, lists a folder and refreshes it, enumerates the working set, runs
    /// an action and refuses a save, each answered with a refusal and then with a page, and
    /// every line logged meanwhile is checked with `LogQuery.shows` on the identifier
    /// alone. On Darwin `Log.*` is `os.Logger`, whose lines never reach a capture, so the
    /// check is the Linux build's.
    func testN14EveryLineTheExtensionLogsNamesItsDomain() throws {
        #if canImport(os)
            throw XCTSkip("Log.* is os.Logger on Darwin, and its lines never reach a LogCapture")
        #else
            let domain = "1B5C5E86-FCA9-4663-9E74-4148BF86FA41"
            let capture = LogCapture()
            capture.install()
            defer { capture.uninstall() }

            let agent = RefusingAgent()
            let service = ProviderService(
                domainIdentifier: domain, displayName: "nas", reader: UnusableReader(),
                agent: agent)
            service.start()
            let answers: [Result<ProviderItemPage, ProviderFailure>] = [
                .failure(.cannotSynchronize), .failure(.syncAnchorExpired),
                .success(
                    ProviderItemPage(
                        items: [ItemView(snapshot: snapshot(), rootDisplayName: "nas")], anchor: "2")),
            ]
            for answer in answers {
                agent.enumerationAnswer = answer
                let folder = try service.enumerator(for: ProviderItemIdentifier("folder"))
                folder.enumerateItems(for: CollectingEnumerationObserver(), startingAt: nil)
                folder.enumerateChanges(
                    for: CollectingChangeObserver(), from: ProviderSyncAnchor(sequence: 1))
                let workingSet = try service.enumerator(for: .workingSet)
                workingSet.enumerateItems(for: CollectingEnumerationObserver(), startingAt: nil)
                workingSet.enumerateChanges(
                    for: CollectingChangeObserver(), from: ProviderSyncAnchor(sequence: 1))
            }
            service.performAction(
                actionIdentifier: "org.shirls.sshdrive.pin",
                itemIdentifiers: [ProviderItemIdentifier("folder")]
            ) { _ in }
            service.modifyItem(
                identifier: ProviderItemIdentifier("id-1"), baseVersion: nil,
                changedFields: [.contents], changes: ItemChanges(contentsOffered: true),
                contents: nil, transferID: "t"
            ) { _ in }

            let lines = capture.messages()
            let unnamed = lines.filter { !LogQuery.shows($0, domainIdentifier: domain) }
            XCTAssertEqual(
                unnamed, [], "N14: \(unnamed.count) of \(lines.count) line(s) do not name the domain")
            for kind in [
                "extension instance", "enumerateItems container=", "enumerateChanges container=",
                "workingSet enumerateItems", "workingSet enumerateChanges", "syncAnchorExpired",
                "workingSet recovered", "performAction", "modifyItem",
            ] {
                XCTAssertTrue(
                    lines.contains { $0.contains(kind) }, "N14: no line says \"\(kind)\"")
            }
        #endif
    }
}

// MARK: Doubles

/// A reader that can never answer, which is the state the whole 0.1.2 defect was about.
final class UnusableReader: ReaderStoring {
    var stateName: String { "not-ready" }
    var isReady: Bool { false }
    var askAgent: ((@escaping (Bool?) -> Void) -> Void)?
    func markReady(_ ready: Bool?) {}
    private(set) var calls: [String] = []
    func close() { calls.append("close") }
    func reopen() { calls.append("reopen") }
    func shutdown() { calls.append("shutdown") }
    func item(identifier: ProviderItemIdentifier) throws -> ItemView? { nil }
    func changes(since anchor: Int64, limit: Int) throws -> ReaderChangePage? { nil }
    func currentSequence() -> Int64? { nil }
}

/// An agent that answers everything with the one failure that leaves an item in place, so
/// a test can tell "the provider refused it itself" from "the provider asked".
final class RefusingAgent: AgentChannel {
    /// What a `createItem` is answered.
    var createAnswer: Result<CreatedItem, ProviderFailure> = .failure(.cannotSynchronize)
    /// What a listing, a folder's refresh and the working set's changes are answered.
    var enumerationAnswer: Result<ProviderItemPage, ProviderFailure> = .failure(.cannotSynchronize)
    func indexReady(_ completion: @escaping (Bool?) -> Void) { completion(false) }
    func enumerateItems(
        container: ProviderItemIdentifier, pageToken: ProviderPageToken?,
        _ completion: @escaping (Result<ProviderItemPage, ProviderFailure>) -> Void
    ) { completion(enumerationAnswer) }
    func enumerateChanges(
        container: ProviderItemIdentifier, anchor: ProviderSyncAnchor,
        _ completion: @escaping (Result<ProviderItemPage, ProviderFailure>) -> Void
    ) { completion(enumerationAnswer) }
    func enumerateWorkingSetChanges(
        anchor: ProviderSyncAnchor,
        _ completion: @escaping (Result<ProviderItemPage, ProviderFailure>) -> Void
    ) { completion(enumerationAnswer) }
    func currentAnchor(_ completion: @escaping (String?) -> Void) { completion(nil) }
    func item(
        identifier: ProviderItemIdentifier,
        _ completion: @escaping (Result<ItemView, ProviderFailure>) -> Void
    ) { completion(.failure(.cannotSynchronize)) }
    func fetchContents(
        identifier: ProviderItemIdentifier, requestedVersion: String?,
        isFileViewerRequest: Bool, isSystemRequest: Bool, into destination: FileHandle,
        transferID: String,
        _ completion: @escaping (Result<ItemView, ProviderFailure>) -> Void
    ) { completion(.failure(.cannotSynchronize)) }
    func fetchPartialContents(
        identifier: ProviderItemIdentifier, offset: Int64, length: Int64,
        into destination: FileHandle, transferID: String,
        _ completion: @escaping (Result<ItemView, ProviderFailure>) -> Void
    ) { completion(.failure(.cannotSynchronize)) }
    func createItem(
        template: ItemTemplate, contents: FileHandle?, transferID: String,
        _ completion: @escaping (Result<CreatedItem, ProviderFailure>) -> Void
    ) { completion(createAnswer) }
    /// How many `modifyItem` calls reached the agent.
    private(set) var modifyCalls = 0
    func modifyItem(
        identifier: ProviderItemIdentifier, baseVersion: String?,
        changedFields: ProviderItemFields, changes: ItemChanges, contents: FileHandle?,
        transferID: String,
        _ completion: @escaping (Result<ItemView, ProviderFailure>) -> Void
    ) {
        modifyCalls += 1
        completion(.failure(.cannotSynchronize))
    }
    func deleteItem(
        identifier: ProviderItemIdentifier, baseVersion: String?, recursive: Bool,
        _ completion: @escaping (ProviderFailure?) -> Void
    ) { completion(.cannotSynchronize) }
    func cancelTransfer(transferID: String) {}
    func materializedItemsDidChange() {}
    func workingSetAnchorExpired(freshAnchor: String) {}
    func performAction(
        actionIdentifier: String, itemIdentifiers: [ProviderItemIdentifier],
        _ completion: @escaping (ProviderFailure?) -> Void
    ) { completion(.cannotSynchronize) }
}

final class CollectingChangeObserver: ChangeObserving {
    var updated: [ItemView] = []
    var deleted: [ProviderItemIdentifier] = []
    var finishedUpTo: ProviderSyncAnchor?
    var failure: ProviderFailure?

    func didUpdate(_ items: [ItemView]) { updated.append(contentsOf: items) }
    func didDeleteItems(_ identifiers: [ProviderItemIdentifier]) {
        deleted.append(contentsOf: identifiers)
    }
    func finishEnumeratingChanges(upTo anchor: ProviderSyncAnchor, moreComing: Bool) {
        finishedUpTo = anchor
    }
    func finishEnumerating(with failure: ProviderFailure) { self.failure = failure }
}

final class CollectingEnumerationObserver: EnumerationObserving {
    var items: [ItemView] = []
    var didFinish = false
    var finishedUpTo: ProviderPageToken?
    var failure: ProviderFailure?

    func didEnumerate(_ items: [ItemView]) { self.items.append(contentsOf: items) }
    func finishEnumerating(upTo token: ProviderPageToken?) {
        didFinish = true
        finishedUpTo = token
    }
    func finishEnumerating(with failure: ProviderFailure) { self.failure = failure }
}

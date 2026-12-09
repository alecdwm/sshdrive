import AgentCore
import AgentRuntime
import FileProvider
import Foundation
import Index
import ProviderCore
import SFTP
import XPCInterfaces
import XPCProtocols
import Logging

/// The object exported on every accepted XPC connection. One instance per connection, so
/// the agent can call back on that connection (transfer progress, the close-and-reopen
/// protocol of `docs/design/item-index.md`) without a lookup.
final class AgentService: NSObject, SSHDriveAgentProtocol {
    private weak var connection: NSXPCConnection?
    private let manager: DomainManager

    init(connection: NSXPCConnection, manager: DomainManager) {
        self.connection = connection
        self.manager = manager
    }

    /// The extension's side of this connection, for callbacks about `domainIdentifier`,
    /// which the line a failed callback logs starts with.
    private func peer(_ domainIdentifier: String) -> SSHDriveExtensionProtocol? {
        connection?.remoteObjectProxyWithErrorHandler { error in
            Log.agent.error(
                "\(domainIdentifier, privacy: .public): callback to the extension failed: \(error, privacy: .public)")
        } as? SSHDriveExtensionProtocol
    }

    // MARK: Handshake

    func ping(interfaceVersion: Int, reply: @escaping (Int) -> Void) {
        reply(sshDriveXPCInterfaceVersion)
    }

    func indexReady(domainIdentifier: String, reply: @escaping (Bool) -> Void) {
        if ForcedNotReady.shared.isActive(domainIdentifier) {
            Log.agent.notice(
                "\(domainIdentifier, privacy: .public): indexReady -> no (forced by a debug hook)")
            reply(false)
            return
        }
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "indexReady", subject: "")
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                _ = try await runtime.currentSequence()
                call.finish("ready")
                Log.agent.notice(
                    "\(domainIdentifier, privacy: .public): indexReady -> yes")
                reply(true)
            } catch {
                // An agent mid-restore, or one that cannot open the index at all, answers
                // no and the instance falls back to asking us for everything. It asks
                // again, so this is a window and not a verdict.
                call.finish(error: error)
                Log.agent.notice(
                    "\(domainIdentifier, privacy: .public): indexReady -> no: \(String(describing: error), privacy: .public)"
                )
                reply(false)
            }
        }
    }

    // MARK: Enumeration

    func enumerateItems(
        domainIdentifier: String, containerIdentifier: String, pageToken: String?,
        reply: @escaping (SSHDriveItemPage?, Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "enumerateItems", subject: containerIdentifier)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                // Paged, for directories with tens of thousands of entries.
                // A page token is an offset into a listing the agent already holds, so a
                // second page never re-lists the directory.
                let page = try await runtime.enumerateItems(
                    container: containerIdentifier, pageToken: pageToken)
                let anchor = try await runtime.currentSequence()
                call.finish("\(page.items.count) item(s)")
                reply(
                    SSHDriveItemPage(
                        items: page.items, nextPageToken: page.nextPageToken,
                        anchor: String(anchor)), nil)
            } catch {
                call.finish(error: error)
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    func enumerateChanges(
        domainIdentifier: String, containerIdentifier: String, anchor: String,
        reply: @escaping (SSHDriveItemPage?, Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "enumerateChanges", subject: containerIdentifier)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                let result = try await runtime.enumerateChanges(container: containerIdentifier)
                let sequence = try await runtime.currentSequence()
                call.finish("\(result.items.count) changed, \(result.deleted.count) deleted")
                reply(
                    SSHDriveItemPage(
                        items: result.items, deletedIdentifiers: result.deleted,
                        anchor: String(sequence)), nil)
            } catch {
                call.finish(error: error)
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    /// The working-set change stream, answered from the agent's own connection when the
    /// extension's reader cannot answer it (`docs/design/extension.md`).
    ///
    /// Without this fallback an unusable reader means `.serverUnreachable`, and
    /// fileproviderd throttles a change enumeration that keeps failing until the domain
    /// takes no server-side change at all. Both sides run `IndexChangeStream` so the two
    /// answers cannot drift.
    func enumerateWorkingSetChanges(
        domainIdentifier: String, anchor: String,
        reply: @escaping (SSHDriveItemPage?, Error?) -> Void
    ) {
        Task {
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "enumerateWorkingSetChanges",
                subject: anchor)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                let result: (items: [SSHDriveItemSnapshot], deleted: [String], newAnchor: Int64, hasMore: Bool)
                do {
                    result = try await runtime.workingSetChanges(since: Int64(anchor) ?? 0)
                } catch IndexError.syncAnchorExpired {
                    // The one index error the system understands for itself. It has to
                    // cross as an NSFileProviderError, not as one of ours, or the
                    // extension would map it to serverUnreachable and the fresh anchor
                    // would never be handed out.
                    call.finish("syncAnchorExpired")
                    Log.agent.notice(
                        "\(domainIdentifier, privacy: .public): the working set from \(anchor, privacy: .public) is expired"
                    )
                    reply(nil, NSFileProviderError(.syncAnchorExpired) as NSError)
                    return
                }
                call.finish(
                    "\(result.items.count) changed, \(result.deleted.count) deleted, anchor \(result.newAnchor)"
                )
                Log.agent.notice(
                    "\(domainIdentifier, privacy: .public): the extension asked for the working set from \(anchor, privacy: .public); \(result.items.count, privacy: .public) changed, \(result.deleted.count, privacy: .public) deleted, newAnchor \(result.newAnchor, privacy: .public)"
                )
                reply(
                    SSHDriveItemPage(
                        items: result.items, deletedIdentifiers: result.deleted,
                        anchor: String(result.newAnchor), moreComing: result.hasMore), nil)
            } catch {
                call.finish(error: error)
                Log.agent.notice(
                    "\(domainIdentifier, privacy: .public): the working set from \(anchor, privacy: .public) could not be answered: \(String(describing: error), privacy: .public)"
                )
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    func currentAnchor(domainIdentifier: String, reply: @escaping (String?, Error?) -> Void) {
        Task {
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                reply(String(try await runtime.currentSequence()), nil)
            } catch {
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    func item(
        domainIdentifier: String, itemIdentifier: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "item", subject: itemIdentifier)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                let snapshot = try await runtime.snapshot(identifier: itemIdentifier)
                call.finish("ok")
                reply(snapshot, nil)
            } catch {
                call.finish(error: error)
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    // MARK: Transfers

    func fetchContents(
        domainIdentifier: String, itemIdentifier: String, requestedVersion: String?,
        isFileViewerRequest: Bool, isSystemRequest: Bool,
        into destination: FileHandle, transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "fetchContents", subject: itemIdentifier,
                isSystemRequest: isSystemRequest)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                let snapshot = try await runtime.fetchContents(
                    identifier: itemIdentifier, into: destination, transferID: transferID,
                    kind: AgentService.transferClass(
                        isFileViewerRequest: isFileViewerRequest, isSystemRequest: isSystemRequest),
                    progress: progressReporter(transferID: transferID, domainIdentifier: domainIdentifier))
                peer(domainIdentifier)?.transferProgress(
                    transferID: transferID, bytesCompleted: snapshot.size, bytesTotal: snapshot.size)
                call.finish("\(snapshot.size) bytes")
                reply(snapshot, nil)
            } catch {
                call.finish(error: error)
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    /// Foreground transfers come first: a `fetchContents` whose `NSFileProviderRequest`
    /// is a file-viewer request, or is not a system request, is an app or the user opening
    /// the file (`docs/design/sftp.md`). Everything else - the eager downloads of a kept
    /// subtree and anything the system issues on its own - is background.
    static func transferClass(isFileViewerRequest: Bool, isSystemRequest: Bool)
        -> TransferScheduler.Kind
    {
        (isFileViewerRequest || !isSystemRequest) ? .foreground : .background
    }

    /// Byte counts through the callback on the extension's exported object, which the
    /// extension forwards to the `Progress` it returned to the system.
    private func progressReporter(
        transferID: String, domainIdentifier: String
    ) -> @Sendable (Int64, Int64) -> Void {
        let peer = self.peer(domainIdentifier)
        return { completed, total in
            peer?.transferProgress(
                transferID: transferID, bytesCompleted: completed, bytesTotal: total)
        }
    }

    func fetchPartialContents(
        domainIdentifier: String, itemIdentifier: String, offset: Int64, length: Int64,
        into destination: FileHandle, transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "fetchPartialContents", subject: itemIdentifier)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                let snapshot = try await runtime.fetchPartialContents(
                    identifier: itemIdentifier, offset: offset, length: length,
                    into: destination, transferID: transferID,
                    progress: progressReporter(transferID: transferID, domainIdentifier: domainIdentifier))
                call.finish("ok")
                reply(snapshot, nil)
            } catch {
                call.finish(error: error)
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    func createItem(
        domainIdentifier: String, parentIdentifier: String, filename: String, isDirectory: Bool,
        symlinkTarget: String?, fileSystemFlags: NSNumber?, modificationDate: NSNumber?,
        extendedAttributes: [String: Data]?, tagData: Data?, mayAlreadyExist: Bool,
        contents: FileHandle?, transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Bool, Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "createItem", subject: filename)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                let result = try await runtime.createItem(
                    parentIdentifier: parentIdentifier,
                    filename: filename,
                    isDirectory: isDirectory,
                    symlinkTarget: symlinkTarget,
                    fileSystemFlags: fileSystemFlags?.uint64Value,
                    modificationDate: modificationDate.map { Int64($0.doubleValue) },
                    extendedAttributes: extendedAttributes,
                    tagData: tagData,
                    mayAlreadyExist: mayAlreadyExist,
                    contents: contents,
                    transferID: transferID,
                    progress: progressReporter(transferID: transferID, domainIdentifier: domainIdentifier))
                call.finish(result.outcome)
                reply(result.snapshot, result.shouldFetchContent, nil)
                // The conflict copy is a new sibling with an anchor of its own; the
                // signal is what makes the system read that anchor, so Finder shows the
                // copy at once rather than at the next enumeration.
                if result.madeConflictCopy {
                    await manager.signalWorkingSet(locationID: domainIdentifier)
                }
            } catch {
                call.finish(error: error)
                reply(nil, false, sshDriveXPCError(error))
            }
        }
    }

    func modifyItem(
        domainIdentifier: String, itemIdentifier: String, baseVersion: String?,
        changedFields: UInt64, newParentIdentifier: String?, newFilename: String?,
        newFileSystemFlags: NSNumber?, newModificationDate: NSNumber?,
        newExtendedAttributes: [String: Data]?, newTagData: Data?, newSymlinkTarget: String?,
        contents: FileHandle?, transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "modifyItem", subject: itemIdentifier)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                let result = try await runtime.modifyItem(
                    identifier: itemIdentifier,
                    changedFields: ProviderItemFields(rawValue: UInt(changedFields)),
                    baseVersion: baseVersion,
                    newParentIdentifier: newParentIdentifier,
                    newFilename: newFilename,
                    newFileSystemFlags: newFileSystemFlags?.uint64Value,
                    newModificationDate: newModificationDate.map { Int64($0.doubleValue) },
                    newExtendedAttributes: newExtendedAttributes,
                    newTagData: newTagData,
                    newSymlinkTarget: newSymlinkTarget,
                    contents: contents,
                    transferID: transferID,
                    progress: progressReporter(transferID: transferID, domainIdentifier: domainIdentifier))
                call.finish(result.evictAfterReply ? "conflict copy" : "modified")
                reply(result.snapshot, nil)
                // The system believes whatever version a `modifyItem` reply carries, so
                // a conflict copy is only half done when the remote item has been
                // returned (docs/design/writes.md).
                // The eviction is what makes the next open download the remote content,
                // and it must come *after* the reply, or the system records the version
                // it was about to evict.
                if result.evictAfterReply {
                    // The conflict copy is a new sibling with an anchor of its own; the
                    // signal is what makes the system read that anchor, so Finder shows
                    // the copy at once rather than at the next enumeration.
                    await manager.signalWorkingSet(locationID: domainIdentifier)
                    await manager.environment.replica.evictAfterConflict(
                        locationID: domainIdentifier, identifier: itemIdentifier,
                        sleeper: manager.environment.clock)
                }
            } catch {
                call.finish(error: error)
                reply(nil, sshDriveXPCError(error))
            }
        }
    }

    func deleteItem(
        domainIdentifier: String, itemIdentifier: String, baseVersion: String?, recursive: Bool,
        reply: @escaping (Error?) -> Void
    ) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "deleteItem", subject: itemIdentifier)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                try await runtime.deleteItem(identifier: itemIdentifier, recursive: recursive)
                call.finish("deleted")
                reply(nil)
            } catch {
                call.finish(error: error)
                reply(sshDriveXPCError(error))
            }
        }
    }

    func cancelTransfer(transferID: String) {
        Task {
            // A transfer id is a fresh UUID per call and the XPC method carries no domain,
            // so the cancel goes to every started runtime; each scheduler ignores an id it
            // does not hold. Only runtimes that are already up are asked, so a cancel
            // never connects a location.
            for runtime in await manager.startedRuntimes() {
                await runtime.cancel(transferID: transferID)
            }
        }
    }

    // MARK: Signals

    func materializedItemsDidChange(domainIdentifier: String) {
        // The root set's `materialized` reason is every directory that contains at least
        // one materialized file, read from enumeratorForMaterializedItems() and refreshed
        // on this signal (docs/design/root-set.md). The pin safety net hangs off it too.
        Log.agent.debug("materializedItemsDidChange for \(domainIdentifier, privacy: .public)")
        Task { await manager.materializedItemsChanged(locationID: domainIdentifier) }
    }

    func workingSetAnchorExpired(domainIdentifier: String, freshAnchor: String) {
        Task {
            // The authentication deadline's second re-arm trigger is a File Provider
            // request for this domain (docs/design/secrets.md). It sits behind the
            // presence test and its once-a-minute rule, so it is cheap enough on every
            // request. The `CallTiming` it hands back records arrival, outcome and the
            // gap since the previous call of the same kind.
            let call = manager.noteFileProviderRequest(
                domainIdentifier: domainIdentifier, method: "workingSetAnchorExpired", subject: freshAnchor)
            do {
                let runtime = try await manager.runtime(domainIdentifier: domainIdentifier)
                // Handing out a fresh working-set anchor is treated exactly like a
                // reconnect: one full sweep of the root set at once, and every difference
                // from the index becomes an anchor after the fresh one. The detector's
                // next cycle is that sweep; the catch-up walk below is the immediate half,
                // so a fresh anchor is never left waiting for the cadence.
                await manager.requestFullSweep(
                    locationID: domainIdentifier, reason: "working-set anchor expired")
                let changes = try await runtime.runCatchUpSweep()
                call.finish("\(changes) change(s)")
                Log.agent.notice(
                    "\(domainIdentifier, privacy: .public): catch-up sweep after an anchor expiry found \(changes, privacy: .public) change(s)")
                if changes > 0 {
                    await manager.signalWorkingSet(locationID: domainIdentifier)
                }
            } catch {
                call.finish(error: error)
                Log.agent.error(
                    "\(domainIdentifier, privacy: .public): catch-up sweep failed: \(error, privacy: .public)")
            }
        }
    }

    /// The two context-menu entries, forwarded by the extension
    /// (`docs/design/pinning.md`).
    ///
    /// Each acts only on the items it applies to: "Keep Downloaded" pins every selected
    /// item that is not kept and skips the rest, "Don't Keep Downloaded" unpins every
    /// selected item that is kept - which is exactly `pin`/`unpin` semantics per item, so
    /// the same `applyPin` runs and `PinPolicy` decides which marker each one gets
    /// (situations A, D, E for the first; B, C for the second). A mixed selection shows
    /// both entries and each does its own half.
    ///
    /// Finder has no output channel, so nothing is reported back beyond success; the
    /// clearing of nested markers that invariant 2 does is silent here, which section
    /// 7.1.1 accepts and `sshdrive pins` is the way to see.
    func performAction(
        domainIdentifier: String, actionIdentifier: String, itemIdentifiers: [String],
        reply: @escaping (Error?) -> Void
    ) {
        let request: PinPolicy.Request
        switch actionIdentifier {
        case SSHDriveIdentifiers.pinActionID: request = .keep
        case SSHDriveIdentifiers.unpinActionID: request = .dontKeep
        default:
            reply(SSHDriveAgentError.notImplemented.asNSError(
                "Unknown action \(actionIdentifier)."))
            return
        }
        manager.noteFileProviderRequest(
            domainIdentifier: domainIdentifier, method: "performAction",
            subject: actionIdentifier)
        Task {
            do {
                let runtime = try await manager.runtime(
                    domainIdentifier: domainIdentifier)
                var changed = false
                var lookUp: [String] = []
                for identifier in itemIdentifiers {
                    guard let row = try await runtime.row(identifier: identifier) else { continue }
                    let path = String(decoding: row.path, as: UTF8.self)
                    let report = try await runtime.applyPin(pathString: path, request: request)
                    if report["changed"] as? Bool == true {
                        changed = true
                        if request == .keep { lookUp.append(identifier) }
                    }
                }
                if changed {
                    await manager.signalWorkingSet(locationID: domainIdentifier)
                    // The rows always exist here - Finder is acting on items it is showing -
                    // but the eager download still needs the replica lookup for a
                    // subtree the system has not enumerated below the pin.
                    for identifier in lookUp {
                        await manager.environment.replica.lookUpInReplica(
                            locationID: domainIdentifier, identifier: identifier)
                    }
                }
                reply(nil)
            } catch {
                reply(sshDriveXPCError(error))
            }
        }
    }

    // MARK: CLI

    func control(
        command: String, arguments: [String: String], reply: @escaping (Data?, Error?) -> Void
    ) {
        // The terminal, captured while the method is still on the connection: `add`,
        // `set` and `auth` relay the collect connection's prompts back along it.
        let relay = CLIRelay(connection: connection)
        let manager = self.manager
        Task {
            do {
                reply(
                    try await AgentCommandContext.with(manager) {
                        try await ControlCommands.run(
                            command: command, arguments: arguments, relay: relay)
                    },
                    nil)
            } catch {
                reply(nil, sshDriveXPCError(error))
            }
        }
    }
}

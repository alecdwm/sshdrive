#if canImport(Darwin)

import Foundation
import XPCProtocols

/// The agent's interface, exported to the extension, the CLI and askpass alike. One
/// interface rather than three keeps the peer check in one place; what a peer may
/// usefully call is decided by its signing identifier, which the listener has already
/// validated.
///
/// Every method is a request to the agent. The extension answers `item(for:)` and the
/// working-set change stream from the index itself and calls none of these on that path
/// (docs/design/extension.md).
@objc public protocol SSHDriveAgentProtocol {

    // MARK: Handshake

    /// Interface version negotiation. The reply carries the agent's version; a caller
    /// whose own version differs treats the agent as unreachable.
    func ping(interfaceVersion: Int, reply: @escaping (Int) -> Void)

    /// Asked once per extension instance launch, before it opens the index reader
    /// (docs/design/item-index.md). An agent mid-restore answers false, and the instance
    /// serves `.serverUnreachable` and opens nothing until `reopenIndexReader` arrives.
    func indexReady(domainIdentifier: String, reply: @escaping (Bool) -> Void)

    // MARK: Enumeration

    /// `opendir`/`readdir` the mapped path, reconcile with the index, return items.
    /// Records the folder as recently viewed (docs/design/root-set.md).
    @objc(enumerateItemsInDomain:container:pageToken:reply:)
    func enumerateItems(
        domainIdentifier: String,
        containerIdentifier: String,
        pageToken: String?,
        reply: @escaping (SSHDriveItemPage?, Error?) -> Void
    )

    /// The same listing, diffed against the index. This is how a folder refreshes when
    /// Finder shows it.
    @objc(enumerateChangesInDomain:container:anchor:reply:)
    func enumerateChanges(
        domainIdentifier: String,
        containerIdentifier: String,
        anchor: String,
        reply: @escaping (SSHDriveItemPage?, Error?) -> Void
    )

    /// The fallback path for the **working set**: used whenever the extension's own
    /// reader is not usable - the `indexReady` round trip has not come back, the agent
    /// answered no, the schema is newer than this build understands, or the reader could
    /// not be opened at all (docs/design/extension.md).
    ///
    /// Answering `.serverUnreachable` in those cases instead is wrong: it is the honest
    /// answer only when the agent really is out of reach, and fileproviderd throttles a
    /// change enumeration that keeps failing, a run of them taking the domain's event
    /// stream out to tens of minutes, after which nothing the agent finds on the server
    /// reaches Finder at all.
    @objc(enumerateWorkingSetChangesInDomain:anchor:reply:)
    func enumerateWorkingSetChanges(
        domainIdentifier: String,
        anchor: String,
        reply: @escaping (SSHDriveItemPage?, Error?) -> Void
    )

    /// The newest sync anchor, for the enumerator's `currentSyncAnchor` when the reader
    /// cannot answer. Handing the system a 0 there is not free: 0 is an expired anchor as
    /// soon as the oldest surviving row is past it.
    @objc(currentAnchorInDomain:reply:)
    func currentAnchor(domainIdentifier: String, reply: @escaping (String?, Error?) -> Void)

    /// The fallback path for `item(for:)`: used when the extension has no reader, or
    /// found a schema version newer than it understands (docs/design/extension.md).
    @objc(itemInDomain:identifier:reply:)
    func item(
        domainIdentifier: String,
        itemIdentifier: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    )

    // MARK: Transfers

    /// The extension creates the target file in its own temp directory, opens it for
    /// writing and sends the handle; the agent writes through it (docs/design/extension.md).
    ///
    /// `isFileViewerRequest` and `isSystemRequest` come straight off the call's
    /// `NSFileProviderRequest`: the transfer scheduler (docs/design/sftp.md) puts a fetch
    /// that is a file-viewer request, or is not a system request, in the foreground class
    /// - that is an app or the user opening the file - and everything else, the eager
    /// downloads of a kept subtree included, in the background class.
    @objc(fetchContentsInDomain:identifier:requestedVersion:fileViewer:systemRequest:into:transferID:reply:)
    func fetchContents(
        domainIdentifier: String,
        itemIdentifier: String,
        requestedVersion: String?,
        isFileViewerRequest: Bool,
        isSystemRequest: Bool,
        into destination: FileHandle,
        transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    )

    /// A range request, for large media (`fetchPartialContents`).
    @objc(fetchPartialContentsInDomain:identifier:offset:length:into:transferID:reply:)
    func fetchPartialContents(
        domainIdentifier: String,
        itemIdentifier: String,
        offset: Int64,
        length: Int64,
        into destination: FileHandle,
        transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    )

    /// `mkdir`, `symlink`, or upload-to-temp plus a non-overwriting rename into place.
    /// `contents` is nil for a directory or a symlink.
    ///
    /// `fileSystemFlags` decides the mode the temp file is opened with: 0644 for an ordinary
    /// file, 0755 when the local one is executable, as `sftp put` does
    /// (docs/design/writes.md). `modificationDate` is set back onto the file after the
    /// rename, truncated to whole seconds since SFTP v3 carries no more.
    ///
    /// `mayAlreadyExist` is `NSFileProviderCreateItemMayAlreadyExist`: the item the server
    /// already has at the path is answered instead of a collision. The reply's flag is
    /// `shouldFetchContent`, and a nil item with no error refuses the item, which the
    /// system then removes from disk.
    @objc(createItemInDomain:parent:filename:isDirectory:symlinkTarget:fileSystemFlags:modificationDate:extendedAttributes:tagData:mayAlreadyExist:contents:transferID:reply:)
    func createItem(
        domainIdentifier: String,
        parentIdentifier: String,
        filename: String,
        isDirectory: Bool,
        symlinkTarget: String?,
        fileSystemFlags: NSNumber?,
        modificationDate: NSNumber?,
        extendedAttributes: [String: Data]?,
        tagData: Data?,
        mayAlreadyExist: Bool,
        contents: FileHandle?,
        transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Bool, Error?) -> Void
    )

    /// Rename/move, content, attributes or extended attributes, per `changedFields`
    /// (the raw value of NSFileProviderItemFields).
    @objc(modifyItemInDomain:identifier:baseVersion:changedFields:newParent:newFilename:newFileSystemFlags:newModificationDate:newExtendedAttributes:newTagData:newSymlinkTarget:contents:transferID:reply:)
    func modifyItem(
        domainIdentifier: String,
        itemIdentifier: String,
        baseVersion: String?,
        changedFields: UInt64,
        newParentIdentifier: String?,
        newFilename: String?,
        newFileSystemFlags: NSNumber?,
        newModificationDate: NSNumber?,
        newExtendedAttributes: [String: Data]?,
        newTagData: Data?,
        newSymlinkTarget: String?,
        contents: FileHandle?,
        transferID: String,
        reply: @escaping (SSHDriveItemSnapshot?, Error?) -> Void
    )

    /// `remove`, or `rmdir` after a server-side depth-first walk when recursive.
    func deleteItem(
        domainIdentifier: String,
        itemIdentifier: String,
        baseVersion: String?,
        recursive: Bool,
        reply: @escaping (Error?) -> Void
    )

    /// Cancelling the Progress the extension returned, or the extension's connection
    /// invalidating, abandons the SFTP requests in flight (docs/design/extension.md).
    func cancelTransfer(transferID: String)

    // MARK: Signals from the extension

    /// Forwarded so the agent can refresh its root set (docs/design/root-set.md) and the pin
    /// safety net (docs/design/pinning.md).
    func materializedItemsDidChange(domainIdentifier: String)

    /// The extension answered `.syncAnchorExpired` and handed out a fresh anchor. The
    /// agent's response is one full sweep of the root set (docs/design/item-index.md).
    func workingSetAnchorExpired(domainIdentifier: String, freshAnchor: String)

    /// Finder context-menu entries: pin and unpin.
    @objc(performActionInDomain:action:itemIdentifiers:reply:)
    func performAction(
        domainIdentifier: String,
        actionIdentifier: String,
        itemIdentifiers: [String],
        reply: @escaping (Error?) -> Void
    )

    // The askpass path is deliberately NOT on this interface. `sshdrive-askpass` is
    // handed `SSHDriveAskpassProtocol` and nothing else (AskpassProtocol.swift,
    // AskpassService.register), so the process that relays ssh's prompts cannot remove a
    // location or evict a cache, and the processes that can do those cannot ask for a
    // secret (docs/design/secrets.md, docs/design/extension.md).

    // MARK: CLI

    /// The CLI's single channel. `command` is the subcommand path ("doctor",
    /// "debug.mutate", ...), `arguments` its flags, and the reply is JSON. Keeping the
    /// CLI to one method means a new subcommand does not change the interface version.
    @objc(controlCommand:arguments:reply:)
    func control(
        command: String,
        arguments: [String: String],
        reply: @escaping (Data?, Error?) -> Void
    )
}

#endif

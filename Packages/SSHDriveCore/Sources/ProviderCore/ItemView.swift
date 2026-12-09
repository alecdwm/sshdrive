import Foundation
import XPCProtocols

/// An item as the system should see it, built by a field-by-field copy from a finished row
/// or from the snapshot the agent sent (docs/design/extension.md).
///
/// A row is a finished item: no ancestor walk, no access to `capabilities.json`, no second
/// copy of the name, symlink or eviction rules. Everything the system is told about an item
/// is computed here, off Darwin, and the adapter that wears `NSFileProviderItem` reads
/// these properties and nothing else.
public struct ItemView: Equatable, Sendable {
    public var identifier: ProviderItemIdentifier
    public var parentIdentifier: ProviderItemIdentifier
    public var filename: String
    public var contentTypeHint: ProviderContentTypeHint
    public var capabilities: ProviderCapabilities
    public var fileSystemFlags: ProviderFileSystemFlags
    /// nil for a directory: a folder has no document size.
    public var documentSize: Int64?
    /// Whole-second mtime, as SFTP v3 reports it, as seconds since the epoch.
    public var contentModificationDate: Double
    public var contentVersion: String
    public var metadataVersion: String
    /// The Mac-side symlink target after the relative rewrite (docs/design/symlinks.md);
    /// nil otherwise.
    public var symlinkTargetPath: String?
    public var extendedAttributes: [String: Data]
    /// Finder tags. They are never an xattr: the system excludes
    /// `com.apple.metadata:_kMDItemUserTags` from `extendedAttributes` deliberately
    /// (`MQ-044`) and rebuilds that xattr from this on every update, so an item that
    /// returns nothing here loses the user's tags on the next re-download (`MQ-043`).
    public var tagData: Data?
    /// The effective content policy (docs/design/pinning.md). The eager one, not
    /// `allowsEvicting`, is what refuses an eviction (`MQ-024`).
    public var contentPolicy: ProviderContentPolicy
    /// Effective kept state, which is what the Finder action's activation rule tests
    /// through `userInfo.kept` (docs/design/pinning.md, `MQ-055`).
    public var kept: Bool

    public init(
        identifier: ProviderItemIdentifier,
        parentIdentifier: ProviderItemIdentifier,
        filename: String,
        contentTypeHint: ProviderContentTypeHint,
        capabilities: ProviderCapabilities,
        fileSystemFlags: ProviderFileSystemFlags,
        documentSize: Int64?,
        contentModificationDate: Double,
        contentVersion: String,
        metadataVersion: String,
        symlinkTargetPath: String? = nil,
        extendedAttributes: [String: Data] = [:],
        tagData: Data? = nil,
        contentPolicy: ProviderContentPolicy = .unset,
        kept: Bool = false
    ) {
        self.identifier = identifier
        self.parentIdentifier = parentIdentifier
        self.filename = filename
        self.contentTypeHint = contentTypeHint
        self.capabilities = capabilities
        self.fileSystemFlags = fileSystemFlags
        self.documentSize = documentSize
        self.contentModificationDate = contentModificationDate
        self.contentVersion = contentVersion
        self.metadataVersion = metadataVersion
        self.symlinkTargetPath = symlinkTargetPath
        self.extendedAttributes = extendedAttributes
        self.tagData = tagData
        self.contentPolicy = contentPolicy
        self.kept = kept
    }

    /// The decoration a kept item carries, the pin badge. It follows the *kept* state, not
    /// the marker: an excluded folder inside a kept one shows no badge and its kept parent
    /// still does (docs/design/pinning.md). The identifier is declared under
    /// `NSFileProviderDecorations` in the appex's Info.plist and an item that returns one
    /// that is not declared there gets no badge and no error (`MQ-056`), which is why the
    /// spelling comes from `SSHDriveIdentifiers` and not from a literal.
    public var decorations: [String] {
        kept ? [SSHDriveIdentifiers.keptDecorationID] : []
    }

    /// What the Finder action's activation rule binds to (docs/design/pinning.md).
    public var userInfoKept: Bool { kept }

    /// The one conversion between the wire value and the system's view. Both the
    /// extension's direct index reader and the XPC fallback produce an item this way, so
    /// the two paths cannot drift.
    ///
    /// The root's filename is the domain's display name; every other item's is its own,
    /// because the row for the location root carries an empty name.
    public init(snapshot: SSHDriveItemSnapshot, rootDisplayName: String) {
        let name = snapshot.filename.isEmpty ? rootDisplayName : snapshot.filename
        let hint: ProviderContentTypeHint
        if snapshot.isDirectory {
            hint = .folder
        } else if snapshot.isSymlink {
            hint = .symbolicLink
        } else {
            let ext = (name as NSString).pathExtension
            hint = ext.isEmpty ? .data : .filenameExtension(ext)
        }
        self.init(
            identifier: ProviderItemIdentifier(
                snapshot.identifier == ProviderItemIdentifier.rootContainer.rawValue
                    ? ProviderItemIdentifier.rootContainer.rawValue : snapshot.identifier),
            parentIdentifier: ProviderItemIdentifier(snapshot.parentIdentifier),
            filename: name,
            contentTypeHint: hint,
            capabilities: ProviderCapabilities(
                rawValue: UInt(truncatingIfNeeded: snapshot.capabilities)),
            fileSystemFlags: ProviderFileSystemFlags(
                rawValue: UInt(truncatingIfNeeded: snapshot.fileSystemFlags)),
            documentSize: snapshot.isDirectory ? nil : snapshot.size,
            contentModificationDate: Double(snapshot.mtime),
            contentVersion: snapshot.contentVersion,
            metadataVersion: snapshot.metadataVersion,
            symlinkTargetPath: snapshot.linkTarget,
            extendedAttributes: snapshot.extendedAttributes,
            tagData: snapshot.tagData,
            contentPolicy: ProviderContentPolicy(rawValue: snapshot.contentPolicyRawValue)
                ?? .inherited,
            kept: snapshot.kept)
    }
}

/// What a `createItem` is asked to make, with the Apple item template already read
/// (docs/design/writes.md).
public struct ItemTemplate: Equatable, Sendable {
    public var parentIdentifier: ProviderItemIdentifier
    public var filename: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var symlinkTarget: String?
    /// The mode the temp file is opened with: 0644 for an ordinary file, 0755 when the
    /// local one is executable, as `sftp put` does (docs/design/writes.md).
    public var fileSystemFlags: UInt64?
    /// Set back onto the file after the rename, truncated to whole seconds since SFTP v3
    /// carries no more.
    public var modificationDate: Double?
    public var extendedAttributes: [String: Data]?
    public var tagData: Data?
    /// Whether the system passed a contents URL with the create. A reimported file whose
    /// bytes are on disk comes with one, an empty file included, and a dataless file, a
    /// directory or a link without (`MQ-089`).
    public var contentsOffered: Bool
    /// `NSFileProviderCreateItemMayAlreadyExist`: the system found the item on disk and
    /// does not know whether the server has it, after `reimportItems(below:)` or when two
    /// directories merge. The agent answers with the item the server already has at the
    /// path when it is the same kind (docs/design/writes.md).
    public var mayAlreadyExist: Bool

    public init(
        parentIdentifier: ProviderItemIdentifier,
        filename: String,
        isDirectory: Bool,
        isSymlink: Bool,
        symlinkTarget: String? = nil,
        fileSystemFlags: UInt64? = nil,
        modificationDate: Double? = nil,
        extendedAttributes: [String: Data]? = nil,
        tagData: Data? = nil,
        contentsOffered: Bool = false,
        mayAlreadyExist: Bool = false
    ) {
        self.parentIdentifier = parentIdentifier
        self.filename = filename
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.symlinkTarget = symlinkTarget
        self.fileSystemFlags = fileSystemFlags
        self.modificationDate = modificationDate
        self.extendedAttributes = extendedAttributes
        self.tagData = tagData
        self.contentsOffered = contentsOffered
        self.mayAlreadyExist = mayAlreadyExist
    }
}

/// What a `createItem` answers (docs/design/writes.md).
public struct CreatedItem: Equatable, Sendable {
    /// Nil only for an item offered with `mayAlreadyExist` that has no content on disk and
    /// nothing at its path on the server: the system then removes it from disk.
    /// `ProviderService` fails any other create answered with nil.
    public var item: ItemView?
    /// The bytes on disk are not the returned item's, so the system is to fetch the
    /// item's own: a reimported file whose server copy has moved on.
    public var shouldFetchContent: Bool

    public init(item: ItemView?, shouldFetchContent: Bool = false) {
        self.item = item
        self.shouldFetchContent = shouldFetchContent
    }
}

/// What a `modifyItem` carries beyond its `changedFields` (docs/design/writes.md).
public struct ItemChanges: Equatable, Sendable {
    public var newParentIdentifier: ProviderItemIdentifier?
    public var newFilename: String?
    public var newFileSystemFlags: UInt64?
    public var newModificationDate: Double?
    public var newExtendedAttributes: [String: Data]?
    public var newTagData: Data?
    public var newSymlinkTarget: String?
    /// Whether the system passed a contents URL with the change. A content change comes
    /// with one, a file emptied to nothing included, and a change to metadata alone
    /// without (`MQ-092`).
    public var contentsOffered: Bool

    public init(
        newParentIdentifier: ProviderItemIdentifier? = nil,
        newFilename: String? = nil,
        newFileSystemFlags: UInt64? = nil,
        newModificationDate: Double? = nil,
        newExtendedAttributes: [String: Data]? = nil,
        newTagData: Data? = nil,
        newSymlinkTarget: String? = nil,
        contentsOffered: Bool = false
    ) {
        self.newParentIdentifier = newParentIdentifier
        self.newFilename = newFilename
        self.newFileSystemFlags = newFileSystemFlags
        self.newModificationDate = newModificationDate
        self.newExtendedAttributes = newExtendedAttributes
        self.newTagData = newTagData
        self.newSymlinkTarget = newSymlinkTarget
        self.contentsOffered = contentsOffered
    }
}

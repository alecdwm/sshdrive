import Foundation
import SFTP

/// What a `createItem` does with what the server already holds at its path: every create
/// offered with `NSFileProviderCreateItemMayAlreadyExist`, and an ordinary create whose
/// name the server holds (docs/design/writes.md#a-name-the-server-already-holds).
///
/// The system sends the option for every item it finds on disk after
/// `reimportItems(below:)`, and for the children of two directories it merges. A taken
/// name answered `.filenameCollision` is retried for ever, and the error that carries the
/// server's item makes the system rename the server's item (measured on macOS 27.2,
/// 2026-12-09), so here the server's item is the answer wherever the disk's could be a
/// copy of it, and an item on disk that could be the user's own goes beside it as a
/// conflict copy first. Nothing the disk holds is dropped unless it is dataless.
public enum ReimportMatch: Equatable, Sendable {
    /// Nothing is at the path on the server: the ordinary create.
    case create
    /// A file with no content on disk, and nothing at the path on the server, or only an
    /// item of another kind or one the Mac is not shown. It is answered with no item and
    /// the system removes it from disk; it held nothing of the user's. Only a reimported
    /// file is offered without its content.
    case refuse
    /// The server's item is the answer. `fetch` when the disk holds content the server
    /// has since replaced, which the system then fetches.
    case adopt(fetch: Bool)
    /// The disk holds a file or a link target that may be an edit the server never saw.
    /// It is written beside the server's item as a conflict copy, and the server's item is
    /// the answer.
    case conflictCopy
    /// Another kind of item holds the name, or one the Mac is not shown: a name only
    /// case or normalisation tells apart from another, or a link out of the share. The
    /// disk's item is written beside it under the conflict copy's name and is the answer,
    /// since the server's item cannot be: answered with an item of another kind, the
    /// system would have to turn the disk's item into it, and a hidden one it may not see.
    case divert

    /// What the system offers, read off the item template and the contents it passed.
    public struct Offered: Equatable, Sendable {
        public var type: SFTPFileType
        /// The size of the file's content on disk; nil for a directory, a link, and a file
        /// that is dataless on disk, which the system offers with no contents.
        public var size: Int64?
        /// The modification date on disk, in whole seconds.
        public var mtime: Int64?
        /// A link's target as the Mac has it.
        public var symlinkTarget: String?

        public init(
            type: SFTPFileType, size: Int64? = nil, mtime: Int64? = nil,
            symlinkTarget: String? = nil
        ) {
            self.type = type
            self.size = size
            self.mtime = mtime
            self.symlinkTarget = symlinkTarget
        }
    }

    /// Size and mtime of a row: the version of the item the disk was last given.
    public struct Recorded: Equatable, Sendable {
        public var size: Int64
        public var mtime: Int64

        public init(size: Int64, mtime: Int64) {
            self.size = size
            self.mtime = mtime
        }
    }

    /// - Parameters:
    ///   - offered: what the disk holds.
    ///   - server: the `lstat` of the path, nil when nothing is there.
    ///   - serverTarget: the server link's target as the Mac would be given it.
    ///   - serverHidden: the server's item is one the Mac is not shown.
    ///   - recorded: the row the agent holds for the path, for an item the system had on
    ///     disk already; nil for an ordinary create, whose item is new.
    ///
    /// Size and whole-second mtime decide whether two files are one, as the conflict
    /// check does for a save. A file on disk that matches the row is the last version the
    /// Mac was given, unedited, so a server that has moved on since replaces it; one that
    /// matches neither the server nor the row, or with no row to compare, may be an edit.
    public static func decide(
        offered: Offered, server: SFTPFileAttributes?, serverTarget: String? = nil,
        serverHidden: Bool = false, recorded: Recorded?
    ) -> ReimportMatch {
        guard let server else {
            return offered.type == .file && offered.size == nil ? .refuse : .create
        }
        guard server.type == offered.type, !serverHidden else {
            return offered.type == .file && offered.size == nil ? .refuse : .divert
        }
        switch offered.type {
        case .directory:
            return .adopt(fetch: false)
        case .symlink:
            return offered.symlinkTarget == serverTarget ? .adopt(fetch: false) : .conflictCopy
        case .file, .other:
            guard let size = offered.size else { return .adopt(fetch: false) }
            if size == server.size, offered.mtime == server.mtime {
                return .adopt(fetch: false)
            }
            if let recorded, size == recorded.size, offered.mtime == recorded.mtime {
                return .adopt(fetch: true)
            }
            return .conflictCopy
        }
    }
}

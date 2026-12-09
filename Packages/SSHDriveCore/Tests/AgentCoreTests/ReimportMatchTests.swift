import XCTest
import SFTP

@testable import AgentCore

/// `ReimportMatch` (docs/design/writes.md#reimported-items): what a `createItem` offered
/// with `mayAlreadyExist` does with what the server holds at its path. Scenario D17 runs
/// it end to end; this pins the table.
final class ReimportMatchTests: XCTestCase {

    private func server(
        _ type: SFTPFileType, size: Int64 = 4, mtime: Int64 = 1_000
    ) -> SFTPFileAttributes {
        SFTPFileAttributes(
            type: type, size: size, mtime: mtime, mode: 0o644, uid: 501, gid: 20,
            mtimeNanoseconds: nil, inode: nil, symlinkTarget: nil)
    }

    private let row = ReimportMatch.Recorded(size: 4, mtime: 1_000)

    func testNothingOnTheServerCreatesUnlessTheDiskHoldsNothingEither() {
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .file, size: 3, mtime: 5), server: nil, recorded: row),
            .create)
        XCTAssertEqual(
            ReimportMatch.decide(offered: .init(type: .directory), server: nil, recorded: nil),
            .create)
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .symlink, symlinkTarget: "a"), server: nil, recorded: nil),
            .create)
        XCTAssertEqual(
            ReimportMatch.decide(offered: .init(type: .file), server: nil, recorded: row),
            .refuse, "a dataless file the server no longer has holds nothing of the user's")
    }

    func testAFileIsTheServersUnlessItMayBeAnEdit() {
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .file), server: server(.file), recorded: row),
            .adopt(fetch: false), "dataless on disk")
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .file, size: 9, mtime: 2_000),
                server: server(.file, size: 9, mtime: 2_000), recorded: row),
            .adopt(fetch: false), "the same size and mtime as the server's")
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .file, size: 4, mtime: 1_000),
                server: server(.file, size: 9, mtime: 2_000), recorded: row),
            .adopt(fetch: true), "the version the Mac was last given, which the server replaced")
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .file, size: 4, mtime: 1_060),
                server: server(.file, size: 9, mtime: 2_000), recorded: row),
            .conflictCopy, "neither the server's nor the row's")
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .file, size: 4, mtime: 1_000),
                server: server(.file, size: 9, mtime: 2_000), recorded: nil),
            .conflictCopy, "with no row there is nothing to say the disk's copy is unedited")
    }

    func testDirectoriesAndLinks() {
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .directory), server: server(.directory), recorded: nil),
            .adopt(fetch: false))
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .symlink, symlinkTarget: "a"), server: server(.symlink),
                serverTarget: "a", recorded: nil),
            .adopt(fetch: false))
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .symlink, symlinkTarget: "b"), server: server(.symlink),
                serverTarget: "a", recorded: nil),
            .conflictCopy)
    }

    func testAnotherKindOrAHiddenItemHoldsTheName() {
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .file, size: 1, mtime: 1), server: server(.directory),
                recorded: nil),
            .collision)
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .directory), server: server(.file), recorded: nil),
            .collision)
        XCTAssertEqual(
            ReimportMatch.decide(
                offered: .init(type: .symlink, symlinkTarget: "/etc"), server: server(.symlink),
                serverTarget: nil, serverHidden: true, recorded: nil),
            .collision, "a link out of the share is never shown, so the name stays taken")
    }
}

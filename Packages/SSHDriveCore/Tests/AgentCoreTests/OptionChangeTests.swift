import XCTest

@testable import AgentCore
import SSHProcess

/// Whether `sshdrive set <name> option add|remove` checks the connection before it saves
/// (docs/design/cli.md): only when `ssh -G` resolves a different account, key or route
/// with the edit, or cannot resolve the location at all.
final class OptionChangeTests: XCTestCase {

    /// `ssh -G` of `nas` as the agent runs it, with `edits` laid over it: a keyword set to
    /// nil is one `ssh` does not print.
    private func resolution(_ edits: [String: [String]?] = [:]) -> SSHConfigResolution {
        var values: [String: [String]] = [
            "host": ["nas"],
            "hostname": ["nas"],
            "user": ["alec"],
            "port": ["2201"],
            "identityfile": ["~/.ssh/id_rsa", "~/.ssh/id_ed25519"],
            "proxyjump": ["none"],
            "serveraliveinterval": ["0"],
            "ciphers": ["chacha20-poly1305@openssh.com,aes256-gcm@openssh.com"],
        ]
        for (keyword, value) in edits { values[keyword] = value }
        return SSHConfigResolution(values: values)
    }

    func testAnOptionThatMovesNothingTheAccountDependsOnIsNotChecked() {
        let change = OptionChange(
            before: resolution(),
            after: resolution([
                "serveraliveinterval": ["15"], "ciphers": ["aes256-gcm@openssh.com"],
            ]))
        XCTAssertEqual(change, .unchanged)
        XCTAssertFalse(change.requiresCollectConnection)
        XCTAssertNil(change.reason)
    }

    func testEachOfTheAccountTheKeysAndTheRouteIsChecked() {
        let moves: [(String, [String]?)] = [
            ("user", ["bob"]),
            ("hostname", ["nas.example.internal"]),
            ("port", ["2222"]),
            ("identityfile", ["~/.ssh/id_lab"]),
            ("proxyjump", ["alec@bastion:2301"]),
            ("proxycommand", ["nc -X 5 -x proxy:1080 %h %p"]),
        ]
        for (keyword, value) in moves {
            let change = OptionChange(before: resolution(), after: resolution([keyword: value]))
            XCTAssertEqual(change, .moved([keyword]), keyword)
            XCTAssertTrue(change.requiresCollectConnection, keyword)
        }
    }

    /// `ssh` offers the keys in the order it prints them, so a reorder is a move.
    func testTheIdentityFilesAreComparedInOrder() {
        let change = OptionChange(
            before: resolution(),
            after: resolution(["identityfile": ["~/.ssh/id_ed25519", "~/.ssh/id_rsa"]]))
        XCTAssertEqual(change, .moved(["identityfile"]))
    }

    /// A `ProxyCommand` that appears where there was none, or goes, is a move as much as
    /// one whose text changes.
    func testAKeywordThatAppearsOrGoesIsAMove() {
        XCTAssertEqual(
            OptionChange(
                before: resolution(), after: resolution(["proxycommand": ["/usr/bin/nc %h %p"]])),
            .moved(["proxycommand"]))
        XCTAssertEqual(
            OptionChange(before: resolution(), after: resolution(["identityfile": nil])),
            .moved(["identityfile"]))
    }

    func testEveryMoveIsNamedInOrder() {
        let change = OptionChange(
            before: resolution(),
            after: resolution([
                "proxyjump": ["bastion"], "hostname": ["lab"], "port": ["22"],
            ]))
        XCTAssertEqual(change, .moved(["hostname", "port", "proxyjump"]))
        XCTAssertEqual(change.reason, "ssh -G resolves a different hostname, port and proxyjump with it")
        XCTAssertEqual(
            OptionChange(before: resolution(), after: resolution(["hostname": ["lab"]])).reason,
            "ssh -G resolves a different hostname with it")
    }

    /// An `ssh -G` that fails before the edit or after it says nothing about what the edit
    /// moves, so it is checked.
    func testAResolutionThatCannotBeReadIsChecked() {
        for (before, after) in [
            (nil, resolution()), (resolution(), nil), (nil, nil),
        ] as [(SSHConfigResolution?, SSHConfigResolution?)] {
            let change = OptionChange(before: before, after: after)
            XCTAssertEqual(change, .unreadable)
            XCTAssertTrue(change.requiresCollectConnection)
            XCTAssertEqual(change.reason, "ssh -G failed with it or without it")
        }
    }
}

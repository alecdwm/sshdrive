import XCTest

@testable import AgentCore
import SSHProcess

/// Whether `sshdrive set <name> option add|remove` checks the connection before it saves
/// (docs/design/cli.md): whenever `ssh -G` resolves anything differently with the edit,
/// apart from the fixed override set and a short list of keywords that cannot change the
/// login, and whenever it cannot resolve the location at all.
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
            "tcpkeepalive": ["yes"],
            "ciphers": ["chacha20-poly1305@openssh.com,aes256-gcm@openssh.com"],
            "pubkeyauthentication": ["true"],
            "identityagent": ["/Users/alec/.1password/agent.sock"],
        ]
        for (keyword, value) in edits { values[keyword] = value }
        return SSHConfigResolution(values: values)
    }

    private func change(_ edits: [String: [String]?], identityAgentNone: Bool = true)
        -> OptionChange
    {
        OptionChange(
            before: resolution(), after: resolution(edits), identityAgentNone: identityAgentNone)
    }

    /// The fixed override set never reaches `ssh` from the location, and the safe list
    /// cannot change the login, so an edit of either asks for nothing.
    func testAnOptionThatChangesNothingTheLoginCanDependOnIsNotChecked() {
        let edits: [[String: [String]?]] = [
            ["serveraliveinterval": ["15"]],
            ["serveralivecountmax": ["5"]],
            ["stricthostkeychecking": ["no"]],
            ["controlmaster": ["auto"], "controlpath": ["~/.ssh/%C"]],
            ["batchmode": ["yes"]],
            ["tcpkeepalive": ["no"]],
            ["compression": ["yes"]],
            ["ipqos": ["throughput"]],
            ["setenv": ["LANG=C"]],
            ["sendenv": ["LC_*", "LANG"]],
            ["serveraliveinterval": ["15"], "compression": ["yes"], "ipqos": ["af21"]],
        ]
        for edit in edits {
            let change = change(edit)
            XCTAssertEqual(change, .unchanged, "\(edit)")
            XCTAssertFalse(change.requiresCollectConnection)
            XCTAssertNil(change.reason)
        }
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
            let change = change([keyword: value])
            XCTAssertEqual(change, .moved([keyword]), keyword)
            XCTAssertTrue(change.requiresCollectConnection, keyword)
        }
    }

    /// Any other keyword can decide whether the server lets the location in, and one
    /// nobody has classified counts as well.
    func testEveryOtherKeywordIsChecked() {
        let moves: [(String, [String]?)] = [
            ("preferredauthentications", ["password"]),
            ("pubkeyauthentication", ["false"]),
            ("identitiesonly", ["yes"]),
            ("certificatefile", ["~/.ssh/id_ed25519-cert.pub"]),
            ("hostkeyalias", ["nas.example.internal"]),
            ("kbdinteractiveauthentication", ["no"]),
            ("ciphers", ["aes256-gcm@openssh.com"]),
            ("kexalgorithms", ["sntrup761x25519-sha512@openssh.com"]),
            ("addressfamily", ["inet6"]),
            ("somekeywordofthefuture", ["yes"]),
        ]
        for (keyword, value) in moves {
            let change = change([keyword: value])
            XCTAssertEqual(change, .moved([keyword]), keyword)
            XCTAssertTrue(change.requiresCollectConnection, keyword)
        }
    }

    /// `IdentityAgent=none` is on every command line of a location that does not use the
    /// key agent, so its `IdentityAgent` never reaches `ssh`; through the key agent, it
    /// names the agent the login depends on.
    func testIdentityAgentCountsOnlyForALocationThatUsesTheKeyAgent() {
        let edit: [String: [String]?] = ["identityagent": ["/Users/alec/.ssh/agent.sock"]]
        XCTAssertEqual(change(edit, identityAgentNone: true), .unchanged)
        XCTAssertEqual(change(edit, identityAgentNone: false), .moved(["identityagent"]))
    }

    /// `ssh` offers the keys in the order it prints them, so a reorder is a move.
    func testTheIdentityFilesAreComparedInOrder() {
        XCTAssertEqual(
            change(["identityfile": ["~/.ssh/id_ed25519", "~/.ssh/id_rsa"]]),
            .moved(["identityfile"]))
    }

    /// A `ProxyCommand` that appears where there was none, or goes, is a move as much as
    /// one whose text changes.
    func testAKeywordThatAppearsOrGoesIsAMove() {
        XCTAssertEqual(change(["proxycommand": ["/usr/bin/nc %h %p"]]), .moved(["proxycommand"]))
        XCTAssertEqual(change(["identityfile": nil]), .moved(["identityfile"]))
        XCTAssertEqual(change(["pubkeyauthentication": nil]), .moved(["pubkeyauthentication"]))
    }

    /// The account, the keys and the route first, then the rest alphabetically.
    func testEveryMoveIsNamedInOrder() {
        let change = change([
            "proxyjump": ["bastion"], "hostname": ["lab"], "port": ["22"],
            "preferredauthentications": ["password"], "ciphers": ["aes128-ctr"],
            "serveraliveinterval": ["30"],
        ])
        XCTAssertEqual(
            change, .moved(["hostname", "port", "proxyjump", "ciphers", "preferredauthentications"]))
        XCTAssertEqual(
            change.reason,
            "ssh -G resolves hostname, port, proxyjump, ciphers and preferredauthentications "
                + "differently with it")
        XCTAssertEqual(
            self.change(["hostname": ["lab"]]).reason,
            "ssh -G resolves hostname differently with it")
    }

    /// An `ssh -G` that fails before the edit or after it says nothing about what the edit
    /// changes, so it is checked.
    func testAResolutionThatCannotBeReadIsChecked() {
        for (before, after) in [
            (nil, resolution()), (resolution(), nil), (nil, nil),
        ] as [(SSHConfigResolution?, SSHConfigResolution?)] {
            let change = OptionChange(before: before, after: after, identityAgentNone: true)
            XCTAssertEqual(change, .unreadable)
            XCTAssertTrue(change.requiresCollectConnection)
            XCTAssertEqual(change.reason, "ssh -G failed with it or without it")
        }
    }

    /// The keywords left out as overridden are exactly the ones the master writes with a
    /// value of its own ahead of the location's options: everything on its command line
    /// but the control socket's path, the destination's user, port and key file, and the
    /// options the location brought.
    func testTheOverriddenKeywordsAreTheOnesTheMasterWritesFirst() {
        func keywords(_ arguments: [String]) -> [String] {
            zip(arguments, arguments.dropFirst()).compactMap { flag, pair in
                guard flag == "-o", let equals = pair.firstIndex(of: "=") else { return nil }
                return String(pair[pair.startIndex ..< equals]).lowercased()
            }
        }
        let options = ["-o", "Ciphers=aes256-gcm@openssh.com", "-o", "TCPKeepAlive=no"]
        for identityAgentNone in [true, false] {
            let master = SSHCommandBuilder.master(
                target: SSHTarget(
                    host: "nas", user: "alec", port: 2201, identityFile: "/Users/alec/.ssh/id_nas",
                    sshOptions: options, identityAgentNone: identityAgentNone),
                controlPath: "/tmp/sshdrive-12345678")
            let written = Set(keywords(master.arguments))
                .subtracting(["user", "port", "identityfile"])
                .subtracting(keywords(options))
            XCTAssertEqual(
                written, OptionChange.overridden(identityAgentNone: identityAgentNone),
                "identityAgentNone \(identityAgentNone)")
        }
    }

    /// The account and the route say which server the location reaches, and a move of
    /// either re-creates the domain; the keys and every other keyword reach the same
    /// files. An unreadable resolution cannot be told apart from a move.
    func testOnlyTheAccountAndTheRouteMoveTheServer() {
        let servers: [(String, [String]?)] = [
            ("user", ["bob"]),
            ("hostname", ["nas.example.internal"]),
            ("port", ["2222"]),
            ("proxyjump", ["alec@bastion:2301"]),
            ("proxycommand", ["nc -X 5 -x proxy:1080 %h %p"]),
        ]
        for (keyword, value) in servers {
            XCTAssertTrue(change([keyword: value]).movesServer, keyword)
            XCTAssertTrue(
                change([keyword: value, "identityfile": ["~/.ssh/id_lab"]]).movesServer,
                "\(keyword) with a new key")
        }
        let logins: [[String: [String]?]] = [
            ["identityfile": ["~/.ssh/id_lab"]],
            ["identityfile": ["~/.ssh/id_ed25519", "~/.ssh/id_rsa"]],
            ["preferredauthentications": ["password"]],
            ["certificatefile": ["~/.ssh/id_ed25519-cert.pub"]],
            ["hostkeyalias": ["nas.example.internal"]],
            ["ciphers": ["aes256-gcm@openssh.com"], "pubkeyauthentication": ["false"]],
            ["serveraliveinterval": ["15"]],
        ]
        for edit in logins {
            XCTAssertFalse(change(edit).movesServer, "\(edit)")
        }
        XCTAssertFalse(
            change(["identityagent": ["/tmp/agent"]], identityAgentNone: false).movesServer)
        XCTAssertTrue(
            OptionChange(before: resolution(), after: nil, identityAgentNone: true).movesServer)
        XCTAssertEqual(
            Set(OptionChange.serverKeywords),
            Set(OptionChange.keywords).subtracting(["identityfile"]))
    }

    /// The safe list is a short list of its own: none of it is overridden anyway, none of
    /// it names the account, a key or the route, and each entry says why it is safe.
    func testTheSafeKeywordsAreTheirOwnList() {
        let safe = Set(OptionChange.safe.keys)
        XCTAssertEqual(safe, ["compression", "ipqos", "sendenv", "setenv", "tcpkeepalive"])
        XCTAssertTrue(safe.isDisjoint(with: OptionChange.overridden(identityAgentNone: true)))
        XCTAssertTrue(safe.isDisjoint(with: OptionChange.keywords))
        for (keyword, reason) in OptionChange.safe {
            XCTAssertEqual(keyword, keyword.lowercased(), "as ssh -G prints it")
            XCTAssertFalse(reason.isEmpty, keyword)
        }
    }
}

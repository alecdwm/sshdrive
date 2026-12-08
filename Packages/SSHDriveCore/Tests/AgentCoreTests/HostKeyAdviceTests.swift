import Foundation
import XCTest
@testable import AgentCore

/// The commands `status` prints under a location stopped on a host key
/// (docs/design/secrets.md).
final class HostKeyAdviceTests: XCTestCase {

    /// OpenSSH's lines for a changed key (`warn_changed_key`, then `check_host_key`), as a
    /// master at `LogLevel=ERROR` prints them, every line ending CRLF (`SQ-035`).
    static func changedKey(_ name: String) -> String {
        [
            "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@",
            "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @",
            "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@",
            "IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!",
            "Someone could be eavesdropping on you right now (man-in-the-middle attack)!",
            "It is also possible that a host key has just been changed.",
            "The fingerprint for the ED25519 key sent by the remote host is",
            "SHA256:1111111111111111111111111111111111111111111.",
            "Please contact your system administrator.",
            "Add correct host key in /Users/alec/.ssh/known_hosts to get rid of this message.",
            "Offending ED25519 key in /Users/alec/.ssh/known_hosts:3",
            "Host key for \(name) has changed and you have requested strict checking.",
            "Host key verification failed.",
        ].map { $0 + "\r\n" }.joined()
    }

    /// The old entry goes first, then `auth` asks about the new key. The text arrives as
    /// the gate's sentence, `ssh`'s words behind its own prefix.
    func testAChangedKeyIsRemovedThenAcceptedWithAuth() {
        let advice = HostKeyAdvice.advice(
            lastError: "ssh failed (hostKeyFailed): " + Self.changedKey("nas.local"),
            host: "nas", port: nil, locationName: "nas")
        XCTAssertEqual(advice?.commands, ["ssh-keygen -R nas.local", "sshdrive auth nas"])
        XCTAssertEqual(
            advice?.problem,
            "the server's host key changed. If the server really has a new key, run:")
    }

    /// `ssh-keygen -R` needs the name `known_hosts` holds the key under, which `ssh`'s own
    /// sentence gives: a `HostKeyAlias`, or `[host]:port` off port 22, never the alias of
    /// `~/.ssh/config` the location was added with. `[nas.local]:2201` is a glob to a shell
    /// (zsh refuses the line with `no matches found`), so it is quoted, as is a location
    /// name with a space in it.
    func testTheEntryIsNamedAsKnownHostsHoldsItAndQuotedForTheShell() {
        XCTAssertEqual(
            HostKeyAdvice.advice(
                lastError: Self.changedKey("[nas.local]:2201"), host: "nas", port: 2201,
                locationName: "My NAS")?.commands,
            ["ssh-keygen -R '[nas.local]:2201'", "sshdrive auth 'My NAS'"])
        XCTAssertEqual(
            HostKeyAdvice.advice(
                lastError: Self.changedKey("nas-key"), host: "nas", port: nil,
                locationName: "nas")?.commands.first,
            "ssh-keygen -R nas-key")
        XCTAssertEqual(HostKeyAdvice.changedKeyName(in: Self.changedKey("10.0.0.5")), "10.0.0.5")
    }

    /// Without `ssh`'s sentence the location's own host stands in, spelled as
    /// `known_hosts` spells a host with no `HostKeyAlias`.
    func testWithoutSshsSentenceTheLocationsHostStandsIn() {
        let banner = "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\r\n"
        for (port, name): (Int?, String) in [
            (2201, "'[nas.local]:2201'"), (22, "nas.local"), (nil, "nas.local"),
        ] {
            XCTAssertEqual(
                HostKeyAdvice.advice(
                    lastError: banner, host: "nas.local", port: port, locationName: "nas")?
                    .commands.first,
                "ssh-keygen -R \(name)")
        }
        XCTAssertNil(HostKeyAdvice.changedKeyName(in: banner))
    }

    /// A key `known_hosts` does not hold has nothing to remove: `auth` asks the question.
    func testAnUnknownKeyIsAcceptedWithAuthAlone() {
        let stderr = "No ED25519 host key is known for nas.local and you have requested "
            + "strict checking.\r\nHost key verification failed.\r\n"
        let advice = HostKeyAdvice.advice(
            lastError: "ssh failed (hostKeyFailed): " + stderr, host: "nas.local", port: nil,
            locationName: "nas")
        XCTAssertEqual(advice?.commands, ["sshdrive auth nas"])
        XCTAssertEqual(
            advice?.problem,
            "the server's host key is not in known_hosts. To check its fingerprint and accept "
                + "it, run:")
        XCTAssertFalse(HostKeyAdvice.isChangedKey(stderr))
    }

    /// Neither command changes the key types a server offers, and a warning on a
    /// connection that went ahead is not a stop.
    func testNothingWhereNeitherCommandHelps() {
        for text in [
            "Unable to negotiate with 192.168.1.10 port 22: no matching host key type found. "
                + "Their offer: ssh-rsa,ssh-dss\r\n",
            "Warning: the ED25519 host key for 'nas.local' differs from the key for the IP "
                + "address '192.168.1.10'\r\n",
            "alec@nas.local: Permission denied (publickey,password).\r\n",
            "none",
            "",
        ] {
            XCTAssertNil(
                HostKeyAdvice.advice(
                    lastError: text, host: "nas.local", port: nil, locationName: "nas"),
                text)
        }
        XCTAssertNil(
            HostKeyAdvice.advice(lastError: nil, host: "nas.local", port: nil, locationName: "nas"))
    }
}

import XCTest
@testable import SSHProcess

/// Each hop of a `ProxyJump`, read as `ssh` reads it (SQ-090). `ssh -G` prints the last
/// hop of a chain as `[user@]host[:port]` and every earlier one as it was written, so a
/// hop in the `ssh://` form, or a plain one with an empty port, reaches the chain builder
/// from any position but the last.
final class JumpHopSyntaxTests: XCTestCase {

    func testAURIHopNamesItsUserPortAndHost() throws {
        XCTAssertEqual(
            try JumpHop.parse("ssh://alec@bastion:2222"),
            JumpHop(host: "bastion", user: "alec", port: 2222))
        XCTAssertEqual(try JumpHop.parse("ssh://bastion"), JumpHop(host: "bastion"))
        XCTAssertEqual(try JumpHop.parse("ssh://bastion:2222"), JumpHop(host: "bastion", port: 2222))
        XCTAssertEqual(try JumpHop.parse("ssh://alec@bastion"), JumpHop(host: "bastion", user: "alec"))
    }

    /// What `ssh -G` prints for `ssh://alec@bastion-a:2301,ssh://bob@bastion-b:2302`, and
    /// the same chain written plain.
    func testAChainReadsBothForms() throws {
        let hops = [
            JumpHop(host: "bastion-a", user: "alec", port: 2301),
            JumpHop(host: "bastion-b", user: "bob", port: 2302),
        ]
        XCTAssertEqual(try JumpHop.parseChain("ssh://alec@bastion-a:2301,bob@bastion-b:2302"), hops)
        XCTAssertEqual(try JumpHop.parseChain("alec@bastion-a:2301,bob@bastion-b:2302"), hops)
    }

    func testTheUserIsPercentDecodedAndLosesItsParameters() throws {
        XCTAssertEqual(try JumpHop.parse("ssh://al%65c@bastion").user, "alec")
        XCTAssertEqual(try JumpHop.parse("ssh://%41lec@bastion").user, "Alec")
        XCTAssertEqual(try JumpHop.parse("ssh://%C3%A9@bastion").user, "é")
        XCTAssertEqual(try JumpHop.parse("ssh://a+b@bastion").user, "a b")
        XCTAssertEqual(try JumpHop.parse("ssh://a%2Cb@bastion").user, "a,b")
        XCTAssertEqual(
            try JumpHop.parse("ssh://alec%40corp@bastion:2222"),
            JumpHop(host: "bastion", user: "alec@corp", port: 2222))
        XCTAssertEqual(
            try JumpHop.parse("ssh://alec;fingerprint=SHA256-abc@bastion:2222"),
            JumpHop(host: "bastion", user: "alec", port: 2222))
        XCTAssertEqual(try JumpHop.parse("ssh://al;x@bastion").user, "al")
    }

    func testTheHostLosesItsBracketsAndATrailingDot() throws {
        XCTAssertEqual(
            try JumpHop.parse("ssh://alec@[bastion]:2222"),
            JumpHop(host: "bastion", user: "alec", port: 2222))
        XCTAssertEqual(try JumpHop.parse("ssh://alec@bastion."), JumpHop(host: "bastion", user: "alec"))
        XCTAssertEqual(try JumpHop.parse("ssh://alec@Bastion:22").host, "Bastion")
        XCTAssertEqual(try JumpHop.parse("ssh://10.0.0.1:2222"), JumpHop(host: "10.0.0.1", port: 2222))
        XCTAssertEqual(try JumpHop.parse("ssh://bas_tion").host, "bas_tion")
        // Apple's `ssh` takes a leading underscore; OpenSSH 9.6p1 refuses it.
        XCTAssertEqual(try JumpHop.parse("ssh://_bastion").host, "_bastion")
    }

    func testThePortAndAnEmptyPath() throws {
        XCTAssertEqual(try JumpHop.parse("ssh://alec@bastion:02222").port, 2222)
        XCTAssertEqual(try JumpHop.parse("ssh://bastion:"), JumpHop(host: "bastion"))
        XCTAssertEqual(try JumpHop.parse("ssh://alec@bastion/"), JumpHop(host: "bastion", user: "alec"))
        XCTAssertEqual(
            try JumpHop.parse("ssh://alec@bastion:22/"), JumpHop(host: "bastion", user: "alec", port: 22))
    }

    /// `ssh -G` prints `bastion:,last` as it was written, and reads its first hop as
    /// `bastion` with no port.
    func testAPlainHopsEmptyPortIsNone() throws {
        XCTAssertEqual(try JumpHop.parse("bastion:"), JumpHop(host: "bastion"))
        XCTAssertEqual(try JumpHop.parse("alec@bastion:"), JumpHop(host: "bastion", user: "alec"))
        XCTAssertEqual(try JumpHop.parse("[10.0.0.1]:"), JumpHop(host: "10.0.0.1"))
        XCTAssertEqual(
            try JumpHop.parseChain("bastion:,last"), [JumpHop(host: "bastion"), JumpHop(host: "last")])
    }

    /// Each of these `ssh -G` refuses with `Invalid ProxyJump`.
    func testWhatSSHRefusesIsRefused() {
        for hop in [
            "ssh://alec@[fe80::1]:2222", "ssh://[::1]", "ssh://alec@[::1]",
            "ssh://alec@bastion:2222/path", "ssh://alec@bastion/path", "ssh://alec@bastion:22/x",
            "ssh://@bastion", "ssh://a@b@bastion", "ssh://alec@", "ssh://",
            "ssh://bastion:0", "ssh://bastion:x", "ssh://alec@bastion:65536",
            "ssh://bas%74ion", "ssh://al%zzc@bastion", "ssh://a%00b@bastion",
            "ssh://alec@-bastion", "ssh://a..b",
            "bastion:22:33", "bastion:0", "alec@", "SSH://bastion",
        ] {
            XCTAssertThrowsError(try JumpHop.parse(hop), hop)
        }
    }

    /// Two hops `ssh` reads and this does not: a port given as a service name, which
    /// `ssh` looks up in the services database (`bastion:ssh` is `bastion:22`), and a user
    /// that decodes to bytes that are not UTF-8, which `ssh` takes as they are. A hop
    /// refused here fails with its text named, never guessed at.
    func testWhatIsRefusedHereAndNotBySSH() {
        for hop in ["ssh://bastion:ssh", "bastion:ssh", "alec@[10.0.0.1]:ssh", "ssh://al%FFec@bastion"] {
            XCTAssertThrowsError(try JumpHop.parse(hop), hop)
        }
    }

    /// Only the lower-case scheme makes a URI: `ssh` reads anything else as a plain hop,
    /// whose user runs to the last `@`.
    func testTheSchemeIsCaseSensitive() throws {
        XCTAssertEqual(
            try JumpHop.parse("SSH://alec@bastion"), JumpHop(host: "bastion", user: "SSH://alec"))
    }

    /// The form `show` prints each hop in, which parses back to the same hop.
    func testSpecParsesBackToTheSameHop() throws {
        XCTAssertEqual(JumpHop(host: "bastion", user: "alec", port: 2222).spec, "alec@bastion:2222")
        XCTAssertEqual(JumpHop(host: "bastion").spec, "bastion")
        XCTAssertEqual(JumpHop(host: "fe80::1", user: "alec", port: 2222).spec, "alec@[fe80::1]:2222")
        for hop in [
            JumpHop(host: "fe80::1", user: "alec", port: 2222), JumpHop(host: "bastion", port: 22),
            JumpHop(host: "10.0.0.1", user: "alec"),
        ] {
            XCTAssertEqual(try JumpHop.parse(hop.spec), hop)
        }
    }
}

import XCTest

@testable import AgentCore
import Config
import Secrets

/// When `sshdrive remove` and `set <name> helper off` take the helper off the server
/// (docs/design/cli.md): only when no location that stays and runs the helper logs in to
/// the same account, as `ssh -G` resolves it, with the resolutions a table.
final class HelperCleanupTests: XCTestCase {

    private let nas = SSHDestination(user: "alec", hostname: "nas.example", port: 22)

    private func location(
        _ name: String, backend: LocationBackend = .sftp, helper: Bool = true,
        watchMode: WatchMode = .auto
    ) -> Location {
        Location(nickname: name, host: name, watchMode: watchMode, helper: helper, backend: backend)
    }

    /// `destination` from a table keyed on the nickname, recording who was asked; a name
    /// the table does not hold is a resolution that failed.
    private final class Table {
        var entries: [String: SSHDestination] = [:]
        var asked: [String] = []

        func destination(_ location: Location) -> SSHDestination? {
            asked.append(location.displayName)
            return entries[location.displayName]
        }
    }

    func testAnAliasAndTheHostnameItStandsForShareTheHelper() async {
        let table = Table()
        table.entries = ["nas": nas, "fqdn": nas]
        let decision = await HelperCleanup.decide(
            location("nas"), others: [location("fqdn")], destination: table.destination)
        XCTAssertEqual(decision, .keep("fqdn logs in to alec@nas.example:22 too"))
    }

    func testAnotherAccountOrServerDoesNotKeepIt() async {
        let table = Table()
        table.entries = [
            "nas": nas,
            "bob": SSHDestination(user: "bob", hostname: "nas.example", port: 22),
            "other": SSHDestination(user: "alec", hostname: "nas.example", port: 2222),
        ]
        let decision = await HelperCleanup.decide(
            location("nas"), others: [location("bob"), location("other")],
            destination: table.destination)
        XCTAssertEqual(decision, .remove)
        XCTAssertEqual(table.asked, ["nas", "bob", "other"])
    }

    func testAResolutionThatFailsKeepsIt() async {
        let table = Table()
        table.entries = ["nas": nas]
        let decision = await HelperCleanup.decide(
            location("nas"), others: [location("broken"), location("after")],
            destination: table.destination)
        XCTAssertEqual(
            decision, .keep("ssh -G failed for broken, which may log in to alec@nas.example:22"))
        XCTAssertEqual(table.asked, ["nas", "broken"], "nothing is left to ask the third about")

        let unknown = await HelperCleanup.decide(
            location("lost"), others: [location("nas")], destination: Table().destination)
        XCTAssertEqual(unknown, .keep("ssh -G failed for lost, so its account is not known"))
    }

    /// A location on the same account that never starts the helper - `helper off`, or a
    /// `watchMode` that stops below tier 2 - does not keep it, and is not resolved.
    func testALocationThatNeverRunsTheHelperDoesNotKeepIt() async {
        let table = Table()
        table.entries = ["nas": nas, "off": nas, "poll": nas, "sweep": nas, "helper": nas]
        let idle = [
            location("off", helper: false), location("poll", watchMode: .poll),
            location("sweep", watchMode: .sweep),
        ]
        let decision = await HelperCleanup.decide(
            location("nas"), others: idle, destination: table.destination)
        XCTAssertEqual(decision, .remove)
        XCTAssertEqual(table.asked, [], "nothing that stays runs it, so nothing is resolved")

        let kept = await HelperCleanup.decide(
            location("nas"), others: idle + [location("helper", watchMode: .helper)],
            destination: table.destination)
        XCTAssertEqual(kept, .keep("helper logs in to alec@nas.example:22 too"))
        XCTAssertEqual(table.asked, ["nas", "helper"])
    }

    func testNoOtherServerAsksNothing() async {
        let table = Table()
        let alone = await HelperCleanup.decide(
            location("nas"), others: [], destination: table.destination)
        let besideAFake = await HelperCleanup.decide(
            location("nas"), others: [location("fake", backend: .fake)],
            destination: table.destination)
        XCTAssertEqual(alone, .remove)
        XCTAssertEqual(besideAFake, .remove, "a location on the fake backend reaches no server")
        XCTAssertEqual(table.asked, [])
    }
}

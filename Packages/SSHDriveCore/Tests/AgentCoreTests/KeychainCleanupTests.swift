import XCTest

@testable import AgentCore
import Config
import Secrets
import SSHProcess

/// Which keychain items `sshdrive remove` deletes (docs/design/cli.md,
/// docs/design/secrets.md): the decision over the remaining locations, and what one
/// location reaches through `ssh -G` of itself and its hops, with `ssh -G` a table.
final class KeychainCleanupTests: XCTestCase {

    private let nasPassword = "password:alec@nas.example:22"
    private let labPassword = "password:alec@lab.example:22"
    private let bastionPassword = "password:hop@bastion.example:2201"

    private func location(
        _ name: String, host: String = "nas", secrets: [String] = [],
        sshOptions: [String] = [], backend: LocationBackend = .sftp
    ) -> Location {
        Location(
            nickname: name, host: host, sshOptions: sshOptions, secrets: secrets,
            backend: backend)
    }

    private func reachable(_ user: String, _ host: String, _ port: Int = 22, files: [String] = [])
        -> KeychainCleanup.Reach
    {
        .known(
            ReachableSecrets(
                SSHResolution(
                    destination: SSHDestination(user: user, hostname: host, port: port),
                    identityFiles: files)))
    }

    // MARK: the plan

    func testAnItemNoRemainingLocationNamesOrReachesIsDeleted() async {
        var asked: [String] = []
        let plan = await KeychainCleanup.plan(
            named: [nasPassword], remaining: [location("lab", host: "lab")]
        ) { location in
            asked.append(location.displayName)
            return self.reachable("alec", "lab.example")
        }
        XCTAssertEqual(plan.deletions, [nasPassword])
        XCTAssertEqual(plan.kept, [])
        XCTAssertEqual(plan.records, [:])
        XCTAssertEqual(asked, ["lab"])
    }

    func testALocationThatNamesTheItemKeepsItWithNoResolution() async {
        var asked = 0
        let plan = await KeychainCleanup.plan(
            named: [nasPassword], remaining: [location("nas-docs", secrets: [nasPassword])]
        ) { _ in
            asked += 1
            return .unknown("not asked")
        }
        XCTAssertEqual(plan.deletions, [])
        XCTAssertEqual(plan.kept, [.init(item: nasPassword, reason: "nas-docs names it")])
        XCTAssertEqual(asked, 0, "no ssh -G when the lists settle it")
    }

    /// The bug: a location that can be answered from the item without naming it.
    func testALocationThatResolvesToTheItemKeepsItAndRecordsIt() async {
        let docs = location("nas-docs", host: "nas.example")
        let plan = await KeychainCleanup.plan(
            named: [nasPassword, labPassword], remaining: [docs]
        ) { _ in self.reachable("alec", "NAS.example") }
        XCTAssertEqual(plan.deletions, [labPassword])
        XCTAssertEqual(plan.kept, [.init(item: nasPassword, reason: "nas-docs can use it")])
        XCTAssertEqual(plan.records, [docs.id: [nasPassword]])
        XCTAssertEqual(plan.recordsInQuestion, [:])
    }

    /// An item a pattern could name is recorded in question: the location might use it,
    /// and nothing else would delete it once that location goes.
    func testAPassphraseATokenCouldNameIsKeptInQuestion() async {
        let item = "passphrase:/Users/alec/.ssh/alec@nas.example"
        let lab = location("lab", host: "lab")
        let plan = await KeychainCleanup.plan(named: [item], remaining: [lab]) { _ in
            self.reachable("alec", "lab.example", files: ["/Users/alec/.ssh/%r@%h"])
        }
        XCTAssertEqual(plan.deletions, [])
        XCTAssertEqual(plan.kept, [.init(item: item, reason: "lab might use it")])
        XCTAssertEqual(plan.records, [:])
        XCTAssertEqual(plan.recordsInQuestion, [lab.id: [item]])
    }

    /// An item a remaining location has in question keeps it, as one it names does.
    func testAnItemAnotherLocationHasInQuestionIsKeptWithNoResolution() async {
        var asked = 0
        let far = Location(nickname: "far", host: "far", secretsInQuestion: [nasPassword])
        let plan = await KeychainCleanup.plan(named: [nasPassword], remaining: [far]) { _ in
            asked += 1
            return .unknown("not asked")
        }
        XCTAssertEqual(plan.deletions, [])
        XCTAssertEqual(plan.kept, [.init(item: nasPassword, reason: "far might use it")])
        XCTAssertEqual(plan.records, [:])
        XCTAssertEqual(plan.recordsInQuestion, [:])
        XCTAssertEqual(asked, 0, "no ssh -G when the lists settle it")
    }

    /// What is still in question is recorded on the location that cannot be read, which
    /// might use any of it.
    func testALocationThatCannotBeResolvedKeepsEverythingStillInQuestion() async {
        var asked: [String] = []
        let lab = location("lab", host: "lab")
        let broken = location("broken", host: "broken")
        let unknown = "ssh -G failed for broken, so what it uses is not known"
        let plan = await KeychainCleanup.plan(
            named: [nasPassword, labPassword, bastionPassword],
            remaining: [lab, broken, location("after", host: "after")]
        ) { location in
            asked.append(location.displayName)
            switch location.displayName {
            case "lab": return self.reachable("alec", "lab.example")
            default: return .unknown(unknown)
            }
        }
        XCTAssertEqual(plan.deletions, [])
        XCTAssertEqual(
            plan.kept,
            [
                .init(item: labPassword, reason: "lab can use it"),
                .init(item: nasPassword, reason: unknown),
                .init(item: bastionPassword, reason: unknown),
            ])
        XCTAssertEqual(plan.records, [lab.id: [labPassword]])
        XCTAssertEqual(plan.recordsInQuestion, [broken.id: [nasPassword, bastionPassword]])
        XCTAssertEqual(asked, ["lab", "broken"], "nothing is left to ask the third about")
    }

    func testNothingRemainingDeletesEverythingNamedWithNoResolution() async {
        var asked = 0
        let plan = await KeychainCleanup.plan(
            named: [nasPassword, bastionPassword, "not an item"], remaining: []
        ) { _ in
            asked += 1
            return .unknown("not asked")
        }
        XCTAssertEqual(plan.deletions, [nasPassword, bastionPassword])
        XCTAssertEqual(plan.kept, [], "an account that is no item is left alone, not reported")
        XCTAssertEqual(asked, 0)
    }

    // MARK: what a location reaches

    /// `ssh -G` from a table keyed on the target's host, counting the calls.
    private final class Table {
        var entries: [String: [String: [String]]] = [:]
        var calls: [String] = []

        func resolve(_ target: SSHTarget) throws -> SSHConfigResolution {
            calls.append(target.host)
            guard var values = entries[target.host] else {
                throw SSHProcessError.configurationRejected("Bad configuration option: usekeychain")
            }
            if let user = target.user { values["user"] = [user] }
            if let port = target.port { values["port"] = [String(port)] }
            return SSHConfigResolution(values: values)
        }

        func add(
            _ host: String, hostname: String, user: String = "alec", port: Int = 22,
            identityFiles: [String] = [], proxyJump: String? = nil, proxyCommand: String? = nil
        ) {
            var values: [String: [String]] = [
                "hostname": [hostname], "user": [user], "port": [String(port)],
            ]
            if !identityFiles.isEmpty { values["identityfile"] = identityFiles }
            if let proxyJump { values["proxyjump"] = [proxyJump] }
            if let proxyCommand { values["proxycommand"] = [proxyCommand] }
            entries[host] = values
        }
    }

    private func includes(_ reach: KeychainCleanup.Reach, _ account: String) -> Bool {
        guard case .known(let reachable) = reach, let key = SecretKey(account: account) else {
            return false
        }
        return reachable.includes(key)
    }

    func testALocationReachesItsDestinationItsKeysAndEveryHop() {
        let table = Table()
        table.add("nas", hostname: "NAS.example", identityFiles: ["/k/id_nas"],
                  proxyJump: "hop@bastion:2201,inner")
        // The first hop's own host block sends it through a gateway, which `ssh` builds
        // itself; `inner` is reached through `bastion`, so its own ProxyJump is cancelled.
        table.add("bastion", hostname: "bastion.example", identityFiles: ["/k/id_bastion"],
                  proxyJump: "gateway")
        table.add("gateway", hostname: "gateway.example")
        table.add("inner", hostname: "inner.example", proxyJump: "nowhere")
        let resolver = KeychainCleanup.Resolver(resolve: table.resolve)

        let reach = resolver.reach(of: location("nas"))
        for account in [
            nasPassword, "passphrase:/k/id_nas", bastionPassword, "passphrase:/k/id_bastion",
            "password:alec@gateway.example:22", "password:alec@inner.example:22",
        ] {
            XCTAssertTrue(includes(reach, account), account)
        }
        XCTAssertFalse(includes(reach, "password:alec@bastion.example:22"),
                       "the hop's user and port are the chain entry's")
        XCTAssertEqual(table.calls, ["nas", "bastion", "gateway", "inner"],
                       "a later hop's own ProxyJump is never resolved")
    }

    func testAHopTwoLocationsShareIsResolvedOnce() {
        let table = Table()
        table.add("nas", hostname: "nas.example", proxyJump: "bastion")
        table.add("lab", hostname: "lab.example", proxyJump: "bastion")
        table.add("bastion", hostname: "bastion.example")
        let resolver = KeychainCleanup.Resolver(resolve: table.resolve)
        _ = resolver.reach(of: location("nas"))
        _ = resolver.reach(of: location("lab", host: "lab"))
        XCTAssertEqual(table.calls, ["nas", "bastion", "lab"])
    }

    func testWhatCannotBeReadIsUnknown() {
        let table = Table()
        table.add("hand", hostname: "hand.example", proxyCommand: "ssh -W %h:%p bastion")
        table.add("hop", hostname: "hop.example", proxyJump: "missing")
        table.add("loop", hostname: "loop.example", proxyJump: "loop")
        table.add("netcat", hostname: "netcat.example", proxyCommand: "nc -X 5 -x proxy %h %p")
        let resolver = KeychainCleanup.Resolver(resolve: table.resolve)

        XCTAssertEqual(
            resolver.reach(of: location("broken", host: "broken")),
            .unknown("ssh -G failed for broken, so what it uses is not known"))
        XCTAssertEqual(
            resolver.reach(of: location("hand", host: "hand")),
            .unknown("the ProxyCommand of hand runs an ssh of its own"))
        XCTAssertEqual(
            resolver.reach(of: location("hop", host: "hop")),
            .unknown("ssh -G failed for the hop missing of hop"))
        XCTAssertEqual(
            resolver.reach(of: location("loop", host: "loop")),
            .unknown("the ProxyJump chain of loop does not end"))
        XCTAssertTrue(
            includes(resolver.reach(of: location("netcat", host: "netcat")),
                     "password:alec@netcat.example:22"),
            "a ProxyCommand that runs no ssh asks nothing of its own")
    }

    /// One `ssh -G` per command line, whoever asks: `remove` asks about a location for
    /// its helper and again for the keychain, and two locations with the same settings
    /// run the same command.
    func testALocationIsResolvedOnceWhoeverAsks() {
        let table = Table()
        table.add("nas", hostname: "NAS.example")
        let resolver = KeychainCleanup.Resolver(resolve: table.resolve)
        let account = SSHDestination(user: "alec", hostname: "nas.example", port: 22)
        XCTAssertEqual(resolver.destination(of: location("nas")), account)
        XCTAssertTrue(includes(resolver.reach(of: location("nas")), nasPassword))
        XCTAssertEqual(resolver.destination(of: location("nas-docs", host: "nas")), account)
        XCTAssertEqual(table.calls, ["nas"])
    }

    func testADestinationThatCannotBeReadIsNil() {
        let table = Table()
        table.entries["bare"] = ["user": ["alec"], "port": ["22"]]
        let resolver = KeychainCleanup.Resolver(resolve: table.resolve)
        XCTAssertNil(resolver.destination(of: location("broken", host: "broken")))
        XCTAssertNil(resolver.destination(of: location("bare", host: "bare")), "no hostname")
        XCTAssertNil(resolver.destination(of: location("fake", backend: .fake)))
        XCTAssertEqual(table.calls, ["broken", "bare"], "the fake backend runs no ssh")
    }

    func testAFakeLocationRunsNoSSH() {
        let table = Table()
        let resolver = KeychainCleanup.Resolver(resolve: table.resolve)
        XCTAssertEqual(
            resolver.reach(of: location("fake", backend: .fake)), .known(ReachableSecrets()))
        XCTAssertEqual(table.calls, [])
    }
}

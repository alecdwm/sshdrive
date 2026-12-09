import XCTest

@testable import Config

/// The container value (docs/design/components.md): the layout under whatever directory its
/// locator answers, a container that has gone stays gone, and nothing in the package can
/// look up the app group's own.
final class GroupContainerTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-container-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testTheWholeLayoutIsUnderTheDirectory() throws {
        let container = GroupContainer(directory: directory)

        XCTAssertEqual(try container.requireURL().path, directory.path)
        XCTAssertEqual(try container.configURL().lastPathComponent, "config.json")
        XCTAssertEqual(
            try container.indexURL(locationID: "abc").path,
            directory.appendingPathComponent("domains/abc/index.sqlite").path)
        XCTAssertEqual(
            try container.pinsURL(locationID: "abc").path,
            directory.appendingPathComponent("domains/abc/pins.json").path)

        // The per-domain directory is the agent's to create, and it lands inside.
        let created = try container.createDomainDirectory(locationID: "abc")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: created.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    /// A container that has been removed stays removed: the locator answers no container
    /// rather than create it again, so a task a finished test left behind cannot write
    /// into it.
    func testARemovedContainerStaysRemoved() throws {
        let container = GroupContainer(directory: directory)
        XCTAssertEqual(try container.requireURL().path, directory.path)

        try FileManager.default.removeItem(at: directory)
        XCTAssertNil(container.url)
        XCTAssertThrowsError(try container.createDomainDirectory(locationID: "abc")) {
            XCTAssertTrue($0 is GroupContainer.ContainerError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// Creating a domain directory never creates the container. A task can look the
    /// container up a moment before it goes; the directory it then creates fails, and the
    /// container stays gone.
    func testADomainDirectoryNeverCreatesTheContainer() throws {
        let container = GroupContainer(locator: AnsweringLocator(url: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        XCTAssertThrowsError(try container.createDomainDirectory(locationID: "abc"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let created = try container.createDomainDirectory(locationID: "abc")
        XCTAssertEqual(created.path, directory.appendingPathComponent("domains/abc").path)
        XCTAssertEqual(try container.createDomainDirectory(locationID: "abc"), created)
    }

    /// A locator that names a directory whether or not it is there.
    private struct AnsweringLocator: GroupContainerLocating {
        let url: URL
        func containerURL(forGroupIdentifier identifier: String) -> URL? { url }
    }

    /// The agent's locator creates the container it finds missing, leaves one that is
    /// there as it is, and answers no container for a process that has none.
    func testTheAgentsLocatorCreatesAMissingContainer() throws {
        let locator = CreatingGroupContainerLocator(AnsweringLocator(url: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        let found = locator.containerURL(forGroupIdentifier: GroupContainer.identifier)
        XCTAssertEqual(found?.path, directory.path)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)

        let config = directory.appendingPathComponent("config.json")
        try Data("{}".utf8).write(to: config)
        XCTAssertEqual(
            locator.containerURL(forGroupIdentifier: GroupContainer.identifier)?.path,
            directory.path)
        XCTAssertEqual(try Data(contentsOf: config), Data("{}".utf8))

        let none = CreatingGroupContainerLocator(FixedGroupContainerLocator(nil))
        XCTAssertNil(none.containerURL(forGroupIdentifier: GroupContainer.identifier))
    }

    /// No container is the honest answer for a process without the entitlement, and it is
    /// an error rather than a path nobody owns.
    func testNoContainerIsAnError() {
        XCTAssertNil(GroupContainer.unavailable.url)
        XCTAssertThrowsError(try GroupContainer.unavailable.requireURL()) { error in
            XCTAssertTrue(error is GroupContainer.ContainerError)
        }
    }

    func testTheIdentifierIsTheAppGroup() {
        XCTAssertEqual(GroupContainer.identifier, "RWGDZAYBM8.org.shirls.sshdrive")
    }

    /// Nothing in the package looks up the app group's own container. The agent and the
    /// extension do it in `Apps/`, and every container a test uses is a directory it names,
    /// so no test on a Mac with the app installed can reach that app's `config.json` or
    /// indexes. `containerURL(forSecurityApplicationGroupIdentifier:)` is the one call that
    /// finds the container, and no source file of the package, test or not, makes it.
    func testNothingInThePackageLooksUpTheAppGroupsContainer() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // ConfigTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // SSHDriveCore
        // In two halves, so that this file's own code does not contain it.
        let lookup = "forSecurityApplication" + "GroupIdentifier"
        var scanned = 0
        var callers: [String] = []
        for top in ["Sources", "Tests"] {
            let files = try XCTUnwrap(
                FileManager.default.enumerator(
                    at: package.appendingPathComponent(top), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                scanned += 1
                let code = try String(contentsOf: file, encoding: .utf8)
                    .split(separator: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                if code.contains(where: { $0.contains(lookup) }) {
                    callers.append(String(file.path.dropFirst(package.path.count + 1)))
                }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the scan did not find the package's sources")
        XCTAssertEqual(callers, [])
    }
}

import XCTest

@testable import Config

/// The seam described in docs/design/testing.md: on macOS the container is the app
/// group's own, off Darwin it is a directory the test names, and the layout in
/// docs/design/components.md is derived from whichever one answered.
final class GroupContainerTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshdrive-container-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        GroupContainer.resetLocator()
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testAFixedLocatorPutsTheWholeLayoutUnderIt() throws {
        GroupContainer.locator = FixedGroupContainerLocator(directory)

        XCTAssertEqual(try GroupContainer.requireURL().path, directory.path)
        XCTAssertEqual(try GroupContainer.configURL().lastPathComponent, "config.json")
        XCTAssertEqual(
            try GroupContainer.indexURL(locationID: "abc").path,
            directory.appendingPathComponent("domains/abc/index.sqlite").path)
        XCTAssertEqual(
            try GroupContainer.pinsURL(locationID: "abc").path,
            directory.appendingPathComponent("domains/abc/pins.json").path)

        // The per-domain directory is the agent's to create, and it lands inside.
        let created = try GroupContainer.createDomainDirectory(locationID: "abc")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: created.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    /// A container that has been removed stays removed: the locator answers no container
    /// rather than create it again, so a task a finished test left behind cannot write
    /// into it.
    func testARemovedContainerStaysRemoved() throws {
        GroupContainer.locator = FixedGroupContainerLocator(directory)
        XCTAssertEqual(try GroupContainer.requireURL().path, directory.path)

        try FileManager.default.removeItem(at: directory)
        XCTAssertNil(GroupContainer.url)
        XCTAssertThrowsError(try GroupContainer.createDomainDirectory(locationID: "abc")) {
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

    /// No container is the honest answer for a process without the entitlement, and it is
    /// an error rather than a path nobody owns.
    func testNoContainerIsAnError() {
        GroupContainer.locator = FixedGroupContainerLocator(nil)
        XCTAssertNil(GroupContainer.url)
        XCTAssertThrowsError(try GroupContainer.requireURL()) { error in
            XCTAssertTrue(error is GroupContainer.ContainerError)
        }
    }

    /// `SSHDRIVE_GROUP_CONTAINER` is what the Linux suite sets; unset means no container.
    func testTheEnvironmentLocatorReadsTheVariable() {
        XCTAssertEqual(EnvironmentGroupContainerLocator.variableName, "SSHDRIVE_GROUP_CONTAINER")
        setenv(EnvironmentGroupContainerLocator.variableName, directory.path, 1)
        defer { unsetenv(EnvironmentGroupContainerLocator.variableName) }

        let locator = EnvironmentGroupContainerLocator()
        XCTAssertEqual(
            locator.containerURL(forGroupIdentifier: GroupContainer.identifier)?.path,
            directory.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))

        unsetenv(EnvironmentGroupContainerLocator.variableName)
        XCTAssertNil(locator.containerURL(forGroupIdentifier: GroupContainer.identifier))
    }

    /// macOS keeps asking the app group and nothing else.
    #if canImport(Darwin)
        func testTheDefaultLocatorOnDarwinIsTheAppGroup() {
            XCTAssertTrue(GroupContainer.defaultLocator is SystemGroupContainerLocator)
            XCTAssertEqual(GroupContainer.identifier, "RWGDZAYBM8.org.shirls.sshdrive")
        }
    #else
        func testTheDefaultLocatorOffDarwinIsTheEnvironment() {
            XCTAssertTrue(GroupContainer.defaultLocator is EnvironmentGroupContainerLocator)
        }
    #endif
}

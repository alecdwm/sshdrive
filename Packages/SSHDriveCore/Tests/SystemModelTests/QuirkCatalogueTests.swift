import XCTest
import SystemModel

/// The guard docs/design/testing.md calls `scripts/check-quirks.sh`: the
/// model may not read a quirk the catalogue does not carry, and the catalogue may not
/// carry an id the model has never heard of.
///
/// Until the script exists this runs from the suite, exactly as `ServerModelTests`'
/// `ServerProfileScenarios` does for `docs/quirks/servers.md`.
final class QuirkCatalogueTests: XCTestCase {

    /// Every id the model resolves is the anchor of a row of `docs/quirks/macos.md`. A
    /// sub-id like `failing-change-enumeration-is-throttled.ceiling` is a second value
    /// off one measurement and is checked against its base row.
    func testEveryModelledQuirkIsInTheMarkdownCatalogue() throws {
        let documented = try Self.documentedIDs()
        let table = QuirkTable(for: .v26_4)
        for id in table.ids {
            XCTAssertTrue(
                documented.contains(Self.base(of: id)),
                "\(id) is read by SystemModel and is not a row of docs/quirks/macos.md")
        }
    }

    /// Every quirk the model reads has a measurement covering each column the model runs,
    /// and a statement for a failing scenario to name.
    func testEveryQuirkTheModelClaimsResolvesOnBothColumns() throws {
        for version in MacOSVersion.allCases {
            let table = QuirkTable(for: version)
            for id in table.ids {
                // `value` traps on an id with no measurement covering the version, which
                // is the "we never checked on 14" rule turned into a failure.
                _ = table.value(id)
                XCTAssertFalse(table.statement(id).isEmpty, "\(id) has no statement")
            }
        }
    }

    /// A row whose **measured on** cell leaves 26.4 empty (`26.4 —`) was measured on a
    /// version the model has no column for. The model may carry it onto its columns, and
    /// every measurement that does says so with a `confidence:` note.
    func testEveryQuirkCarriedOntoAnUnmeasuredColumnSaysSo() throws {
        let rows = try Self.documentedRows()
        var carried: Set<String> = []
        for quirk in QuirkTable.macOSCatalogue {
            let base = Self.base(of: quirk.id)
            guard let row = rows[base], row.measuredOn.contains("26.4 —") else { continue }
            carried.insert(base)
            for measurement in quirk.measurements {
                XCTAssertTrue(
                    measurement.source.contains("confidence:"),
                    "\(quirk.id) is carried onto "
                        + measurement.versions.map(\.rawValue).joined(separator: ", ")
                        + " from a row that names neither, and its source does not say so")
            }
        }
        XCTAssertTrue(
            carried.isSuperset(of: Self.measuredOn27Alone.map(\.rawValue)),
            "found \(carried.sorted()); the parser missed a row measured on 27.2 alone")
    }

    /// The three rows the model reads that were measured on macOS 27.2 alone - a
    /// `.cannotSynchronize` failure held until it is signalled, a held listing in the
    /// pending set, and a reimport offering each item as a create - are modelled with their
    /// rows' readings: a hold until the signal, held listings in the pending set, each
    /// signal's retry at the slowest of the measured 15-66 ms, and the fetch a
    /// `shouldFetchContent` reply asks for within 20 ms.
    func testTheCannotSynchronizeAndReimportRowsAreModelled() throws {
        let rows = try Self.documentedRows()
        for version in MacOSVersion.allCases {
            let table = QuirkTable(for: version)
            XCTAssertTrue(table.bool(.cannotSynchronizeIsHeldUntilSignalled))
            XCTAssertTrue(table.bool(.heldListingIsAPendingDownload))
            XCTAssertEqual(table.duration(.cannotSynchronizeRetryDelay), 0.066)
            XCTAssertTrue(table.bool(.reimportOffersEachItemAsACreate))
            XCTAssertEqual(table.duration(.shouldFetchContentFetchDelay), 0.02)
        }
        XCTAssertTrue(
            rows[QuirkID.heldListingIsAPendingDownload.rawValue]?.statement.contains("15-66 ms later") ?? false,
            "the retry delay is the upper end of the delay the held-listing row measured")
        XCTAssertTrue(
            rows[QuirkID.reimportOffersEachItemAsACreate.rawValue]?.statement.contains("within 20 ms of the reply") ?? false,
            "the fetch delay is the delay the reimport row measured")
    }

    /// The rows the model reads that were measured on macOS 27.2 alone, which it carries
    /// onto its columns.
    static let measuredOn27Alone: [QuirkID] = [
        .cannotSynchronizeIsHeldUntilSignalled, .heldListingIsAPendingDownload,
        .reimportOffersEachItemAsACreate,
    ]

    static func base(of id: QuirkID) -> String {
        id.rawValue.split(separator: ".").first.map(String.init) ?? id.rawValue
    }

    static func documentedIDs() throws -> Set<String> {
        Set(try documentedRows().keys)
    }

    /// The catalogue's rows by anchor. A statement may hold a `|` inside a code span,
    /// so the cells after it are counted from the end of the line: measured on,
    /// source, scenarios.
    static func documentedRows() throws -> [String: (statement: String, measuredOn: String)] {
        let markdown = EvictionAndPinningScenarios.repositoryRoot()
            .appendingPathComponent("docs/quirks/macos.md")
        let text = try String(contentsOf: markdown, encoding: .utf8)
        var rows: [String: (statement: String, measuredOn: String)] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix("| <a id=\"") {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count >= 6 else { continue }
            let first = fields[1..<(fields.count - 4)].joined(separator: "|")
            guard let opening = first.range(of: "<a id=\""),
                let closing = first.range(of: "\"></a>")
            else { continue }
            let name = String(first[opening.upperBound..<closing.lowerBound])
            let statement = String(first[closing.upperBound...])
            let measuredOn = fields[fields.count - 4].trimmingCharacters(in: .whitespaces)
            rows[name] = (statement, measuredOn)
        }
        return rows
    }
}

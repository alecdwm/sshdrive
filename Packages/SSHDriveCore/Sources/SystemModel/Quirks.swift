import Foundation

/// The quirk table (docs/design/testing.md).
///
/// Every rule `SystemModel` implements is keyed on a row of `docs/quirks/macos.md`, by
/// the row's anchor, and every value it uses is resolved out of this table for the
/// macOS version the scenario names. Adding macOS 27 is a new column here and no
/// scenario change.
///
/// The two columns that exist today are 26.4 and 26.6, and they are **identical unless a
/// quirk says otherwise** - the catalog records which version each behaviour was measured
/// on, and nothing measured so far differs between the two. The throttle on a failing
/// change enumeration is the one row whose measurement came from 26.6; nothing about it
/// suggests 26.4 behaves differently and 26.4 is where the reproduction ran, so it covers
/// both. Four of the rows the model reads were measured on 27.2 or 27.3 alone, with 26.4
/// left empty in the catalogue: a `.cannotSynchronize` failure held until it is signalled,
/// a held listing sitting in the pending set as a download, `reimportItems(below:)`
/// offering each item as a create, and a link that is never evicted. The model carries
/// them on both columns, and each measurement's source says so with a `confidence:` note.
public enum MacOSVersion: String, CaseIterable, Sendable, Hashable {
    case v26_4 = "26.4"
    case v26_6 = "26.6"
}

public struct QuirkID: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral,
    CustomStringConvertible
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

public enum QuirkValue: Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case duration(Double)
    case text(String)
    /// A measured *schedule* - the retry intervals of a `.filenameCollision` create and
    /// of a queued write, which were recorded one interval at a time and are the only
    /// shape of value that is a list.
    case durations([Double])
}

/// One measurement of one quirk: which versions it covers, what was seen, and when it
/// was measured. The row of `docs/quirks/macos.md` whose anchor is the quirk's id is
/// the catalogue.
public struct QuirkMeasurement: Sendable {
    public let versions: [MacOSVersion]
    public let value: QuirkValue
    public let source: String

    public init(versions: [MacOSVersion], value: QuirkValue, source: String) {
        self.versions = versions
        self.value = value
        self.source = source
    }
}

public struct Quirk: Sendable {
    public let id: QuirkID
    public let statement: String
    public let measurements: [QuirkMeasurement]

    public init(id: QuirkID, statement: String, measurements: [QuirkMeasurement]) {
        self.id = id
        self.statement = statement
        self.measurements = measurements
    }
}

/// The catalogue as the model reads it, resolved for one version.
///
/// It **refuses to resolve an id with no measurement covering that version**: a scenario
/// depending on an unmeasured quirk on a version we claim to support fails loudly with the
/// id, rather than quietly taking someone's guess. That is the mechanism that turns "we
/// never checked on 14" from a silent assumption into a test failure.
public struct QuirkTable {
    public let version: MacOSVersion
    private let quirks: [QuirkID: Quirk]

    public init(for version: MacOSVersion, catalogue: [Quirk] = QuirkTable.macOSCatalogue) {
        self.version = version
        self.quirks = Dictionary(uniqueKeysWithValues: catalogue.map { ($0.id, $0) })
    }

    public func value(_ id: QuirkID) -> QuirkValue {
        guard let quirk = quirks[id] else {
            fatalError(
                "SystemModel asked for quirk \(id), which is not in docs/quirks/macos.md")
        }
        guard
            let measurement = quirk.measurements.first(where: { $0.versions.contains(version) })
        else {
            fatalError(
                "quirk \(id) has no measurement covering macOS \(version.rawValue): "
                    + "measure it on that version and add the row to docs/quirks/macos.md")
        }
        return measurement.value
    }

    public func bool(_ id: QuirkID) -> Bool {
        guard case .bool(let value) = value(id) else {
            fatalError("quirk \(id) is not a boolean")
        }
        return value
    }

    public func int(_ id: QuirkID) -> Int {
        guard case .int(let value) = value(id) else { fatalError("quirk \(id) is not an int") }
        return value
    }

    public func duration(_ id: QuirkID) -> Double {
        guard case .duration(let value) = value(id) else {
            fatalError("quirk \(id) is not a duration")
        }
        return value
    }

    public func text(_ id: QuirkID) -> String {
        guard case .text(let value) = value(id) else { fatalError("quirk \(id) is not text") }
        return value
    }

    public func durations(_ id: QuirkID) -> [Double] {
        guard case .durations(let value) = value(id) else {
            fatalError("quirk \(id) is not a schedule")
        }
        return value
    }

    public var ids: [QuirkID] { quirks.keys.sorted { $0.rawValue < $1.rawValue } }

    /// The statement the catalogue carries, for a failure message that names the rule
    /// rather than the number.
    public func statement(_ id: QuirkID) -> String { quirks[id]?.statement ?? "" }
}

extension QuirkTable {
    /// Both columns, for the rows nothing has been measured to differ on.
    static let bothVersions: [MacOSVersion] = [.v26_4, .v26_6]

    /// The whole catalogue, in the order `docs/quirks/macos.md` lists its sections.
    /// Statements are abbreviations of that file, which is the catalogue.
    public static let macOSCatalogue: [Quirk] =
        enumerationQuirks + writeQuirks + evictionQuirks + attributeQuirks + lifecycleQuirks

    /// Enumeration, the working set, anchors and the throttle.
    static let enumerationQuirks: [Quirk] = [
        Quirk(
            id: .enumerateOnceEver,
            statement:
                "A folder is enumerated once, ever: revisiting it and a remote change landing "
                + "while it is open produce no container-enumerator call at all.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .workingSetIsChangeStreamOnly,
            statement:
                "The working set is only a change stream: enumerateItems on it returns nothing "
                + "and the system ingests nothing from it.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .freshInstancePerSignal,
            statement:
                "The system launches a fresh extension instance for every working-set signal, "
                + "and for every retry of a queued write.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .emptyChangeSetMeansUpToDate,
            statement:
                "An empty change set at the anchor the system already holds tells it that it is "
                + "up to date; the change is dropped until something else signals.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .changeEnumerationThrottleThreshold,
            statement:
                "fileproviderd throttles a change enumeration that keeps failing; 27 consecutive "
                + "errors took one domain's fetch-event stream to a 47-minute retry.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .int(27),
                    source: "measured on macOS 26.6, 2026-09-08")
            ]),
        Quirk(
            id: .changeEnumerationThrottleCeiling,
            statement:
                "The retry the fetch-event stream reached after those 27 errors was 47 minutes.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(47 * 60),
                    source:
                        "measured 2026-09-08, `fileproviderctl dump`: next:'28min45s' count:27")
            ]),
        Quirk(
            id: .changeEnumerationThrottleAtSevenErrors,
            statement:
                "The same backoff stood at 1 min 34 s after 7 consecutive errors, which is the "
                + "second point the model's schedule is fitted through.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(94),
                    source: "measured 2026-09-08, the VM reproduction: next:'1min34s' count:7")
            ]),
        Quirk(
            id: .signalErrorResolvedIsTheOnlyFlush,
            statement:
                "signalErrorResolved(.serverUnreachable) is the only thing that clears the "
                + "backoff and flushes a queued write; signalEnumerator alone does nothing.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .cannotSynchronizeIsHeldUntilSignalled,
            statement:
                "An operation that failed .cannotSynchronize is not retried until the provider "
                + "calls signalErrorResolved(.cannotSynchronize), which retries every such "
                + "operation in the domain once.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source:
                        "measured on macOS 27.2, 2026-12-08 and 2026-12-09 "
                        + "(confidence: neither 26.4 nor 26.6 was measured, and the model "
                        + "carries the 27.2 reading on both)")
            ]),
        Quirk(
            id: .heldListingIsAPendingDownload,
            statement:
                "A listing held after failing .cannotSynchronize sits in "
                + "enumeratorForPendingItems() as a download with no error, and a held save as "
                + "an upload with its error.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source:
                        "measured on macOS 27.2, 2026-12-08 (confidence: neither "
                        + "26.4 nor 26.6 was measured, and the model carries the 27.2 reading "
                        + "on both)")
            ]),
        Quirk(
            id: .cannotSynchronizeRetryDelay,
            statement:
                "Each signalErrorResolved(.cannotSynchronize) was followed 15-66 ms later by "
                + "one retry of every held save and every held listing.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(0.066),
                    source:
                        "measured on macOS 27.2, 2026-12-08, and within 5 ms in the run that measured how "
                        + "a .cannotSynchronize failure is held; "
                        + "the model retries at the slowest (confidence: neither 26.4 nor 26.6 "
                        + "was measured)")
            ]),
        Quirk(
            id: .syncAnchorExpiredIsReAsked,
            statement:
                "syncAnchorExpired makes the system re-ask from a fresh anchor rather than "
                + "giving up.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .noTimeoutOnEnumerateItems,
            statement:
                "The system does not time out an enumerateItems held the full 60 s, takes the "
                + "answer, and leaves the extension process running. Measured at 60.19 s.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .duration(60.19),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .believesReturnedVersions,
            statement:
                "The system believes whatever version a reply carries: it records it, never "
                + "re-fetches and never re-offers.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
        Quirk(
            id: .killsIdleInstances,
            statement:
                "The system kills an idle extension instance, and the extension's XPC connection "
                + "to the agent invalidates as part of that teardown.",
            measurements: [
                QuirkMeasurement(
                    versions: bothVersions, value: .bool(true),
                    source: "measured 2026-09-04")
            ]),
    ]
}

extension QuirkID {
    /// A folder is enumerated once, ever; revisiting it makes no enumerator call.
    public static let enumerateOnceEver: QuirkID = "enumerate-once-ever"
    /// The working set is only a change stream; a listing of it returns nothing.
    public static let workingSetIsChangeStreamOnly: QuirkID = "working-set-is-change-stream-only"
    /// Every working-set signal and queued-write retry starts a fresh
    /// extension instance.
    public static let freshInstancePerSignal: QuirkID = "fresh-instance-per-signal"
    /// An empty change set at the held anchor tells the system it is up to date.
    public static let emptyChangeSetMeansUpToDate: QuirkID = "empty-change-set-means-up-to-date"
    /// A change enumeration that keeps failing is throttled: 27 errors to a
    /// 47-minute retry.
    public static let changeEnumerationThrottleThreshold: QuirkID =
        "failing-change-enumeration-is-throttled"
    /// The retry that throttle reached after 27 consecutive errors: 47 minutes. This
    /// and the next are more values off the same measurement, kept as ids of their own
    /// so the model never carries a number that is not in the catalogue.
    public static let changeEnumerationThrottleCeiling: QuirkID =
        "failing-change-enumeration-is-throttled.ceiling"
    /// The same throttle after 7 consecutive errors: 1 min 34 s.
    public static let changeEnumerationThrottleAtSevenErrors: QuirkID =
        "failing-change-enumeration-is-throttled.at7"
    /// `.syncAnchorExpired` makes the system re-ask from a fresh anchor.
    public static let syncAnchorExpiredIsReAsked: QuirkID = "sync-anchor-expired-is-re-asked"
    /// An `enumerateItems` held the full 60 s is not timed out.
    public static let noTimeoutOnEnumerateItems: QuirkID = "no-timeout-on-enumerate-items"
    /// The system believes whatever version a reply carries and never re-fetches it.
    public static let believesReturnedVersions: QuirkID = "system-believes-returned-versions"
    /// Only `signalErrorResolved(.serverUnreachable)` flushes a queued write.
    public static let signalErrorResolvedIsTheOnlyFlush: QuirkID =
        "signal-error-resolved-is-the-only-flush"
    /// An idle extension instance is killed, and its XPC connection invalidates
    /// with it.
    public static let killsIdleInstances: QuirkID = "system-kills-idle-extension-instances"
    /// A `.cannotSynchronize` failure is held until
    /// `signalErrorResolved(.cannotSynchronize)`.
    public static let cannotSynchronizeIsHeldUntilSignalled: QuirkID =
        "cannot-synchronize-is-held-until-signalled"
    /// A held listing is a pending download with no error; a held save, an upload
    /// with its error.
    public static let heldListingIsAPendingDownload: QuirkID = "held-listing-is-a-pending-download"
    /// How long after `signalErrorResolved(.cannotSynchronize)` the held
    /// operations retry.
    public static let cannotSynchronizeRetryDelay: QuirkID =
        "held-listing-is-a-pending-download.retry"
}

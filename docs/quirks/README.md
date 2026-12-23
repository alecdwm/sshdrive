# The quirk catalog

The inventory of **measured** behaviour SSH Drive depends on: what macOS does
([macos.md](macos.md)) and what a remote server does ([servers.md](servers.md)). A future macOS or
a new kind of server is a **new column in a table**, not a new test.

The catalog is the source of truth for measured behaviour. A row carries the measurement itself:
what was observed, the number or error text it was observed as, and the version or server it was
observed on. A design page that acts on a behaviour links to its row.
[testing.md](../design/testing.md) describes the models and scenarios the catalog feeds.

## Entry format

Each behaviour is one row:

| Column | Meaning |
|---|---|
| **behaviour** | One sentence, present tense, about what *the system* does, with the evidence that supports it. Never about what we do in response — that belongs in the design page named in the source column. The cell opens with the row's anchor, `<a id="…"></a>`: a few words joined by hyphens that say what the row is about. Links to the row end in it, and the model's constant for the row has it as its value. An anchor is never reused for another behaviour; a behaviour that stops being true keeps its row and gains a measurement saying so. |
| **measured on** | Every version or server the behaviour was observed on, each with its date. A version we support and have not measured is written `—`, and that empty cell is a work item, not an assumption. |
| **source** | The design page under `docs/design/` that acts on the behaviour. A behaviour only a test harness or an install has to respect has no page, and names the item of `CLAUDE.md` that describes it by that item's opening words. |
| **tests** | The test files whose scenarios fail if the behaviour changes and we do not notice: a Swift test file under `Packages/SSHDriveCore/Tests/`, or a module of `helper/src` whose Rust tests cover the behaviour (`watch_inotify`). A file name two targets share is written with its target, `AgentRuntimeTests/WriteScenarios`. A row with no test is a behaviour nothing is defending. |

| File | Entries |
|---|---|
| [macos.md](macos.md) | 97 |
| [servers.md](servers.md) | 90 |

## Versions and servers

The rows of [macos.md](macos.md) are measured against a macOS version:

| Short | Full | Where |
|---|---|---|
| **26.4** | macOS 26.4.1 (25E253), Xcode 26.4, arm64, headless | the build VM — almost every measurement |
| **26.6** | macOS 26.6.2 | a real Mac, measured 2026-09-05 and 2026-09-08 |
| **27.0** | macOS 27.0 | a real Mac, measured 2026-09-23 |
| **27.2** | macOS 27.2.1 (26B131); macOS 27.2 (26B123), Xcode 26.6, arm64, headless | a real Mac, measured 2026-12-04; the build VM, measured 2026-12-08 and 2026-12-09 |
| **27.3** | macOS 27.3.0 | a real Mac, measured 2026-12-23 |
| **14** / **15** | macOS 14 / 15 | **the minimum [docs/design/platform.md](../design/platform.md) names. Nothing has been measured there.** Every `14 —` cell in [macos.md](macos.md) is an open question |

The rows of [servers.md](servers.md) are measured against a testbed service or a real server,
not an OS version. The names are the testbed's (`testbed/README.md`): `deb`, `deb-shells`,
`deb-extsftp`, `deb-kbdint`, `deb-maxsess`, `alp`, `alp-ext`, `alp-nocmin`,
`bastion-a`/`bastion-b`/`inner`, `ts-ssh`.

## How a measurement gets here

1. Measure it on the build VM against the testbed, or on a real Mac for what a VM cannot show
   (Finder's drawing, Gatekeeper, TCC, real timing).
2. **New behaviour:** a new row here, with an anchor, the version and the date. **Changed
   behaviour:** a new measurement on the *existing* row; the old measurement stays. Two
   measurements that disagree are the point of the table. [The quarantined
   install](macos.md#quarantine-blocks-plugin-registration) is one: refused on 26.6 and
   passing on 26.4, and `SystemModelTests/LifecycleScenarios` asserts both without deciding
   which is right.
3. Teach `SystemModel` or `ServerModel` the rule, under a constant whose value is the row's
   anchor. If only the value moved, nothing in the model changes.
4. Write or extend a scenario in the scenario suites under `Packages/SSHDriveCore/Tests/` that
   fails if the behaviour changes, and name its file in the row's last cell. A failure with no
   scenario is not fixed.
5. `swift test` on Linux across every version in the matrix.

!!! note "The VM measures, it never proves"
    A VM session is finished when the row is here, the model has the rule and the Linux suite is
    green. Adding a whole macOS version has its own checklist in
    [testing.md](../design/testing.md#adding-a-macos-version).

## How the code is tied to the catalog

There is no generated mirror of this catalog. Each model names the rows it reads as constants, and a
constant's value is its row's anchor: `QuirkID` in `Quirks.swift` and `QuirkCatalogue.swift` under
`Packages/SSHDriveCore/Sources/SystemModel/` for [macos.md](macos.md), and `ServerQuirkID` in
`Packages/SSHDriveCore/Sources/ServerModel/ServerQuirks.swift` for [servers.md](servers.md). Code
and comments anywhere else say what the behaviour is, in words, and cite no row.

Two tests check one direction each:

| Test | Fails when |
|---|---|
| `QuirkCatalogueTests` (`SystemModelTests`) | a constant that `SystemModel`'s quirk table reads has no row in [macos.md](macos.md), a modelled row has no measurement covering a supported version, a row whose `26.4` cell is `—` is modelled on that column without a `confidence:` note, or the delays the model takes from the rows about [a held listing](macos.md#held-listing-is-a-pending-download) and [a reimport](macos.md#reimport-offers-each-item-as-a-create) are not their rows' |
| `ServerProfileScenarios` (`ServerModelTests`) | a constant that `ServerModel` keys a rule on has no row in [servers.md](servers.md), a profile cites a constant no rule implements, or a handful of measured values in the profiles differ from the rows |

Nothing checks the other direction: a row no model reads, or the tests cell of a row. Those are
kept by hand. The site's build fails on a link to an anchor that no row has.

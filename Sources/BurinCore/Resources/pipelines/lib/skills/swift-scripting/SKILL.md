---
name: swift-scripting
short: Use Swift Package conventions, XCTest/Swift Testing patterns, strict concurrency awareness, and platform guards for Swift projects.
description: Swift project guidance for SwiftPM, tests, concurrency, platform availability, and package boundaries.
when-to-use: The repository contains Swift source, Package.swift, XCTest, Swift Testing, or SwiftPM targets.
targets: swift >=6
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Swift Scripting

Follow the package's target boundaries and platform constraints.

- Source under `Sources/<Target>/`, tests under `Tests/<Target>Tests/`
  following `Package.swift` targets. Match existing module layout and mirror
  source subdirectories used by sibling tests: for
  `Sources/Foo/Providers/Bar.swift`, prefer
  `Tests/FooTests/Providers/BarTests.swift` over the test-target root when that
  directory exists.
- Prefer scoped `swift test --filter` while iterating, then broader tests for shared logic.
- Keep Apple-only APIs out of cross-platform targets unless guarded by existing facade patterns.
- Respect Sendable, actor isolation, and async boundaries.
- Let SwiftFormat/SwiftLint conventions in the repo guide style.
- Import order: `Foundation`, then external packages, then internal modules.
- Verification: `swift build` for compile; `swift test --filter <TargetTests>.<Class>` or `swift test --filter <TargetTests>.<Class>/<method>` for focused runs; `swift test` for the full suite.
- Do not introduce new dependencies in `Package.swift` unless the task demands it. SwiftLint runs in strict mode in this repo — avoid `print()` and keep imports tidy.
- Avoid explicit specialization of local generic helpers such as `value<NSNumber>(...)`; Swift often cannot infer these in local function calls. Prefer typed optional bindings (`let current: NSNumber? = value(...)`) or simple typed helper functions.
- Do not finish a Swift task from source inspection alone. Run the narrow
  compile/test command and use the actual compiler diagnostics as evidence
  before final. Swift 6 concurrency and imported C constants often fail only at
  compile time.

## Test files

XCTest files MUST open with the framework import and a `@testable` import of the
module under test so internal symbols are visible:

```swift
import XCTest
@testable import MyModule

final class WidgetTests: XCTestCase {
    func testNormalizeWhitespace() {
        XCTAssertEqual(Widget.normalize("  a  b  "), "a b")
    }
}
```

Tests live under `Tests/<Target>Tests/` matching the `Package.swift` target. Some
repos use swift-testing instead (`import Testing` + `@Test func ...()` with
`#expect(...)`) — match the framework already used in the neighboring test file.
Mirror existing test subdirectories instead of flattening new tests into the test
target root; provider tests commonly live under `Tests/<Target>Tests/Providers/`.

Before adding a provider or test seam, inspect sibling providers and their tests and reuse their initializer, fixture, and helper shapes. Do not invent fixture APIs or dictionary keys; tests should feed the exact seam the production parser reads.

## Concurrency

- Under Swift concurrency, a `Sendable` type can only store Sendable fields. So
  if a live provider class or actor conforms to `Sendable`, every provider and
  helper it stores must also be one of these:
  - Sendable.
  - Immutable value state.
  - Actor-isolated.
  - Protected with the repo's accepted synchronization pattern.

## Platform / system APIs

- Power-source / battery facts live in `IOKit.ps` (import `IOKit.ps`). There are
  four core calls:
  - `IOPSCopyPowerSourcesInfo()` returns an opaque blob.
  - `IOPSCopyPowerSourcesList(info)` enumerates the sources.
  - `IOPSGetPowerSourceDescription(info, source)` returns one source's
    description dictionary. Note the `Get` spelling: there is no `Copy` variant
    of the per-source description accessor.
  - `IOPSGetProvidingPowerSourceType(info)` reports whether AC or battery is
    providing power.

  Read keys like `kIOPSCurrentCapacityKey` / `kIOPSMaxCapacityKey` /
  `kIOPSIsChargingKey` out of the description dictionary.

### The `Unmanaged<CFTypeRef>` cast — the IOKit idiom that decides pass-vs-fail

`IORegistryEntryCreateCFProperty` (the low-level registry read for cycle count /
capacities) returns `Unmanaged<CFTypeRef>?`, NOT a `CFTypeRef`.
`Unmanaged<CFTypeRef>` is a *struct*, not a class-constrained type, so a dynamic
bridge cast (`as? NSNumber`) on it does NOT compile. Resolve the `Unmanaged` box
FIRST, then cast the resulting `CFTypeRef`.

```swift
// WRONG — `error: ... expected a class-constrained type, but
// 'Unmanaged<CFTypeRef>' is not class-constrained`:
let prop = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)
let cycles = prop as? NSNumber

// RIGHT — resolve the box, THEN bridge-cast:
guard let unmanaged = IORegistryEntryCreateCFProperty(
    entry, key as CFString, kCFAllocatorDefault, 0,
) else { return nil }
return unmanaged.takeRetainedValue() as? NSNumber   // resolve first, cast second
```

Ownership picks the resolver, by the Core Foundation naming rule.
**`Create`/`Copy` ⇒ `.takeRetainedValue()`**, because you own the +1 reference.
**`Get` ⇒ `.takeUnretainedValue()`**, because the reference is borrowed;
`takeRetained` here over-releases and crashes later.
So `IOPSCopyPowerSourcesInfo()?.takeRetainedValue()`,
`IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]`, but
`IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any]`.

### Real `kIOPS*` symbols — and the ones the model HALLUCINATES (do not exist)

These description-dict keys are verified:

- `kIOPSCurrentCapacityKey`, `kIOPSMaxCapacityKey`, `kIOPSIsChargingKey`, and
  `kIOPSIsPresentKey`.
- `kIOPSPowerSourceStateKey`, with values `kIOPSBatteryPowerValue` /
  `kIOPSACPowerValue`.
- `kIOPSTimeToEmptyKey` and `kIOPSTimeToFullChargeKey`. Both report MINUTES, and
  `-1` means "still calculating" — map it to `nil`.
- `kIOPSBatteryHealthKey`, with values `kIOPSGoodValue` / `kIOPSFairValue` /
  `kIOPSPoorValue`.

There is NO `kIOPSCycleCountKey` and NO `kIOPSBatteryHealthGoodValue` /
`kIOPSBatteryHealthFairValue` / `kIOPSBatteryHealthPoorValue` — guessing those is
a `cannot find ... in scope` compile failure.

Cycle count and design capacity come from the `AppleSmartBattery` IOService
registry entry, through the `IORegistryEntryCreateCFProperty` path above. Read
them by the literal string keys `"CycleCount"`, `"DesignCapacity"`, and
`"AppleRawMaxCapacity"`. Obtain the service with
`IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))`
and release it with `IOObjectRelease` in a `defer`.

- **Read the IOPS description dict as one bridged dictionary, then subscript it
  with the `kIOPS*` constants `as String`.** Do NOT fight a String→CFString cast
  war key-by-key. The `kIOPS*` keys are `CFString` constants. Resolve the whole
  description ONCE with `.takeUnretainedValue() as? [String: Any]` (or
  `as NSDictionary`), then subscript with `kIOPSCurrentCapacityKey as String`.
  The constant carries the cast, so the dictionary stays `[String: Any]` and you
  never write a per-value `key as CFString` cast. The verbatim PASS idiom from
  the solver:

  ```swift
  // Resolve the description dict ONCE (Get ⇒ takeUnretainedValue):
  guard
      let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
      let first = sources.first,
      let description = IOPSGetPowerSourceDescription(blob, first)?
          .takeUnretainedValue() as? [String: Any]
  else { return Self.noBattery() }

  // Subscript with the constant `as String` — no String→CFString cast per key:
  let current = description[kIOPSCurrentCapacityKey as String]   // Any?
  let charging = description[kIOPSIsChargingKey as String]
  // health string compares against the value constants `as String`:
  switch description[kIOPSBatteryHealthKey as String] as? String {
  case kIOPSGoodValue as String: health = .normal
  case kIOPSFairValue as String: health = .serviceSoon
  case kIOPSPoorValue as String: health = .service
  default: health = .unknown
  }
  // cycle count is NOT in the IOPS dict — read the literal registry key:
  let cycleCount = intValue(registry["CycleCount"]) ?? 0
  ```

  Make the mapping a pure `static func map(description:registry:)` seam, and in
  tests feed it fixture dictionaries keyed by the real `kIOPS*` constants. For a
  mapping provider, forcing only a no-battery or XCTest-environment path is not
  enough coverage.
- `XCTAssertEqual(_, _, accuracy:)` takes a non-optional, so wrap optional
  fields: `XCTAssertEqual(try XCTUnwrap(info.timeToEmpty), 7200, accuracy: 0.001)`
  (mark the test `throws`), not `XCTAssertEqual(info.timeToEmpty, 7200, ...)`.
- These are Apple-only; guard them under the appropriate platform `#if` and keep
  them out of cross-platform targets unless an existing facade already wraps them.

//
//  TestOnlyOverridePolicy.swift
//  BurinCore
//
//  One owner for the question "may this process honor a test-only override?".
//
//  Several security-relevant environment variables exist only so a hermetic
//  test can redirect a durable store away from the developer's real machine:
//  the permission policy path, the hooks user-settings path, the provider
//  credential store path, and the Harn secret store path. Each one points a
//  security decision at a caller-supplied file, so honoring it in a shipped
//  build would let any hostile subprocess — or a `.env` a cloned repository
//  carries — re-aim that decision at a file it controls.
//
//  Before this policy existed, two sites spelled this rule out inline and two did
//  not gate at all. The rule now lives here, and the Rust owner
//  (`crates/burin-tui/util/src/test_only_override.rs`) states the same two
//  terms in the same order.
//
//  Deliberately NOT part of the rule: `NODE_ENV`, `VITEST`, `CI`, `TEST`, or
//  any other variable that is not Burin-namespaced. Developer shells and CI
//  images export those routinely, so keying on them would unlock a shipped
//  build on ambient environment alone. That was a real bug.
//

import Foundation

public enum TestOnlyOverridePolicy {

    /// The one opt-in that unlocks a test-only override in a release build.
    public static let testingEnvironmentKey = "BURIN_TESTING"

    /// Whether this build was compiled with `DEBUG`.
    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// The unlock decision as a pure function of its two inputs.
    ///
    /// This is the form that can be asserted, because the ambient wrapper
    /// cannot be: `swift test` builds `DEBUG`, so `isDebugBuild` is always true
    /// inside a test bundle and the ambient answer is always `true` there.
    /// Passing `isDebugBuild: false` is how a test states a claim about a
    /// *release* build without producing one.
    public static func isAllowed(isDebugBuild: Bool, burinTesting: String?) -> Bool {
        isDebugBuild || burinTesting == "1"
    }

    /// The unlock decision for this process.
    public static func isAllowed(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isAllowed(
            isDebugBuild: isDebugBuild,
            burinTesting: environment[testingEnvironmentKey]
        )
    }
}

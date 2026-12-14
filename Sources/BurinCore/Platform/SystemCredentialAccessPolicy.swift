import Foundation

/// One boundary for deciding whether this process may touch an operating-system
/// credential store. Test bundles are denied by default because their ad-hoc
/// signatures change between builds and can trigger login-Keychain ACL prompts.
public enum SystemCredentialAccessPolicy {
    public static let skipEnvironmentKey = "BURIN_SKIP_KEYCHAIN"
    public static let testOptInEnvironmentKey = "BURIN_TEST_KEYCHAIN"

    public static func isDisabled() -> Bool {
        isDisabled(
            environment: ProcessInfo.processInfo.environment,
            processName: ProcessInfo.processInfo.processName,
            testRuntimeLoaded: isXCTestRuntimeLoaded
        )
    }

    internal static var isXCTestRuntimeLoaded: Bool {
        #if canImport(ObjectiveC)
        NSClassFromString("XCTestCase") != nil || NSClassFromString("XCTest.XCTestCase") != nil
        #else
        false
        #endif
    }

    public static func isDisabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName,
        testRuntimeLoaded: Bool = false
    ) -> Bool {
        if BurinEnvironmentFlag.isEnabled(skipEnvironmentKey, environment: environment) {
            return true
        }
        guard testRuntimeLoaded || isTestProcess(environment: environment, processName: processName) else {
            return false
        }
        return !BurinEnvironmentFlag.isEnabled(testOptInEnvironmentKey, environment: environment)
    }

    public static func isTestProcess(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName
    ) -> Bool {
        processName.lowercased().contains("xctest")
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
    }
}

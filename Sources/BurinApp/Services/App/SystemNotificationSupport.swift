//
//  SystemNotificationSupport.swift
//  burin
//
//  Guards UserNotifications APIs that assume a real macOS application bundle.
//

import Foundation

enum SystemNotificationSupport {
    static func canUseUserNotifications(
        bundleURL: URL = Bundle.main.bundleURL,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        packageType: String? = Bundle.main.infoDictionary?["CFBundlePackageType"] as? String,
        isXCTestProcess: Bool = isRunningXCTest
    ) -> Bool {
        guard !isXCTestProcess else { return false }
        guard bundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame else { return false }
        guard packageType == "APPL" else { return false }
        guard let bundleIdentifier, !bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return true
    }

    private static var isRunningXCTest: Bool {
        NSClassFromString("XCTestCase") != nil || NSClassFromString("XCTest.XCTestCase") != nil
    }
}

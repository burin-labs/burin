import Foundation
import XCTest

final class ArchitectureGuardrailsTests: XCTestCase {
    func testBurinCoreDoesNotHardcodeMacOSDeveloperToolPaths() throws {
        let repoRoot = Self.repoRoot()
        let coreRoot = repoRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("BurinCore")
        let banned = [
            "/usr/bin/" + "git",
            "/opt/homebrew/bin/" + "rg",
            "/usr/bin/" + "which"
        ]

        var offenders: [String] = []
        for url in try Self.sourceFiles(under: coreRoot, extensions: ["swift"]) {
            let contents = try String(contentsOf: url, encoding: .utf8)
            let gitResolver = coreRoot.appendingPathComponent("Platform/GitExecutableResolver.swift")
            let forbidden = banned.filter { url != gitResolver || $0 != "/usr/bin/" + "git" }
            if forbidden.contains(where: contents.contains) {
                offenders.append(url.path.replacingOccurrences(of: repoRoot.path + "/", with: ""))
            }
        }

        XCTAssertTrue(
            offenders.isEmpty,
            "Route shared lookup through ExecutableResolver or GitExecutableResolver: \(offenders.joined(separator: ", "))"
        )
    }

    func testMacAppDoesNotDeclareUnusedAppleEventsAutomation() throws {
        let repoRoot = Self.repoRoot()
        let info = try Self.propertyList(
            under: repoRoot,
            pathComponents: ["Sources", "BurinApp", "Info.plist"]
        )
        let entitlements = try Self.propertyList(
            under: repoRoot,
            pathComponents: ["Sources", "BurinApp", "Burin.entitlements"]
        )

        XCTAssertNil(
            info["NSAppleEventsUsageDescription"],
            """
            BurinApp does not script other apps. Add sandboxed, target-scoped Apple Events entitlements \
            before restoring this usage description.
            """
        )
        XCTAssertFalse(
            entitlements["com.apple.security.automation.apple-events"] as? Bool ?? false,
            "The hardened runtime Apple Events entitlement grants broad Automation without target scoping."
        )
        XCTAssertNil(
            entitlements["com.apple.security.scripting-targets"],
            "BurinApp should not declare Apple Events scripting targets until it actually scripts another app."
        )
        XCTAssertNil(
            entitlements["com.apple.security.temporary-exception.apple-events"],
            "BurinApp should not declare temporary Apple Events exceptions until it actually scripts another app."
        )
    }

    /// `HarnVMBridge.terminationSummary` is literally `"exit <status>: <stderr>"`.
    /// Interpolating it into the turn-failure message is how a Rust panic
    /// reached the chat as `Error: Pipeline failed (exit 1: thread 'main'
    /// panicked at …)`. It belongs in the log (#6669 site 5).
    func testTurnFailureMessageDoesNotInterpolateTheTerminationSummary() throws {
        let repoRoot = Self.repoRoot()
        let agentLoop = repoRoot
            .appendingPathComponent("Sources/BurinApp/Services/Conversation/ConversationManager+AgentLoop.swift")
        let contents = try String(contentsOf: agentLoop, encoding: .utf8)

        for interpolation in ["summary.prefix(", "Pipeline failed (\\("] {
            XCTAssertFalse(
                contents.contains(interpolation),
                "The agent runtime's termination summary is being shown to the reader; log it instead."
            )
        }
    }

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func sourceFiles(under root: URL, extensions allowedExtensions: Set<String>) throws -> [URL] {
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        guard let enumerator else { return [] }

        var files: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true {
                if Self.prunedDirectoryNames.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true else { continue }
            if allowedExtensions.contains(url.pathExtension) {
                files.append(url)
            }
        }
        return files
    }

    private static func propertyList(
        under repoRoot: URL,
        pathComponents: [String]
    ) throws -> [String: Any] {
        let url = pathComponents.reduce(repoRoot) { partial, component in
            partial.appendingPathComponent(component)
        }
        let data = try Data(contentsOf: url)
        let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dictionary = value as? [String: Any] else {
            XCTFail("Expected dictionary property list at \(url.path)")
            return [:]
        }
        return dictionary
    }

    private static let prunedDirectoryNames: Set<String> = [
        ".build",
        ".git",
        ".swiftpm",
        "dist",
        "node_modules"
    ]
}

import Foundation
import XCTest
@testable import BurinApp

final class AppSandboxEntitlementsTests: XCTestCase {
    func testDeveloperIDAppAllowsAControllingTerminalAndMicrophone() throws {
        let entitlements = try loadEntitlements("Burin.entitlements")

        XCTAssertNil(entitlements["com.apple.security.app-sandbox"])
        XCTAssertEqual(entitlements["com.apple.security.device.audio-input"] as? Bool, true)
        XCTAssertNil(entitlements["com.apple.security.automation.apple-events"])
    }

    func testAppDoesNotDeclareAppleEventsUsage() throws {
        let info = try loadPlist("Info.plist")

        XCTAssertNil(info["NSAppleEventsUsageDescription"])
    }

    func testAppDeclaresVoiceDictationPrivacyDescriptions() throws {
        let info = try loadPlist("Info.plist")

        let microphone = try XCTUnwrap(info["NSMicrophoneUsageDescription"] as? String)
        let speech = try XCTUnwrap(info["NSSpeechRecognitionUsageDescription"] as? String)

        XCTAssertTrue(microphone.contains("microphone"))
        XCTAssertTrue(microphone.contains("on this Mac"))
        XCTAssertTrue(speech.contains("on-device"))
        XCTAssertTrue(speech.contains("composer text"))
    }

    func testAppDeclaresSystemIntegrationServicesAndURLScheme() throws {
        let info = try loadPlist("Info.plist")

        let urlTypes = try XCTUnwrap(info["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = urlTypes.flatMap { urlType in
            urlType["CFBundleURLSchemes"] as? [String] ?? []
        }
        XCTAssertTrue(schemes.contains("burin"))

        let services = try XCTUnwrap(info["NSServices"] as? [[String: Any]])
        let messages = Set(services.compactMap { $0["NSMessage"] as? String })
        XCTAssertTrue(messages.contains("openInBurin"))
        XCTAssertTrue(messages.contains("runBurinTaskOnSelection"))
    }

    func testAppDeclaresDocumentTypesForEditableFilesAndFolders() throws {
        let info = try loadPlist("Info.plist")

        let documentTypes = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
        let contentTypes = Set(documentTypes.flatMap { type in
            type["LSItemContentTypes"] as? [String] ?? []
        })
        XCTAssertTrue(contentTypes.contains("public.folder"))
        XCTAssertTrue(contentTypes.contains("public.source-code"))
        XCTAssertTrue(contentTypes.contains("public.plain-text"))

        let extensions = Set(documentTypes.flatMap { type in
            type["CFBundleTypeExtensions"] as? [String] ?? []
        })
        for ext in [
            "harn", "swift", "ts", "tsx", "js", "jsx", "py", "rs", "go", "jsonc",
            "md", "markdown", "yaml", "toml", "graphql", "proto", "tf", "txt", "log"
        ] {
            XCTAssertTrue(extensions.contains(ext), "Missing document extension: \(ext)")
        }
    }

    func testBundledHelpersDoNotInheritAnAppSandbox() throws {
        let entitlements = try loadEntitlements("BurinChildProcess.entitlements")

        XCTAssertTrue(entitlements.isEmpty)
    }

    @MainActor
    func testProjectSecurityScopeCreatesBookmarkForProjectURL() {
        let projectURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-scope-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectURL) }

        let grant = ProjectSecurityScopeManager.shared.prepareProjectURL(projectURL)

        XCTAssertEqual(grant.url.path, projectURL.standardizedFileURL.path)
        XCTAssertNotNil(grant.bookmarkData)
        XCTAssertEqual(
            ProjectSecurityScopeManager.shared.bookmarkData(for: projectURL.path),
            grant.bookmarkData
        )
        ProjectSecurityScopeManager.shared.stopAccessingProject(at: projectURL.path)
    }

    private func loadEntitlements(_ filename: String) throws -> [String: Any] {
        try loadPlist(filename)
    }

    private func loadPlist(_ filename: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BurinApp/\(filename)")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }
}

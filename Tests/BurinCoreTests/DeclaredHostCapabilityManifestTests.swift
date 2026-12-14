import AcceptanceSupport
import XCTest
@testable import BurinCore

final class DeclaredHostCapabilityManifestTests: XCTestCase {

    func testOptionalRequirementIsKnownWithoutRequiringAHandler() throws {
        let url = try writeTempManifest(#"{"runtime":{"operations":{"report":{"optional":true},"required":{}}}}"#)
        let contract = try DeclaredHostCapabilityManifest.loadContract(url: url).get()
        XCTAssertEqual(contract.operations["runtime"], ["report", "required"])
        XCTAssertEqual(contract.optionalOperations, ["runtime.report"])
    }

    func testMalformedOptionalRequirementCannotSilenceRequiredOperations() throws {
        let url = try writeTempManifest(#"{"runtime":{"operations":{"required":{"optional":"true"}}}}"#)
        guard case .failure(.decodeFailed) = DeclaredHostCapabilityManifest.loadContract(url: url) else {
            return XCTFail("invalid optionality must fail the declaration boundary")
        }
    }

    func testBundledDeclarationLoadsAndIsNonEmpty() throws {
        let result = DeclaredHostCapabilityManifest.load()
        let manifest = try result.get()
        XCTAssertFalse(manifest.isEmpty, "bundled host-capability declaration must not be empty")
        XCTAssertNotNil(manifest["runtime"])
    }

    func testMissingResourceIsUnavailableNotEmpty() {
        switch DeclaredHostCapabilityManifest.load(url: nil) {
        case .success:
            XCTFail("a missing resource must not decode as an empty declaration")
        case .failure(let error):
            XCTAssertEqual(error, .resourceMissing)
            XCTAssertTrue(error.missingCapabilitySentinel.contains("declared-manifest-unavailable"))
        }
    }

    func testUnreadableFileIsUnavailableNotEmpty() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-static-check-capabilities-missing-\(UUID().uuidString).json")
        switch DeclaredHostCapabilityManifest.load(url: url) {
        case .success:
            XCTFail("an unreadable path must not decode as an empty declaration")
        case .failure(let error):
            guard case .unreadable = error else {
                return XCTFail("expected unreadable, got \(error)")
            }
        }
    }

    func testMalformedJSONIsUnavailableNotEmpty() throws {
        let url = try writeTempManifest("{")
        switch DeclaredHostCapabilityManifest.load(url: url) {
        case .success:
            XCTFail("malformed JSON must not decode as an empty declaration")
        case .failure(let error):
            guard case .decodeFailed = error else {
                return XCTFail("expected decodeFailed, got \(error)")
            }
        }
    }

    func testEmptyObjectIsUnavailableNotEmpty() throws {
        let url = try writeTempManifest("{}")
        switch DeclaredHostCapabilityManifest.load(url: url) {
        case .success:
            XCTFail("an empty object must not count as a loaded declaration")
        case .failure(let error):
            XCTAssertEqual(error, .emptyDeclaration)
        }
    }

    func testMissingDeclaredCapabilitiesSurfacesLoadFailure() {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("declared-cap-\(UUID().uuidString)").path
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let del = MinimalAgentDelegate()
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: del, startTime: Date())
        let server = HarnHostServer(context: ctx, environment: env, delegate: del, pipelineBridge: bridge)

        let missing = server.missingDeclaredHostCapabilities(declaration: .failure(.resourceMissing))
        XCTAssertEqual(missing, [DeclaredHostCapabilityManifest.LoadError.resourceMissing.missingCapabilitySentinel])
        XCTAssertEqual(server.missingDeclaredHostCapabilities(), [])
    }

    private func writeTempManifest(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-static-check-capabilities-\(UUID().uuidString).json")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }
}

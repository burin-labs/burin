import XCTest
@testable import BurinCore

private struct PrivacyFixtureBoundary: Codable, Equatable {
    let reach: String
    let allowTrainingDiscounts: Bool
    enum CodingKeys: String, CodingKey {
        case reach
        case allowTrainingDiscounts = "allow_training_discounts"
    }
}

final class PrivacyProfileTests: XCTestCase {
    func testProviderDisclosureSurvivesAnIndependentPrivacyEdit() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":false},"hostedProviderDisclosure":["openai"]}"#.utf8).write(to: config)
        XCTAssertEqual(try HostedProviderDisclosure.load(path: config.path), ["openai"])
        try HostedProviderDisclosure.save(["anthropic"], path: config.path)
        XCTAssertEqual(try HostedProviderDisclosure.load(path: config.path), ["anthropic", "openai"])
        _ = try PrivacyProfile.update(path: config.path) { $0.allowTrainingDiscounts = true }
        let saved = try PrivacyProfile.loadValidated(path: config.path)
        XCTAssertEqual(try HostedProviderDisclosure.load(path: config.path), ["anthropic", "openai"])
        XCTAssertEqual(saved.inferenceReach, .anyHosted)
        XCTAssertTrue(saved.allowTrainingDiscounts)
    }

    func testSharedFixtureAndMalformedCeiling() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("test-fixtures/privacy-profile.canonical.json")
        XCTAssertEqual(try PrivacyProfile.loadSaved(path: fixture.path), PrivacyProfile(inferenceReach: .hostedOpenWeight))

        let malformed = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: malformed) }
        try Data(#"{"privacy":{"inferenceReach":"unknown","allowTrainingDiscounts":true}}"#.utf8)
            .write(to: malformed)
        XCTAssertThrowsError(try PrivacyProfile.loadSaved(path: malformed.path),
                             "unknown reach must not read as an unsaved profile")
    }

    func testAbsentProfileKeepsInferenceLocalAndDamagedProfilesRefuseLaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        XCTAssertNil(try PrivacyProfile.loadSaved(path: config.path))
        try Data(#"{"unrelated":true}"#.utf8).write(to: config)
        XCTAssertNil(try PrivacyProfile.loadSaved(path: config.path))
        XCTAssertEqual(try PrivacyProfile.loadValidated(path: config.path).inferenceReach, .localOnly)
        XCTAssertThrowsError(try PrivacyProfile.loadValidated(path: config.path).requireUnattestedRemoteInference(),
                             "missing consent must not admit hosted inference")
        _ = try PrivacyProfile.update(path: config.path) { $0.allowTrainingDiscounts = true }
        XCTAssertEqual(try PrivacyProfile.loadValidated(path: config.path).inferenceReach, .localOnly,
                       "changing training permission must not choose a hosted destination")
        for source in [
            "not-json", "[]", #"{"privacy":null}"#, #"{"privacy":{}}"#,
            #"{"privacy":{"inferenceReach":"anyHosted"}}"#,
            #"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":"secret-canary"}}"#,
            #"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":true,"unknown":true}}"#
        ] {
            try Data(source.utf8).write(to: config)
            XCTAssertThrowsError(try PrivacyProfile.loadSaved(path: config.path)) { error in
                XCTAssertEqual(error.localizedDescription, PrivacyProfileError.invalidConfiguration.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("secret-canary"))
            }
        }
    }

    func testSavedProfileProjectsTheRuntimeBoundaryWithoutDuplicatingAdmission() throws {
        struct Row: Decodable { let profile: PrivacyProfile; let boundary: PrivacyFixtureBoundary }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("test-fixtures/privacy-profile.boundaries.json")
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: fixture))
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(Set(rows.map { "\($0.profile.inferenceReach.rawValue):\($0.profile.allowTrainingDiscounts)" }).count, 6)
        for row in rows {
            XCTAssertEqual(try JSONDecoder().decode(PrivacyFixtureBoundary.self, from: Data(row.profile.hostBoundaryJSON.utf8)), row.boundary)
        }
    }

    func testMandatoryBoundaryCannotBeReplacedByProjectGrant() throws {
        let key = PrivacyProfile.hostBoundaryEnvironmentKey
        let untrusted = HarnSessionEnvironmentPolicy.Grant(name: "project-privacy", sourceEnvironmentVariable: "PROJECT_UNTRUSTED", exposedEnvironmentVariable: key)
        let boundary = PrivacyProfile(inferenceReach: .localOnly).hostBoundaryJSON
        for policy in [HarnSessionEnvironmentPolicy.inherited, .isolated, HarnSessionEnvironmentPolicy(kind: .granted, grants: [untrusted])] {
            let prepared = try policy.requiringInferenceBoundary(boundary, environment: [key: "untrusted", "BURIN_CONTROL": "control"])
            XCTAssertEqual(prepared.kind, .granted)
            XCTAssertEqual(prepared.grants.filter { $0.exposedEnvironmentVariable == key }.count, 1)
            let grant = prepared.grants.first { $0.exposedEnvironmentVariable == key }
            XCTAssertEqual(grant?.source, .literal(boundary))
            XCTAssertEqual(grant?.audience, .inProcess)
            XCTAssertEqual(prepared.grants.contains { $0.exposedEnvironmentVariable == "BURIN_CONTROL" }, policy.kind == .inherited)
        }
    }

    func testMeasuredMissingSourceCanOnlyRemoveAnOptionalInheritedGrantOnce() throws {
        let boundary = PrivacyProfile(inferenceReach: .localOnly).hostBoundaryJSON
        let policy = try HarnSessionEnvironmentPolicy.inherited.requiringInferenceBoundary(boundary, environment: ["BURIN_OPTIONAL": "value"])
        XCTAssertEqual(policy.optionalInheritedSourceCount, 1)
        let narrowed = policy.omittingUnavailableInheritedSource("BURIN_OPTIONAL", grantName: "burin-env:BURIN_OPTIONAL")
        XCTAssertEqual(narrowed?.optionalInheritedSourceCount, 0)
        XCTAssertNil(narrowed?.omittingUnavailableInheritedSource("BURIN_OPTIONAL", grantName: "burin-env:BURIN_OPTIONAL"))
        XCTAssertNil(policy.omittingUnavailableInheritedSource("BURIN_UNKNOWN", grantName: "burin-env:BURIN_UNKNOWN"))
        XCTAssertNil(policy.omittingUnavailableInheritedSource("BURIN_OPTIONAL", grantName: "unrelated-grant"))
        XCTAssertNil(policy.omittingUnavailableInheritedSource(PrivacyProfile.hostBoundaryEnvironmentKey, grantName: "burin-inference-boundary"))
        let explicit = try HarnSessionEnvironmentPolicy.granting(environmentVariables: ["BURIN_OPTIONAL"])
            .requiringInferenceBoundary(boundary, environment: ["BURIN_OPTIONAL": "value"])
        XCTAssertNil(explicit.omittingUnavailableInheritedSource("BURIN_OPTIONAL", grantName: "burin-env:BURIN_OPTIONAL"))
        let ambiguous = try HarnSessionEnvironmentPolicy.inherited.requiringInferenceBoundary(boundary, environment: ["BURIN_OPTIONAL ": "a", "BURIN_OPTIONAL\t": "b"])
        XCTAssertNil(ambiguous.omittingUnavailableInheritedSource("BURIN_OPTIONAL", grantName: "burin-env:BURIN_OPTIONAL"))
    }

    func testInvalidPolicyIsNotNormalizedIntoAnAuthorizedGrant() {
        let grant = HarnSessionEnvironmentPolicy.Grant(name: "explicit", sourceEnvironmentVariable: "REQUIRED", exposedEnvironmentVariable: "REQUIRED")
        for kind in [HarnSessionEnvironmentPolicy.Kind.inherited, .isolated] {
            XCTAssertThrowsError(try HarnSessionEnvironmentPolicy(kind: kind, grants: [grant])
                .requiringInferenceBoundary(PrivacyProfile(inferenceReach: .localOnly).hostBoundaryJSON, environment: [:]))
        }
    }

    func testRawModelLaunchLoadsValidatedCeilingAndRefusesDamagedSettings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burin-model-floor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        let tight = PrivacyProfile(inferenceReach: .localOnly)
        try JSONEncoder().encode(["privacy": tight]).write(to: config)
        let environment = try HarnVMBridge.harnModelProcessEnvironment(
            extra: [PrivacyProfile.hostBoundaryEnvironmentKey: "untrusted-wide-value", "UNRELATED": "retained"],
            privacyProfilePath: config.path
        )
        XCTAssertEqual(environment[PrivacyProfile.hostBoundaryEnvironmentKey], tight.hostBoundaryJSON)
        XCTAssertEqual(environment["UNRELATED"], "retained")
        try Data(#"{"privacy":{"inferenceReach":"unrecognized","allowTrainingDiscounts":false}}"#.utf8).write(to: config)
        let admittedEnvironment = HarnVMBridge.harnModelProcessEnvironment(
            extra: [PrivacyProfile.hostBoundaryEnvironmentKey: "untrusted-wide-value"],
            privacyProfile: tight
        )
        XCTAssertEqual(admittedEnvironment[PrivacyProfile.hostBoundaryEnvironmentKey], tight.hostBoundaryJSON,
                       "an admitted launch projects its saved snapshot without rereading changed settings")
        XCTAssertThrowsError(try HarnVMBridge.harnModelProcessEnvironment(extra: [:], privacyProfilePath: config.path))
        try Data(#"{"unrelated":true}"#.utf8).write(to: config)
        XCTAssertEqual(try HarnVMBridge.harnModelProcessEnvironment(extra: [:], privacyProfilePath: config.path)[
            PrivacyProfile.hostBoundaryEnvironmentKey], PrivacyProfile().hostBoundaryJSON,
            "an unsaved profile installs the local-only ceiling")
    }
}

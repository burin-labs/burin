import XCTest
@testable import BurinCore

final class DashboardWidgetManifestTests: XCTestCase {
    func testRoundTripDecodesAndEncodes() throws {
        let manifest = makeInlineManifest()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)

        let decoded = try DashboardWidgetManifestLoader.decode(data)
        XCTAssertEqual(decoded, manifest)
    }

    func testRejectsUnsupportedSchema() throws {
        var manifest = makeInlineManifest()
        manifest.schema = "evil.schema"
        let data = try jsonData(manifest)
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.decode(data)) { error in
            guard case DashboardWidgetManifestError.unsupportedSchema(let found) = error else {
                XCTFail("expected unsupportedSchema, got \(error)")
                return
            }
            XCTAssertEqual(found, "evil.schema")
        }
    }

    func testRejectsUnsupportedSchemaVersion() throws {
        var manifest = makeInlineManifest()
        manifest.schemaVersion = 99
        let data = try jsonData(manifest)
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.decode(data)) { error in
            guard case DashboardWidgetManifestError.unsupportedSchemaVersion(let found) = error else {
                XCTFail("expected unsupportedSchemaVersion, got \(error)")
                return
            }
            XCTAssertEqual(found, 99)
        }
    }

    func testRejectsInvalidWidgetID() throws {
        let manifest = makeInlineManifest(widgetID: "bad id with spaces")
        let data = try jsonData(manifest)
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.decode(data)) { error in
            guard case DashboardWidgetManifestError.invalidWidgetID = error else {
                XCTFail("expected invalidWidgetID, got \(error)")
                return
            }
        }
    }

    func testRejectsMissingFallback() throws {
        let manifest = DashboardWidgetManifest(
            widgetID: "id",
            version: "1.0.0",
            title: "T",
            summary: "S",
            fallback: DashboardWidgetFallback(plainText: ""),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 0),
            source: .inlineHTML("<p>ok</p>"),
            contentHash: "abc"
        )
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.validate(manifest)) { error in
            guard case DashboardWidgetManifestError.emptyFallback = error else {
                XCTFail("expected emptyFallback, got \(error)")
                return
            }
        }
    }

    func testRejectsDuplicateHostAction() throws {
        var manifest = makeInlineManifest()
        manifest = DashboardWidgetManifest(
            widgetID: manifest.widgetID,
            version: manifest.version,
            title: manifest.title,
            summary: manifest.summary,
            fallback: manifest.fallback,
            provenance: manifest.provenance,
            createdAt: manifest.createdAt,
            source: manifest.source,
            assets: manifest.assets,
            capabilities: manifest.capabilities,
            networkPolicy: manifest.networkPolicy,
            hostActions: [
                DashboardWidgetHostAction(name: "host.echo", summary: "Echo"),
                DashboardWidgetHostAction(name: "host.echo", summary: "Echo dup")
            ],
            contentHash: manifest.contentHash
        )
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.validate(manifest)) { error in
            guard case DashboardWidgetManifestError.duplicateActionName(let name) = error else {
                XCTFail("expected duplicateActionName, got \(error)")
                return
            }
            XCTAssertEqual(name, "host.echo")
        }
    }

    func testRejectsInvalidActionName() throws {
        let manifest = DashboardWidgetManifest(
            widgetID: "id",
            version: "1.0.0",
            title: "T",
            summary: "S",
            fallback: DashboardWidgetFallback(plainText: "ok"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 0),
            source: .inlineHTML("<p>ok</p>"),
            hostActions: [DashboardWidgetHostAction(name: "Host.Caps", summary: "wrong case")],
            contentHash: "abc"
        )
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.validate(manifest)) { error in
            guard case DashboardWidgetManifestError.invalidActionName = error else {
                XCTFail("expected invalidActionName, got \(error)")
                return
            }
        }
    }

    func testRejectsTraversalEntryPath() throws {
        let manifest = DashboardWidgetManifest(
            widgetID: "id",
            version: "1.0.0",
            title: "T",
            summary: "S",
            fallback: DashboardWidgetFallback(plainText: "ok"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 0),
            source: .bundle(entry: "../outside.html"),
            contentHash: "abc"
        )
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.validate(manifest)) { error in
            guard case DashboardWidgetManifestError.invalidEntryPath = error else {
                XCTFail("expected invalidEntryPath, got \(error)")
                return
            }
        }
    }

    func testRejectsInvalidHost() throws {
        let manifest = DashboardWidgetManifest(
            widgetID: "id",
            version: "1.0.0",
            title: "T",
            summary: "S",
            fallback: DashboardWidgetFallback(plainText: "ok"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 0),
            source: .inlineHTML("<p>ok</p>"),
            networkPolicy: DashboardWidgetNetworkPolicy(
                allowedHosts: ["api.example.com", " bad host "]
            ),
            contentHash: "abc"
        )
        XCTAssertThrowsError(try DashboardWidgetManifestLoader.validate(manifest)) { error in
            guard case DashboardWidgetManifestError.invalidHostPattern = error else {
                XCTFail("expected invalidHostPattern, got \(error)")
                return
            }
        }
    }

    func testComputeContentDigestForInlineHTMLIsStable() throws {
        let digestA = try DashboardWidgetManifestLoader.computeContentDigest(
            source: .inlineHTML("<p>hello</p>"),
            bundleRoot: nil
        )
        let digestB = try DashboardWidgetManifestLoader.computeContentDigest(
            source: .inlineHTML("<p>hello</p>"),
            bundleRoot: nil
        )
        let digestDifferent = try DashboardWidgetManifestLoader.computeContentDigest(
            source: .inlineHTML("<p>hello world</p>"),
            bundleRoot: nil
        )
        XCTAssertEqual(digestA, digestB)
        XCTAssertNotEqual(digestA, digestDifferent)
        XCTAssertEqual(digestA.count, 64)
    }

    func testLoadFromBundleVerifiesDigestAndEntryFile() throws {
        let bundleRoot = try makeTempDirectory()
        let entryPath = bundleRoot.appendingPathComponent("index.html")
        try "<p>bundled</p>".write(to: entryPath, atomically: true, encoding: .utf8)
        let manifestURL = bundleRoot.appendingPathComponent("manifest.json")

        let computed = try DashboardWidgetManifestLoader.computeContentDigest(
            source: .bundle(entry: "index.html"),
            bundleRoot: bundleRoot
        )
        let manifest = DashboardWidgetManifest(
            widgetID: "bundle.demo",
            version: "1.0.0",
            title: "Bundled",
            summary: "Bundled widget",
            fallback: DashboardWidgetFallback(plainText: "bundled fallback"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: .bundle(entry: "index.html"),
            contentHash: computed
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: manifestURL)

        let loaded = try DashboardWidgetManifestLoader.loadFromBundle(at: manifestURL)
        XCTAssertEqual(loaded.widgetID, "bundle.demo")
        XCTAssertEqual(loaded.contentHash, computed)
    }

    func testLoadFromBundleRejectsDigestMismatch() throws {
        let bundleRoot = try makeTempDirectory()
        let entryPath = bundleRoot.appendingPathComponent("index.html")
        try "<p>bundled</p>".write(to: entryPath, atomically: true, encoding: .utf8)
        let manifestURL = bundleRoot.appendingPathComponent("manifest.json")

        let manifest = DashboardWidgetManifest(
            widgetID: "bundle.demo",
            version: "1.0.0",
            title: "Bundled",
            summary: "Bundled widget",
            fallback: DashboardWidgetFallback(plainText: "bundled fallback"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: .bundle(entry: "index.html"),
            contentHash: "not-the-real-digest"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: manifestURL)

        XCTAssertThrowsError(try DashboardWidgetManifestLoader.loadFromBundle(at: manifestURL)) { error in
            guard case DashboardWidgetManifestError.digestMismatch = error else {
                XCTFail("expected digestMismatch, got \(error)")
                return
            }
        }
    }

    private func makeInlineManifest(widgetID: String = "demo") -> DashboardWidgetManifest {
        DashboardWidgetManifest(
            widgetID: widgetID,
            version: "1.0.0",
            title: "Demo",
            summary: "Demo summary",
            fallback: DashboardWidgetFallback(plainText: "Fallback text"),
            provenance: DashboardProvenance(source: .agent, actorID: "test"),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: .inlineHTML("<p>hello</p>"),
            assets: [DashboardWidgetAsset(path: "main.js", kind: .javascript)],
            capabilities: [.hostBridge],
            networkPolicy: DashboardWidgetNetworkPolicy(allowedHosts: ["api.example.com"]),
            hostActions: [
                DashboardWidgetHostAction(name: "host.echo", summary: "Echo payload back"),
                DashboardWidgetHostAction(name: "host.notify", summary: "Send a notification")
            ],
            contentHash: "deadbeef"
        )
    }

    private func jsonData(_ manifest: DashboardWidgetManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(manifest)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-widget-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

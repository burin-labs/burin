//
//  VegaLiteRendererTests.swift
//  BurinAppTests
//
//  #1509 follow-up: a vega-lite artifact must dispatch to the live
//  `VegaLiteRendererView` when its spec is a renderable JSON object, and a
//  malformed spec must degrade to the Harn-supplied `fallback` text rather
//  than rendering a blank/broken chart.
//

import XCTest
import BurinCore
@testable import BurinApp

final class VegaLiteRendererTests: XCTestCase {

    private func vegaLiteArtifact(spec: ACPValue) -> ArtifactEntry {
        ArtifactEntry(
            artifactId: "art-1",
            kind: .vegaLite,
            title: "Chart",
            mimeType: "application/vnd.vegalite.v5+json",
            spec: spec,
            fallback: "Bar chart: A=1, B=2"
        )
    }

    private var validSpec: ACPValue {
        .object([
            "$schema": .string("https://vega.github.io/schema/vega-lite/v5.json"),
            "mark": .string("bar"),
            "data": .object(["values": .array([
                .object(["a": .string("A"), "b": .int(1)]),
                .object(["a": .string("B"), "b": .int(2)])
            ])]),
            "encoding": .object([
                "x": .object(["field": .string("a"), "type": .string("nominal")]),
                "y": .object(["field": .string("b"), "type": .string("quantitative")])
            ])
        ])
    }

    // MARK: - Dispatch (valid spec → live renderer)

    func testValidSpecProducesRenderableJSON() {
        // `ArtifactRendererView` dispatches to the live renderer iff
        // `specJSON` is non-nil; assert the valid spec clears that gate.
        let json = VegaLiteRendererView.specJSON(validSpec)
        XCTAssertNotNil(json)
        XCTAssertTrue(json?.contains("\"mark\":\"bar\"") ?? false)
    }

    // MARK: - Malformed spec → fallback

    func testNonObjectSpecDegradesToFallback() {
        // A vega-lite artifact whose spec is a bare string (not an object)
        // cannot be embedded — `specJSON` returns nil so the dispatcher
        // shows `fallback`.
        let artifact = vegaLiteArtifact(spec: .string("not a spec"))
        XCTAssertNil(VegaLiteRendererView.specJSON(artifact.spec))
    }

    func testArraySpecDegradesToFallback() {
        let artifact = vegaLiteArtifact(spec: .array([.int(1), .int(2)]))
        XCTAssertNil(VegaLiteRendererView.specJSON(artifact.spec))
    }

    func testEmptyObjectStillSerializes() {
        // An empty object is a (degenerate) valid JSON object; vega-embed
        // will reject it and the WebView callback reports failure, which the
        // view translates into a fallback. `specJSON` itself returns non-nil.
        XCTAssertNotNil(VegaLiteRendererView.specJSON(.object([:])))
    }

    // MARK: - Offline HTML shell (no CDN)

    func testHTMLLoadsLocalScriptsNotCDN() {
        guard let json = VegaLiteRendererView.specJSON(validSpec) else {
            return XCTFail("valid spec should serialize")
        }
        let html = VegaWebViewRepresentable.buildHTML(specJSON: json, isDarkMode: false)
        XCTAssertTrue(html.contains("src=\"vega.min.js\""))
        XCTAssertTrue(html.contains("src=\"vega-lite.min.js\""))
        XCTAssertTrue(html.contains("src=\"vega-embed.min.js\""))
        // No CDN <script> reference must leak in. (The embedded spec may
        // carry a `$schema` URL string, but that is a Vega identifier, never
        // fetched — the sandbox denies network navigations regardless.)
        XCTAssertFalse(html.contains("cdn.jsdelivr.net"))
        XCTAssertFalse(html.contains("src=\"http"))
        XCTAssertFalse(html.contains("src=\"//"))
        // The spec must be embedded for offline render.
        XCTAssertTrue(html.contains("\"mark\":\"bar\""))
    }

    func testBundledVegaScriptsExist() {
        // The vendored bundles must ship in the app resource bundle so the
        // file:// loads resolve at runtime.
        let bundle = BurinAppResources.bundle
        for name in ["vega", "vega-lite", "vega-embed"] {
            XCTAssertNotNil(
                bundle.url(forResource: name, withExtension: "js")
                    ?? bundle.url(forResource: "\(name).min", withExtension: "js"),
                "missing bundled \(name) script"
            )
        }
    }
}

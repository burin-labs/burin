//
//  ContributionPreviewPane.swift
//  burin
//
//  Editor preview pane backed by an extension's `editor.preview` contribution.
//  Reuses the hardened sandboxed-web stack (CSP, WKContentRuleList, bundle
//  loading, host bridge) by synthesizing a widget manifest from the
//  contribution. The pane is recreated when the document changes (keyed `.id`)
//  so a save re-renders; the per-instance bridge serves the latest text via a
//  `document.read` host action — no host→JS push needed.
//

import SwiftUI
import BurinCore

struct ContributionPreviewPane: View {
    let installed: InstalledExtension
    let contribution: Contribution
    let filePath: String
    let content: String

    var body: some View {
        PreviewWebViewHost(
            installed: installed,
            contribution: contribution,
            filePath: filePath,
            content: content
        )
        // Recreate the sandboxed webview when the document text changes so the
        // preview recompiles on save. (Request/response bridge has no push.)
        .id(filePath + "#" + String(content.count) + "#" + String(content.hashValue))
    }
}

/// Holds the `@StateObject` controller; recreated by the `.id(...)` above.
private struct PreviewWebViewHost: View {
    @StateObject private var controller: DashboardWidgetController

    init(installed: InstalledExtension, contribution: Contribution, filePath: String, content: String) {
        let manifest = ContributionPreviewManifest.make(
            installed: installed, contribution: contribution, filePath: filePath)
        let bridge = ExtensionPreviewBridge(filePath: filePath, documentText: content)
        _controller = StateObject(
            wrappedValue: DashboardWidgetController(
                manifest: manifest,
                bundleRoot: URL(fileURLWithPath: installed.basePath),
                bridge: bridge
            ))
    }

    var body: some View {
        DashboardWidgetWebView(controller: controller)
            .onAppear { controller.requestActivation() }
    }
}

/// Synthesizes a `DashboardWidgetManifest` from a preview contribution so the
/// existing sandbox policy/loader can host it unchanged.
enum ContributionPreviewManifest {
    static func make(
        installed: InstalledExtension,
        contribution: Contribution,
        filePath: String
    ) -> DashboardWidgetManifest {
        let entry = contribution.config["entry"]?.stringValue ?? "index.html"
        let widgetID = sanitizedID("\(installed.id).\(contribution.id)")
        let version = installed.identity?.version ?? "0"
        let allowedHosts = contribution.config["allowedHosts"]?.stringArray ?? []
        let networkPolicy =
            allowedHosts.isEmpty
            ? DashboardWidgetNetworkPolicy.denyAll
            : DashboardWidgetNetworkPolicy(allowedHosts: allowedHosts)
        return DashboardWidgetManifest(
            widgetID: widgetID,
            version: version,
            title: contribution.title ?? contribution.id,
            summary: L10n.Extensions.previewSummary(
                fileName: (filePath as NSString).lastPathComponent),
            fallback: DashboardWidgetFallback(plainText: L10n.Extensions.previewUnavailable),
            provenance: DashboardProvenance(source: .system, summary: installed.displayName),
            createdAt: Date(timeIntervalSince1970: 0),
            source: .bundle(entry: entry),
            networkPolicy: networkPolicy,
            hostActions: [
                DashboardWidgetHostAction(
                    name: "document.read",
                    summary: "Read the current document path and text")
            ],
            contentHash: "\(widgetID)@\(version)"
        )
    }

    /// Coerce to `DashboardWidgetManifest.widgetIDPattern`
    /// (`^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$`).
    private static func sanitizedID(_ raw: String) -> String {
        let mapped = raw.map { char -> Character in
            char.isLetter || char.isNumber || char == "_" || char == "." || char == "-"
                ? char : "-"
        }
        var result = String(mapped.prefix(64))
        if let first = result.first, !(first.isLetter || first.isNumber) {
            result = "x" + result.dropFirst()
        }
        return result.isEmpty ? "preview" : result
    }
}

/// Serves the current document to the preview JS. Immutable per instance (the
/// pane is recreated on document change), so a value type is Sendable for free.
private struct ExtensionPreviewBridge: DashboardWidgetHostBridge {
    let filePath: String
    let documentText: String

    func handle(
        request _: DashboardWidgetBridgeRequest,
        action: DashboardWidgetHostAction,
        manifest _: DashboardWidgetManifest
    ) async -> Result<BurinCore.JSONValue?, DashboardWidgetBridgeError> {
        switch action.name {
        case "document.read":
            return .success(
                .object([
                    "path": .string(filePath),
                    "text": .string(documentText)
                ]))
        default:
            return .failure(
                DashboardWidgetBridgeError(
                    code: "unknown_action", message: "Unsupported preview action: \(action.name)"))
        }
    }
}

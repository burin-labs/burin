//
//  VegaLiteRendererView.swift
//  burin
//
//  Renders a Vega-Lite v5 chart spec (mime
//  `application/vnd.vegalite.v5+json`) live in a sandboxed WKWebView.
//  Mirrors `MermaidRendererView`: the vega / vega-lite / vega-embed
//  bundles are vendored as app resources (#1509) and loaded over file://
//  via the bundle resource directory as `baseURL` — no CDN fetch, and the
//  WebView denies every non-file navigation so a hostile spec cannot reach
//  the network.
//
//  Render outcome is reported back through a `vegaCallback` message
//  handler. On any parse/compile/runtime failure (or a render timeout) the
//  view calls `onRenderFailed`, letting `ArtifactRendererView` degrade to
//  the Harn-supplied `fallback` text rather than showing a blank chart.
//

import BurinCore
import SwiftUI
import WebKit

// MARK: - Vega-Lite Renderer View

struct VegaLiteRendererView: View {
    /// The Vega-Lite v5 spec as structured JSON (the artifact `spec`).
    let spec: ACPValue
    /// Invoked when the embedded chart fails to render so the caller can
    /// fall back to the degraded text form. Called at most once.
    let onRenderFailed: () -> Void

    @State private var chartHeight: CGFloat = 240
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VegaWebViewRepresentable(
            specJSON: Self.specJSON(spec),
            isDarkMode: colorScheme == .dark,
            height: $chartHeight,
            onRenderFailed: onRenderFailed
        )
        .frame(height: chartHeight)
        .background(Color(nsColor: .controlBackgroundColor))
        .continuousCornerRadius(BurinCornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(BurinColors.accent.opacity(0.15), lineWidth: 0.5)
        )
    }

    /// Serialize the spec to a compact JSON string for embedding in the
    /// HTML shell. Returns `nil` (so the caller falls back) when the spec
    /// is not encodable or is not a JSON object. `nonisolated` — a pure
    /// transform with no view state, callable from the dispatcher and tests.
    nonisolated static func specJSON(_ spec: ACPValue) -> String? {
        guard case .object = spec else { return nil }
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(spec),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }
}

// MARK: - WKWebView Wrapper

struct VegaWebViewRepresentable: NSViewRepresentable {
    /// Pre-serialized Vega-Lite spec JSON, or `nil` when the spec could not
    /// be encoded (the coordinator reports failure immediately).
    let specJSON: String?
    let isDarkMode: Bool
    @Binding var height: CGFloat
    let onRenderFailed: () -> Void

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let userContentController = WKUserContentController()
        userContentController.add(context.coordinator, name: "vegaCallback")
        config.userContentController = userContentController

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard let specJSON else {
            // Unencodable spec — degrade without ever touching the WebView.
            context.coordinator.reportFailure()
            return
        }
        let key = "\(specJSON)-\(isDarkMode)"
        if context.coordinator.lastKey != key {
            context.coordinator.lastKey = key
            context.coordinator.resetForReload()
            let html = Self.buildHTML(specJSON: specJSON, isDarkMode: isDarkMode)
            // The relative <script src="vega*.min.js"> references resolve
            // against the bundle resource directory passed as `baseURL`, so
            // they load the locally-vendored copies over file:// rather than
            // from a CDN.
            let baseURL = BurinAppResources.bundle.resourceURL
            webView.loadHTMLString(html, baseURL: baseURL)
            context.coordinator.armRenderTimeout(for: webView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(height: $height, onRenderFailed: onRenderFailed)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastKey = ""
        @Binding var height: CGFloat
        private let onRenderFailed: () -> Void
        private var didReportOutcome = false

        init(height: Binding<CGFloat>, onRenderFailed: @escaping () -> Void) {
            _height = height
            self.onRenderFailed = onRenderFailed
        }

        func resetForReload() {
            didReportOutcome = false
        }

        /// Sandbox: allow the initial in-memory document and the local
        /// file:// script loads; deny everything else (http(s), data:, etc.)
        /// so a hostile spec cannot exfiltrate or fetch over the network.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let scheme = navigationAction.request.url?.scheme?.lowercased() else {
                decisionHandler(.allow)
                return
            }
            if scheme == "file" || scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        /// If vega-embed never reports back (e.g. a script failed to load),
        /// degrade to fallback after a grace period so the view is never
        /// left blank.
        func armRenderTimeout(for webView: WKWebView) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                self?.reportFailure()
            }
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            reportFailure()
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            reportFailure()
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard let body = message.body as? [String: Any],
                  let status = body["status"] as? String else {
                return
            }
            if status == "ok" {
                didReportOutcome = true
                if let h = body["height"] as? CGFloat, h > 0 {
                    DispatchQueue.main.async { self.height = min(h + 24, 600) }
                }
            } else {
                reportFailure()
            }
        }

        func reportFailure() {
            guard !didReportOutcome else { return }
            didReportOutcome = true
            DispatchQueue.main.async { self.onRenderFailed() }
        }
    }

    nonisolated static func buildHTML(specJSON: String, isDarkMode: Bool) -> String {
        let bgColor = isDarkMode ? "#1e1e2e" : "#ffffff"
        let textColor = isDarkMode ? "#e5e5e5" : "#333333"
        // Vega-Embed's `actions: false` hides the export/source menu; we set
        // a transparent background and feed the host color scheme through.
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <script src="vega.min.js"></script>
        <script src="vega-lite.min.js"></script>
        <script src="vega-embed.min.js"></script>
        <style>
            body { margin: 0; padding: 8px; background: transparent; color: \(textColor); font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
            #vega-container { display: inline-block; }
        </style>
        </head>
        <body>
        <div id="vega-container"></div>
        <script>
            function reportOK() {
                var c = document.getElementById('vega-container');
                var h = c ? c.offsetHeight : 0;
                try { window.webkit.messageHandlers.vegaCallback.postMessage({ status: 'ok', height: h }); } catch (e) {}
            }
            function reportFail() {
                try { window.webkit.messageHandlers.vegaCallback.postMessage({ status: 'fail' }); } catch (e) {}
            }
            window.addEventListener('error', reportFail);
            try {
                if (typeof vegaEmbed !== 'function') { reportFail(); }
                else {
                    var spec = \(specJSON);
                    vegaEmbed('#vega-container', spec, {
                        actions: false,
                        renderer: 'svg',
                        background: '\(bgColor)',
                        loader: { http: { mode: 'no-cors' } }
                    }).then(function () { reportOK(); }).catch(function () { reportFail(); });
                }
            } catch (e) { reportFail(); }
        </script>
        </body>
        </html>
        """
    }
}

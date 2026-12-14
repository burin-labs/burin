//
//  MermaidRendererView.swift
//  burin
//
//  Renders Mermaid diagrams via WKWebView with CDN-loaded mermaid.js.
//  Supports light/dark theme, auto-sizing to SVG content, Copy as SVG,
//  and a toggle to show raw diagram source.
//

import SwiftUI
import WebKit

// MARK: - Mermaid Renderer View

struct MermaidRendererView: View {
    let diagram: String
    @State private var diagramHeight: CGFloat = 200
    @State private var showSource = false
    @State private var copiedSVG = false
    @State private var svgContent: String = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header bar
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.doc.horizontal")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.accent)
                Text("Diagram")
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(BurinColors.accent)

                Spacer()

                // Toggle raw source
                                Button(action: { showSource.toggle() }, label: {
                    HStack(spacing: 2) {
                        Image(systemName: showSource ? "eye.slash" : "eye")
                            .font(.burin(BurinFontSize.caption))
                        Text(showSource ? "Hide source" : "Show source")
                            .font(.burin(BurinFontSize.caption))
                    }
                    .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()

                // Copy as SVG
                Button(action: copySVG) {
                    HStack(spacing: 2) {
                        Image(systemName: copiedSVG ? "checkmark" : "photo.on.rectangle")
                            .font(.burin(BurinFontSize.caption))
                        Text("Copy SVG")
                            .font(.burin(BurinFontSize.caption))
                    }
                    .foregroundColor(copiedSVG ? .green : .gray)
                }
                .buttonStyle(.plain)
                .plainButtonHover()

                // Copy source
                Button(action: copySource) {
                    Image(systemName: "doc.on.doc")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help("Copy Mermaid source")
                .accessibilityLabel("Copy Mermaid source")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(BurinColors.accent.opacity(0.05))

            if showSource {
                // Raw source view
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(diagram)
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            }

            // Rendered diagram
            MermaidWebViewRepresentable(
                diagram: diagram,
                isDarkMode: colorScheme == .dark,
                height: $diagramHeight,
                svgContent: $svgContent
            )
            .frame(height: diagramHeight)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .continuousCornerRadius(BurinCornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(BurinColors.accent.opacity(0.15), lineWidth: 0.5)
        )
    }

    private func copySource() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("```mermaid\n\(diagram)\n```", forType: .string)
    }

    private func copySVG() {
        guard !svgContent.isEmpty else { return }
        // F24 mitigation: scrub <script> elements, on*= event handlers, and
        // javascript:/data:/vbscript: URLs from the SVG before it lands on
        // NSPasteboard. Even with mermaid.js bundled locally (F7), an
        // attacker-controlled Mermaid diagram source can produce SVG with
        // hostile inline content that would execute when the user pastes
        // it into another app.
        let sanitized = MermaidSVGSanitizer.sanitize(svgContent)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sanitized, forType: .string)
        copiedSVG = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedSVG = false }
    }
}

/// F24 mitigation. Pasteboard-safe SVG sanitization for the Mermaid
/// renderer's "Copy SVG" affordance. Removes the three classes of inline
/// vectors a downstream paste target could execute:
///   * `<script>...</script>` blocks
///   * `on*=` event handler attributes (onclick, onload, onerror, …)
///   * `href` / `xlink:href` / `src` values starting with javascript:,
///     data:, or vbscript:
///
/// Regex-based to avoid pulling in a full XML parser; the goal is to
/// remove the dangerous tokens, not to validate the SVG.
enum MermaidSVGSanitizer {
    static func sanitize(_ svg: String) -> String {
        var out = svg

        // Strip <script>…</script> blocks (case-insensitive, dot matches \n).
        out = applyRegex(
            pattern: #"<script\b[^>]*>[\s\S]*?</script>"#,
            in: out,
            template: ""
        )
        // Strip self-closing or empty script tags.
        out = applyRegex(
            pattern: #"<script\b[^>]*/?>"#,
            in: out,
            template: ""
        )
        // Strip on*= handler attributes (onclick=, onload="alert(1)", etc.)
        out = applyRegex(
            pattern: #"\s+on[a-zA-Z]+\s*=\s*"[^"]*""#,
            in: out,
            template: ""
        )
        out = applyRegex(
            pattern: #"\s+on[a-zA-Z]+\s*=\s*'[^']*'"#,
            in: out,
            template: ""
        )
        out = applyRegex(
            pattern: #"\s+on[a-zA-Z]+\s*=\s*[^\s>]+"#,
            in: out,
            template: ""
        )
        // Strip dangerous href / xlink:href / src values.
        let badSchemes = ["javascript", "data", "vbscript"]
        for scheme in badSchemes {
            for attr in ["href", "xlink:href", "src"] {
                out = applyRegex(
                    pattern: "\\s+\(attr)\\s*=\\s*\"\\s*\(scheme):[^\"]*\"",
                    in: out,
                    template: "",
                    options: [.caseInsensitive]
                )
                out = applyRegex(
                    pattern: "\\s+\(attr)\\s*=\\s*'\\s*\(scheme):[^']*'",
                    in: out,
                    template: "",
                    options: [.caseInsensitive]
                )
            }
        }
        return out
    }

    private static func applyRegex(
        pattern: String,
        in text: String,
        template: String,
        options: NSRegularExpression.Options = [.caseInsensitive, .dotMatchesLineSeparators]
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: template
        )
    }
}

// MARK: - WKWebView Wrapper

struct MermaidWebViewRepresentable: NSViewRepresentable {
    let diagram: String
    let isDarkMode: Bool
    @Binding var height: CGFloat
    @Binding var svgContent: String

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let userContentController = WKUserContentController()
        userContentController.add(context.coordinator, name: "mermaidCallback")
        config.userContentController = userContentController

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let key = "\(diagram)-\(isDarkMode)"
        if context.coordinator.lastKey != key {
            context.coordinator.lastKey = key
            let html = Self.buildHTML(diagram: diagram, isDarkMode: isDarkMode)
            // F7: load with the bundle resource directory as baseURL so
            // the <script src="mermaid.min.js"> reference resolves to the
            // locally-bundled copy instead of cdn.jsdelivr.net.
            let baseURL = BurinAppResources.bundle.resourceURL
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(height: $height, svgContent: $svgContent)
    }

    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastKey = ""
        @Binding var height: CGFloat
        @Binding var svgContent: String

        init(height: Binding<CGFloat>, svgContent: Binding<String>) {
            _height = height
            _svgContent = svgContent
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // Wait a beat for mermaid.js to render, then measure
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                webView.evaluateJavaScript(
                    "document.getElementById('mermaid-container').offsetHeight"
                ) { result, _ in
                    if let h = result as? CGFloat, h > 0 {
                        DispatchQueue.main.async {
                            self.height = min(h + 20, 600)
                        }
                    }
                }

                // Extract SVG for copy
                webView.evaluateJavaScript(
                    "document.querySelector('#mermaid-container svg')?.outerHTML ?? ''"
                ) { result, _ in
                    if let svg = result as? String, !svg.isEmpty {
                        DispatchQueue.main.async {
                            self.svgContent = svg
                        }
                    }
                }
            }
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            // Handle callbacks from mermaid.js if needed
            if let body = message.body as? [String: Any] {
                if let h = body["height"] as? CGFloat, h > 0 {
                    DispatchQueue.main.async {
                        self.height = min(h + 20, 600)
                    }
                }
                if let svg = body["svg"] as? String {
                    DispatchQueue.main.async {
                        self.svgContent = svg
                    }
                }
            }
        }
    }

    static func buildHTML(diagram: String, isDarkMode: Bool) -> String {
        let escaped = escapeDiagram(diagram)
        let theme = isDarkMode ? "dark" : "default"
        let bgColor = isDarkMode ? "#1e1e2e" : "#ffffff"
        let textColor = isDarkMode ? "#e5e5e5" : "#333333"
        let primaryColor = isDarkMode ? "#7c3aed" : "#6d28d9"
        let lineColor = isDarkMode ? "#888" : "#666"
        let tertiaryColor = isDarkMode ? "#2d2d3d" : "#f3f4f6"

        let vars = MermaidThemeVars(
            theme: theme, bgColor: bgColor, textColor: textColor,
            primaryColor: primaryColor, lineColor: lineColor, tertiaryColor: tertiaryColor
        )
        return buildHTMLTemplate(escaped: escaped, vars: vars)
    }

    private static func escapeDiagram(_ diagram: String) -> String {
        diagram
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private struct MermaidThemeVars {
        let theme: String
        let bgColor: String
        let textColor: String
        let primaryColor: String
        let lineColor: String
        let tertiaryColor: String
    }

    private static func buildHTMLTemplate(escaped: String, vars: MermaidThemeVars) -> String {
        // F7: relative <script src="mermaid.min.js"> resolves against the
        // bundle resource directory passed as `baseURL` in updateNSView.
        // No SRI tag needed because the script is loaded over file:// from
        // bundled resources rather than from a CDN.
        """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <script src="mermaid.min.js"></script>
        <style>
            body { margin: 0; padding: 8px; background: transparent; font-family: -apple-system, BlinkMacSystemFont, sans-serif; color: \(vars.textColor); }
            #mermaid-container { display: inline-block; }
            .mermaid { font-size: 12px; }
        </style>
        </head>
        <body>
        <div id="mermaid-container">
            <pre class="mermaid">\(escaped)</pre>
        </div>
        <script>
            mermaid.initialize({ startOnLoad: true, theme: '\(vars.theme)', themeVariables: { primaryColor: '\(vars.primaryColor)', primaryTextColor: '\(vars.textColor)', lineColor: '\(vars.lineColor)', secondaryColor: '\(vars.bgColor)', tertiaryColor: '\(vars.tertiaryColor)' } });
            const observer = new MutationObserver(function() { const container = document.getElementById('mermaid-container'); const svg = container.querySelector('svg'); if (svg) { const h = container.offsetHeight; const svgMarkup = svg.outerHTML; try { window.webkit.messageHandlers.mermaidCallback.postMessage({ height: h, svg: svgMarkup }); } catch(e) {} observer.disconnect(); } });
            observer.observe(document.getElementById('mermaid-container'), { childList: true, subtree: true });
        </script>
        </body>
        </html>
        """
    }
}

//
//  MarkdownPreviewView.swift
//  burin
//
//  WYSIWYG-style rendered markdown preview using WKWebView.
//  Sits next to the raw source editor in a split pane.
//  Pure Swift markdown parser — no external dependencies.
//

import SwiftUI
import AppKit
import WebKit
import Combine

// MARK: - MarkdownParser

/// A self-contained markdown-to-HTML converter in pure Swift.
/// Handles common markdown constructs without any external dependencies.
struct MarkdownParser {

    /// Convert a full markdown string to an HTML fragment.
    static func parse(_ markdown: String) -> String {
        let escaped = escapeHTML(markdown)
        let lines = escaped.components(separatedBy: "\n")
        var html: [String] = []
        var i = 0

        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { i += 1; continue }
            if let result = tryBlockParsers(lines: lines, index: &i, trimmed: trimmed) {
                html.append(result)
            } else {
                html.append(parseParagraph(lines: lines, index: &i))
            }
        }

        return html.joined(separator: "\n")
    }

    private static func tryBlockParsers(lines: [String], index i: inout Int, trimmed: String) -> String? {
        if let r = parseCodeBlock(lines: lines, index: &i, trimmed: trimmed) { return r }
        if let r = parseHorizontalRule(trimmed: trimmed, index: &i) { return r }
        if let r = parseHeading(trimmed: trimmed, index: &i) { return r }
        if let r = parseBlockquote(lines: lines, index: &i, trimmed: trimmed) { return r }
        if let r = parseTable(lines: lines, index: &i, trimmed: trimmed) { return r }
        if let r = parseUnorderedList(lines: lines, index: &i, trimmed: trimmed) { return r }
        if let r = parseOrderedList(lines: lines, index: &i, trimmed: trimmed) { return r }
        return nil
    }

    private static func parseParagraph(lines: [String], index i: inout Int) -> String {
        var paraLines: [String] = []
        while i < lines.count {
            let pt = lines[i].trimmingCharacters(in: .whitespaces)
            if isBlockStart(pt) { break }
            paraLines.append(pt)
            i += 1
        }
        if paraLines.isEmpty { return "" }
        return "<p>\(inlineMarkdown(paraLines.joined(separator: " ")))</p>"
    }

    private static func isBlockStart(_ pt: String) -> Bool {
        pt.isEmpty || pt.hasPrefix("#") || pt.hasPrefix("```")
            || pt.hasPrefix("- ") || pt.hasPrefix("* ") || pt.hasPrefix("&gt;")
            || (pt.allSatisfy({ $0 == "-" || $0 == " " }) && pt.filter({ $0 == "-" }).count >= 3)
            || pt.range(of: #"^\d+\.\s"#, options: .regularExpression) != nil
    }

    // MARK: - Block parsers

    private static func parseCodeBlock(lines: [String], index i: inout Int, trimmed: String) -> String? {
        guard trimmed.hasPrefix("```") else { return nil }
        let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        let langAttr = lang.isEmpty ? "" : " class=\"language-\(lang)\""
        var codeLines: [String] = []
        i += 1
        while i < lines.count {
            if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") { i += 1; break }
            codeLines.append(lines[i]); i += 1
        }
        return "<pre><code\(langAttr)>\(codeLines.joined(separator: "\n"))</code></pre>"
    }

    private static func parseHorizontalRule(trimmed: String, index i: inout Int) -> String? {
        guard trimmed.allSatisfy({ $0 == "-" || $0 == " " }),
              trimmed.filter({ $0 == "-" }).count >= 3 else { return nil }
        i += 1
        return "<hr>"
    }

    private static func parseHeading(trimmed: String, index i: inout Int) -> String? {
        guard trimmed.hasPrefix("#") else { return nil }
        let level = min(trimmed.prefix(while: { $0 == "#" }).count, 6)
        let text = String(trimmed.dropFirst(level)).trimmingCharacters(in: .whitespaces)
        i += 1
        return "<h\(level)>\(inlineMarkdown(text))</h\(level)>"
    }

    private static func parseBlockquote(lines: [String], index i: inout Int, trimmed: String) -> String? {
        guard trimmed.hasPrefix("&gt;") || trimmed.hasPrefix("> ") else { return nil }
        var quoteLines: [String] = []
        while i < lines.count {
            let ql = lines[i].trimmingCharacters(in: .whitespaces)
            if ql.hasPrefix("&gt;") {
                quoteLines.append(String(ql.dropFirst(4)).trimmingCharacters(in: .whitespaces))
            } else { break }
            i += 1
        }
        let inner = quoteLines.map { inlineMarkdown($0) }.joined(separator: "<br>")
        return "<blockquote>\(inner)</blockquote>"
    }

    private static func parseTable(lines: [String], index i: inout Int, trimmed: String) -> String? {
        guard trimmed.contains("|"), (i + 1) < lines.count else { return nil }
        let nextTrimmed = lines[i + 1].trimmingCharacters(in: .whitespaces)
        guard nextTrimmed.contains("---"), nextTrimmed.contains("|") else { return nil }
        let headerCells = parseTableRow(trimmed)
        i += 2
        var bodyRows: [[String]] = []
        while i < lines.count {
            let rowLine = lines[i].trimmingCharacters(in: .whitespaces)
            guard rowLine.contains("|"), !rowLine.isEmpty else { break }
            bodyRows.append(parseTableRow(rowLine)); i += 1
        }
        var table = "<table><thead><tr>"
        table += headerCells.map { "<th>\(inlineMarkdown($0))</th>" }.joined()
        table += "</tr></thead><tbody>"
        for row in bodyRows {
            table += "<tr>" + row.map { "<td>\(inlineMarkdown($0))</td>" }.joined() + "</tr>"
        }
        table += "</tbody></table>"
        return table
    }

    private static func parseUnorderedList(lines: [String], index i: inout Int, trimmed: String) -> String? {
        guard trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") else { return nil }
        var items: [String] = []
        while i < lines.count {
            let il = lines[i].trimmingCharacters(in: .whitespaces)
            if il.hasPrefix("- ") {
                items.append(String(il.dropFirst(2)))
            } else if il.hasPrefix("* ") {
                items.append(String(il.dropFirst(2)))
            } else if il.isEmpty {
                break
            } else {
                if !items.isEmpty { items[items.count - 1] += " " + il }
                i += 1; continue
            }
            i += 1
        }
        return "<ul>\(items.map { "<li>\(inlineMarkdown($0))</li>" }.joined())</ul>"
    }

    private static func parseOrderedList(lines: [String], index i: inout Int, trimmed: String) -> String? {
        guard trimmed.range(of: #"^\d+\.\s"#, options: .regularExpression) != nil else { return nil }
        var items: [String] = []
        while i < lines.count {
            let il = lines[i].trimmingCharacters(in: .whitespaces)
            if let range = il.range(of: #"^\d+\.\s"#, options: .regularExpression) {
                items.append(String(il[range.upperBound...]))
            } else if il.isEmpty {
                break
            } else {
                if !items.isEmpty { items[items.count - 1] += " " + il }
                i += 1; continue
            }
            i += 1
        }
        return "<ol>\(items.map { "<li>\(inlineMarkdown($0))</li>" }.joined())</ol>"
    }

    // MARK: - Inline markdown

    /// Process inline markdown elements: bold, italic, code, links, images.
    static func inlineMarkdown(_ text: String) -> String {
        var result = text

        // Images: ![alt](url)
        // F6: render via a closure so we can reject javascript:/data:/vbscript:
        // src= values from agent-generated or untrusted markdown.
        result = MarkdownPreviewView.replaceRegex(
            in: result,
            pattern: #"!\[([^\]]*)\]\(([^)]+)\)"#
        ) { match in
            let alt = match.captureGroup(at: 1) ?? ""
            let rawHref = match.captureGroup(at: 2) ?? ""
            guard let safeHref = MarkdownPreviewView.sanitizedHref(rawHref) else {
                // Drop the image entirely; leave the alt text so the
                // user still sees a hint of what was there.
                return alt.isEmpty ? "" : alt
            }
            return "<img src=\"\(safeHref)\" alt=\"\(alt)\" style=\"max-width:100%;\">"
        }

        // Links: [text](url)
        // F6: same sanitization for href values. javascript: links in
        // markdown previewed inside the IDE process would execute in the
        // WKWebView without an app sandbox (see F1) — drop them.
        result = MarkdownPreviewView.replaceRegex(
            in: result,
            pattern: #"\[([^\]]+)\]\(([^)]+)\)"#
        ) { match in
            let textLabel = match.captureGroup(at: 1) ?? ""
            let rawHref = match.captureGroup(at: 2) ?? ""
            guard let safeHref = MarkdownPreviewView.sanitizedHref(rawHref) else {
                // Drop the link wrapper but keep the visible text so the
                // user can still read what the author wrote.
                return textLabel
            }
            return "<a href=\"\(safeHref)\">\(textLabel)</a>"
        }

        // Bold: **text**
        result = result.replacingOccurrences(
            of: #"\*\*(.+?)\*\*"#,
            with: "<strong>$1</strong>",
            options: .regularExpression
        )

        // Italic: *text*
        result = result.replacingOccurrences(
            of: #"\*(.+?)\*"#,
            with: "<em>$1</em>",
            options: .regularExpression
        )

        // Inline code: `code`
        result = result.replacingOccurrences(
            of: #"`([^`]+)`"#,
            with: "<code class=\"inline\">$1</code>",
            options: .regularExpression
        )

        return result
    }

    // MARK: - Helpers

    static func escapeHTML(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "&", with: "&amp;")
        s = s.replacingOccurrences(of: "<", with: "&lt;")
        s = s.replacingOccurrences(of: ">", with: "&gt;")
        s = s.replacingOccurrences(of: "\"", with: "&quot;")
        return s
    }

    private static func parseTableRow(_ line: String) -> [String] {
        let stripped = line.trimmingCharacters(in: .whitespaces)
        let inner: String
        if stripped.hasPrefix("|") && stripped.hasSuffix("|") {
            inner = String(stripped.dropFirst().dropLast())
        } else if stripped.hasPrefix("|") {
            inner = String(stripped.dropFirst())
        } else if stripped.hasSuffix("|") {
            inner = String(stripped.dropLast())
        } else {
            inner = stripped
        }
        return inner.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }
}

// MARK: - MarkdownPreviewView

/// NSViewRepresentable wrapping WKWebView for rendered markdown display.
struct MarkdownPreviewView: NSViewRepresentable {
    let content: String
    let themeColors: ThemeColors

    // MARK: - CSS Generation

    /// Generate a full CSS stylesheet from the current theme colors.
    static func cssStylesheet(colors: ThemeColors, isDark: Bool) -> String {
        let vars = CSSVars(colors: colors, isDark: isDark)
        return baseCSS(vars) + typographyCSS(vars) + codeCSS(vars) + blockCSS(vars) + tableCSS(vars) + syntaxCSS(vars)
    }

    private struct CSSVars {
        let bg, fg, lineNum, border, panelBg, codeBg, accent, kw, str, comment: String
        init(colors: ThemeColors, isDark: Bool) {
            bg = colorToCSS(colors.editorBackground)
            fg = colorToCSS(colors.editorForeground)
            lineNum = colorToCSS(colors.editorLineNumber)
            border = colorToCSS(colors.panelBorder)
            panelBg = colorToCSS(colors.panelBackground)
            codeBg = isDark ? "rgba(255,255,255,0.06)" : "rgba(0,0,0,0.05)"
            accent = "#9B59B6"
            kw = colorToCSS(colors.syntaxKeyword)
            str = colorToCSS(colors.syntaxString)
            comment = colorToCSS(colors.syntaxComment)
        }
    }

    private static func baseCSS(_ v: CSSVars) -> String {
        """
        * { box-sizing: border-box; }
        html, body { margin: 0; padding: 0; background: \(v.bg); color: \(v.fg);
            font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", Helvetica, Arial, sans-serif;
            font-size: 14px; line-height: 1.65; -webkit-font-smoothing: antialiased; }
        body { padding: 24px 28px 48px; }
        """
    }

    private static func typographyCSS(_ v: CSSVars) -> String {
        """
        h1, h2, h3, h4, h5, h6 { margin-top: 1.4em; margin-bottom: 0.6em; font-weight: 600; line-height: 1.25; }
        h1 { font-size: 2em; border-bottom: 1px solid \(v.border); padding-bottom: 0.3em; }
        h2 { font-size: 1.5em; border-bottom: 1px solid \(v.border); padding-bottom: 0.25em; }
        h3 { font-size: 1.25em; } h4 { font-size: 1em; } h5 { font-size: 0.875em; }
        h6 { font-size: 0.85em; color: \(v.lineNum); }
        p { margin: 0.8em 0; }
        a { color: \(v.accent); text-decoration: none; } a:hover { text-decoration: underline; }
        strong { font-weight: 600; } em { font-style: italic; }
        """
    }

    private static func codeCSS(_ v: CSSVars) -> String {
        """
        code.inline { background: \(v.codeBg); padding: 0.15em 0.4em; border-radius: 4px;
            font-family: "SF Mono", Menlo, Consolas, "Liberation Mono", monospace; font-size: 0.9em; }
        pre { background: \(v.panelBg); border: 1px solid \(v.border); border-radius: 6px;
            padding: 14px 16px; overflow-x: auto; margin: 1em 0; }
        pre code { font-family: "SF Mono", Menlo, Consolas, "Liberation Mono", monospace;
            font-size: 0.88em; background: none; padding: 0; }
        """
    }

    private static func blockCSS(_ v: CSSVars) -> String {
        """
        blockquote { margin: 1em 0; padding: 0.5em 1em; border-left: 4px solid \(v.accent);
            background: \(v.codeBg); color: \(v.lineNum); }
        blockquote p { margin: 0.3em 0; }
        ul, ol { padding-left: 1.8em; margin: 0.8em 0; } li { margin: 0.25em 0; }
        hr { border: none; border-top: 1px solid \(v.border); margin: 1.5em 0; }
        img { max-width: 100%; border-radius: 4px; margin: 0.5em 0; }
        """
    }

    private static func tableCSS(_ v: CSSVars) -> String {
        """
        table { border-collapse: collapse; width: 100%; margin: 1em 0; }
        th, td { border: 1px solid \(v.border); padding: 8px 12px; text-align: left; }
        th { background: \(v.panelBg); font-weight: 600; }
        """
    }

    private static func syntaxCSS(_ v: CSSVars) -> String {
        ".syntax-keyword { color: \(v.kw); } .syntax-string { color: \(v.str); } .syntax-comment { color: \(v.comment); }"
    }

    // MARK: - NSViewRepresentable

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // F6: leave WKWebView's Web Inspector hook OFF in release builds.
        // The markdown preview consumes agent-generated content and the
        // app currently runs without the macOS sandbox (F1), so exposing
        // developer-extras to a release artifact widens the attack
        // surface. Local development keeps it on for debugging.
        #if DEBUG
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        #else
        config.preferences.setValue(false, forKey: "developerExtrasEnabled")
        #endif

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.webView = webView
        context.coordinator.scheduleUpdate(content: content, colors: themeColors)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.scheduleUpdate(content: content, colors: themeColors)
    }

    // MARK: - Coordinator (debounce)

    @MainActor
    class Coordinator {
        weak var webView: WKWebView?
        private var debounceTimer: AnyCancellable?
        private let updateSubject = PassthroughSubject<(String, ThemeColors), Never>()
        private var lastRenderedHTML: String = ""

        init() {
            debounceTimer = updateSubject
                .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
                .sink { [weak self] content, colors in
                    // `debounce(scheduler: RunLoop.main)` delivers on the main
                    // run loop, so this assumeIsolated hop is a synchronous
                    // assertion that lets us touch the main-actor Coordinator.
                    MainActor.assumeIsolated {
                        self?.render(content: content, colors: colors)
                    }
                }
        }

        func scheduleUpdate(content: String, colors: ThemeColors) {
            updateSubject.send((content, colors))
        }

        private func render(content: String, colors: ThemeColors) {
            let isDark = isDarkTheme(colors)
            let css = MarkdownPreviewView.cssStylesheet(colors: colors, isDark: isDark)
            let body = MarkdownParser.parse(content)
            let fullHTML = """
            <!DOCTYPE html>
            <html>
            <head><meta charset="utf-8"><style>\(css)</style></head>
            <body>\(body)</body>
            </html>
            """

            guard fullHTML != lastRenderedHTML else { return }
            lastRenderedHTML = fullHTML
            webView?.loadHTMLString(fullHTML, baseURL: nil)
        }

        private func isDarkTheme(_ colors: ThemeColors) -> Bool {
            // Heuristic: if the editor background is dark, we're in dark mode.
            // Extract brightness from the background color.
            guard let components = colors.editorBackground.cgColor?.components,
                  components.count >= 3 else {
                return true
            }
            let brightness = 0.299 * components[0] + 0.587 * components[1] + 0.114 * components[2]
            return brightness < 0.5
        }
    }

    // MARK: - URL sanitization (F6)

    /// Allowlist URL schemes for href values surfaced from markdown source.
    /// Returns nil for any href whose scheme isn't on the safe list (or
    /// whose scheme matches a known XSS sink such as `javascript:`,
    /// `data:`, `vbscript:`). Relative paths and fragments pass through
    /// because they cannot escape the rendered document.
    nonisolated static func sanitizedHref(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Reject anything with an embedded NUL / newline / control char that
        // would let an attacker craft a confusing URL.
        if trimmed.unicodeScalars.contains(where: { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
        }) {
            return nil
        }
        // Relative URL or fragment — allow through.
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("#") || trimmed.hasPrefix("?") {
            return MarkdownParser.escapeHTML(trimmed)
        }
        // No scheme present (e.g. "example.md", "./foo.png") — allow
        // through as a relative reference.
        guard let colonIndex = trimmed.firstIndex(of: ":") else {
            return MarkdownParser.escapeHTML(trimmed)
        }
        // A bare ":" after path-like characters (no scheme prefix made of
        // alphanumerics + .+-) is treated as relative as well.
        let possibleScheme = String(trimmed[..<colonIndex]).lowercased()
        let schemeChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789+.-")
        let isPlausibleScheme = !possibleScheme.isEmpty
            && possibleScheme.unicodeScalars.allSatisfy { schemeChars.contains($0) }
        if !isPlausibleScheme {
            return MarkdownParser.escapeHTML(trimmed)
        }
        let allowedSchemes: Set<String> = ["http", "https", "mailto", "file"]
        if allowedSchemes.contains(possibleScheme) {
            return MarkdownParser.escapeHTML(trimmed)
        }
        // Everything else (javascript:, data:, vbscript:, ftp:, telnet:,
        // etc.) is rejected.
        return nil
    }

    /// NSRegularExpression-based replace that gives the closure access to
    /// capture groups. Used to swap `replacingOccurrences(of:options:.regularExpression)`
    /// when we need per-match logic (e.g. sanitizing one capture group).
    nonisolated static func replaceRegex(
        in text: String,
        pattern: String,
        transform: (MarkdownPreviewRegexMatch) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else { return text }

        var output = ""
        var cursor = 0
        for match in matches {
            let matchRange = match.range
            if matchRange.location > cursor {
                output.append(
                    nsText.substring(with: NSRange(location: cursor, length: matchRange.location - cursor))
                )
            }
            let wrapper = MarkdownPreviewRegexMatch(result: match, text: nsText)
            output.append(transform(wrapper))
            cursor = matchRange.location + matchRange.length
        }
        if cursor < nsText.length {
            output.append(nsText.substring(from: cursor))
        }
        return output
    }

    // MARK: - Color helpers

    nonisolated private static func colorToCSS(_ color: Color) -> String {
        let components = color.cgColor?.components ?? [0.5, 0.5, 0.5, 1]
        let r = Int((!components.isEmpty ? components[0] : 0.5) * 255)
        let g = Int((components.count > 1 ? components[1] : 0.5) * 255)
        let b = Int((components.count > 2 ? components[2] : 0.5) * 255)
        return "rgb(\(r),\(g),\(b))"
    }
}

/// Lightweight wrapper that lets `MarkdownPreviewView.replaceRegex` pass
/// capture groups to the transform closure without forcing each call site
/// to deal with NSTextCheckingResult / NSString ranges directly.
struct MarkdownPreviewRegexMatch {
    let result: NSTextCheckingResult
    let text: NSString

    func captureGroup(at index: Int) -> String? {
        guard index >= 0, index < result.numberOfRanges else { return nil }
        let range = result.range(at: index)
        guard range.location != NSNotFound else { return nil }
        return text.substring(with: range)
    }
}

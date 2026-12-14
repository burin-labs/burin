//
//  NoticeLinkText.swift
//  BurinApp
//
//  System notices are plain text, but some carry a way out: an address to
//  email or a page to read. This makes those
//  links clickable without reading the rest of the notice as Markdown, so a
//  file name with underscores or asterisks still reads as written.
//

import Foundation

enum NoticeLinkText {
    /// Only links a person can safely follow from a notice: a web page over
    /// TLS or an email draft. Anything else stays plain text.
    static let allowedSchemes: Set<String> = ["https", "mailto"]

    /// `[label](url)` with an allowed scheme. Other schemes are left literal.
    private static let labeledLink = try? NSRegularExpression(
        pattern: #"\[([^\]\n]+)\]\(((?:https|mailto):[^)\s]+)\)"#,
        options: [.caseInsensitive]
    )

    static func attributed(_ text: String) -> AttributedString {
        var result = AttributedString()
        var plainStart = text.startIndex
        let whole = NSRange(text.startIndex..., in: text)
        for match in labeledLink?.matches(in: text, range: whole) ?? [] {
            guard let range = Range(match.range, in: text),
                  let labelRange = Range(match.range(at: 1), in: text),
                  let urlRange = Range(match.range(at: 2), in: text),
                  let url = safeURL(String(text[urlRange])) else { continue }
            result += linkingBareURLs(in: String(text[plainStart..<range.lowerBound]))
            var label = AttributedString(String(text[labelRange]))
            label.link = url
            result += label
            plainStart = range.upperBound
        }
        result += linkingBareURLs(in: String(text[plainStart...]))
        return result
    }

    static func safeURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              allowedSchemes.contains(scheme) else { return nil }
        if scheme == "https", url.host?.isEmpty != false { return nil }
        return url
    }

    private static func linkingBareURLs(in text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return result
        }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let detected = match.url,
                  let url = safeURL(detected.absoluteString),
                  let range = Range(match.range, in: text) else { continue }
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let length = text.distance(from: range.lowerBound, to: range.upperBound)
            let start = result.index(result.startIndex, offsetByCharacters: lower)
            let end = result.index(start, offsetByCharacters: length)
            result[start..<end].link = url
        }
        return result
    }
}

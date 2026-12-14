import Foundation

/// The one owner of inline metadata in Swift text surfaces.
///
/// Running metadata such as `1,740 in, 130 out, 1 tool call` is joined with a
/// comma, never a glyph. Every IDE call site joins its parts here so the style
/// cannot drift. The rule lives in `docs/design/separators.md`; the
/// `check:separators` lint fails a new middle dot in UI source.
public enum MetadataLine {
    /// Join non-empty parts with `", "`. Nil, empty and whitespace-only parts
    /// are skipped so an absent field never leaves a dangling separator.
    public static func join<S: Sequence>(_ parts: S) -> String where S.Element == String? {
        parts.compactMap { $0 }.metadataJoined()
    }

    /// `1 tool call`, `2 tool calls`: the noun agrees with the count.
    public static func count(_ value: Int, _ singular: String, plural: String? = nil) -> String {
        "\(value) \(value == 1 ? singular : (plural ?? singular + "s"))"
    }
}

extension Sequence where Element == String {
    /// Join non-empty elements with `", "`; see ``MetadataLine``.
    public func metadataJoined() -> String {
        filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: ", ")
    }
}

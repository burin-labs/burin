import Foundation

extension Sequence where Element == String {
    /// Join non-empty elements with `", "`; the one owner of inline metadata in
    /// Swift text surfaces.
    ///
    /// Running metadata such as `1,740 in, 130 out, 1 tool call` is joined with a
    /// comma, never a glyph. Every IDE call site joins its parts here so the style
    /// cannot drift. The rule lives in `docs/design/separators.md`; the
    /// `check:separators` lint fails a new middle dot in UI source.
    public func metadataJoined() -> String {
        filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: ", ")
    }
}

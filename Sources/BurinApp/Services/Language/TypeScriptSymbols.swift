import Foundation
import LSPClient

extension [LSPDocumentSymbol] {
    /// The TypeScript server reports `type Name = …` as a variable. This gives
    /// it the kind other servers use for a type alias.
    func namingTypeAliases(in text: String) -> [LSPDocumentSymbol] {
        naming(text.components(separatedBy: "\n"))
    }

    private func naming(_ lines: [String]) -> [LSPDocumentSymbol] {
        map { symbol in
            let name = symbol.selectionRange.start
            let before = lines.indices.contains(name.line) ? String(lines[name.line].utf16.prefix(name.character)) ?? "" : ""
            let isAlias = symbol.kind == 13 && before.range(of: #"(^|[\s;{])type\s+$"#, options: .regularExpression) != nil
            return LSPDocumentSymbol(
                name: symbol.name, detail: symbol.detail, kind: isAlias ? 26 : symbol.kind,
                range: symbol.range, selectionRange: symbol.selectionRange, children: symbol.children.naming(lines)
            )
        }
    }
}

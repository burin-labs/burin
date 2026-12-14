//
//  ChatContentBlockParser.swift
//  burin
//
//  Pure parsing models for rich chat content rendering.
//

import Foundation

enum ChatBlockType: Equatable {
    case text
    case codeBlock(language: String?)
    case mermaidDiagram
    case image(data: Data)
    case table
    case section(title: String)

    static func == (lhs: ChatBlockType, rhs: ChatBlockType) -> Bool {
        switch (lhs, rhs) {
        case (.text, .text): return true
        case (.codeBlock(let a), .codeBlock(let b)): return a == b
        case (.mermaidDiagram, .mermaidDiagram): return true
        case (.image(let a), .image(let b)): return a == b
        case (.table, .table): return true
        case (.section(let a), .section(let b)): return a == b
        default: return false
        }
    }
}

protocol ChatContentBlock {
    var blockType: ChatBlockType { get }
    var rawContent: String { get }
}

struct TextBlock: ChatContentBlock {
    let blockType: ChatBlockType = .text
    let rawContent: String
}

struct CodeContentBlock: ChatContentBlock {
    let blockType: ChatBlockType
    let rawContent: String
    let language: String?

    init(language: String?, code: String) {
        self.language = language
        self.rawContent = code
        self.blockType = .codeBlock(language: language)
    }
}

struct MermaidBlock: ChatContentBlock {
    let blockType: ChatBlockType = .mermaidDiagram
    let rawContent: String
}

struct ImageBlock: ChatContentBlock {
    let blockType: ChatBlockType
    let rawContent: String
    let imageData: Data

    init(data: Data) {
        self.imageData = data
        self.rawContent = "<image: \(data.count) bytes>"
        self.blockType = .image(data: data)
    }
}

struct TableBlock: ChatContentBlock {
    let blockType: ChatBlockType = .table
    let rawContent: String
    let headers: [String]
    let rows: [[String]]
}

struct SectionBlock: ChatContentBlock {
    let blockType: ChatBlockType
    let rawContent: String
    let title: String
    let children: [any ChatContentBlock]

    init(title: String, children: [any ChatContentBlock]) {
        self.title = title
        self.children = children
        self.rawContent = title
        self.blockType = .section(title: title)
    }
}

struct ChatContentBlockParser {
    private static func stripThinkTags(_ text: String) -> String {
        var result = ""
        var remaining = text
        while let start = remaining.range(of: "<think>") {
            result += remaining[remaining.startIndex..<start.lowerBound]
            remaining = String(remaining[start.upperBound...])
            if let end = remaining.range(of: "</think>") {
                remaining = String(remaining[end.upperBound...])
            } else {
                remaining = ""
            }
        }
        result += remaining
        return result
    }

    static func parse(_ text: String) -> [any ChatContentBlock] {
        var blocks: [any ChatContentBlock] = []
        var remaining = stripThinkTags(text)

        while !remaining.isEmpty {
            guard let openRange = remaining.range(of: "```") else {
                blocks.append(contentsOf: extractTablesFromText(remaining))
                break
            }

            let before = String(remaining[remaining.startIndex..<openRange.lowerBound])
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(contentsOf: extractTablesFromText(before))
            }

            remaining = String(remaining[openRange.upperBound...])

            var language = ""
            if let newlineIdx = remaining.firstIndex(of: "\n") {
                language = String(remaining[..<newlineIdx]).trimmingCharacters(in: .whitespaces)
                remaining = String(remaining[remaining.index(after: newlineIdx)...])
            }

            if let closeRange = remaining.range(of: "```") {
                let code = String(remaining[..<closeRange.lowerBound])
                remaining = String(remaining[closeRange.upperBound...])

                if language.lowercased() == "mermaid" {
                    blocks.append(MermaidBlock(rawContent: code.trimmingCharacters(in: .whitespacesAndNewlines)))
                } else {
                    blocks.append(CodeContentBlock(language: language.isEmpty ? nil : language, code: code))
                }
            } else {
                blocks.append(CodeContentBlock(language: language.isEmpty ? nil : language, code: remaining))
                remaining = ""
            }
        }

        return groupSections(blocks)
    }

    private static func groupSections(_ blocks: [any ChatContentBlock]) -> [any ChatContentBlock] {
        var headerCount = 0
        for block in blocks where block.blockType == .text {
            headerCount += block.rawContent.components(separatedBy: "\n").filter { $0.hasPrefix("## ") }.count
        }
        guard headerCount >= 2 else { return blocks }

        var result: [any ChatContentBlock] = []
        var currentTitle: String?
        var currentChildren: [any ChatContentBlock] = []

        func flushSection() {
            if let title = currentTitle {
                result.append(SectionBlock(title: title, children: currentChildren))
                currentChildren = []
                currentTitle = nil
            }
        }

        for block in blocks {
            if block.blockType == .text {
                let lines = block.rawContent.components(separatedBy: "\n")
                var textBuffer: [String] = []

                func flushTextBuffer() {
                    let joined = textBuffer.joined(separator: "\n")
                    if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let textBlock = TextBlock(rawContent: joined)
                        if currentTitle != nil {
                            currentChildren.append(textBlock)
                        } else {
                            result.append(textBlock)
                        }
                    }
                    textBuffer = []
                }

                for line in lines {
                    if line.hasPrefix("## ") {
                        flushTextBuffer()
                        flushSection()
                        currentTitle = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    } else {
                        textBuffer.append(line)
                    }
                }
                flushTextBuffer()
            } else if currentTitle != nil {
                currentChildren.append(block)
            } else {
                result.append(block)
            }
        }

        flushSection()
        return result
    }

    private static func extractTablesFromText(_ text: String) -> [any ChatContentBlock] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [any ChatContentBlock] = []
        var textBuffer: [String] = []
        var tableLines: [String] = []
        var inTable = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if inTable {
                if isTableRow(trimmed) {
                    tableLines.append(trimmed)
                } else {
                    if let table = parseTable(tableLines) {
                        blocks.append(table)
                    } else {
                        textBuffer.append(contentsOf: tableLines)
                    }
                    tableLines = []
                    inTable = false
                    textBuffer.append(line)
                }
            } else if isTableRow(trimmed) {
                tableLines.append(trimmed)
                inTable = true
                let joined = textBuffer.joined(separator: "\n")
                if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(TextBlock(rawContent: joined))
                }
                textBuffer = []
            } else {
                textBuffer.append(line)
            }
        }

        if inTable && !tableLines.isEmpty {
            if let table = parseTable(tableLines) {
                blocks.append(table)
            } else {
                textBuffer.append(contentsOf: tableLines)
            }
        }

        let joined = textBuffer.joined(separator: "\n")
        if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(TextBlock(rawContent: joined))
        }

        return blocks
    }

    private static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("|") && trimmed.hasSuffix("|") && trimmed.count > 1
    }

    private static func parseTable(_ lines: [String]) -> TableBlock? {
        guard lines.count >= 2 else { return nil }

        let separatorCells = parseCells(lines[1].trimmingCharacters(in: .whitespaces))
        let isSeparator = separatorCells.allSatisfy { cell in
            let stripped = cell.trimmingCharacters(in: .whitespaces)
            return stripped.allSatisfy { $0 == "-" || $0 == ":" } && !stripped.isEmpty
        }
        guard isSeparator else { return nil }

        let headers = parseCells(lines[0])
        let rows = lines.dropFirst(2).map(parseCells(_:))
        return TableBlock(rawContent: lines.joined(separator: "\n"), headers: headers, rows: rows)
    }

    private static func parseCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed = String(trimmed.dropFirst()) }
        if trimmed.hasSuffix("|") { trimmed = String(trimmed.dropLast()) }
        return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

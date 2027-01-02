//
//  LineNumberRulerView+Blame.swift
//  burin
//

import AppKit

// MARK: - GutterView Blame & Updates

extension GutterView {

    func updateColors(lineNumber: NSColor, currentLine: NSColor) {
        self.lineNumberColor = lineNumber
        self.currentLineColor = currentLine
        needsDisplay = true
    }

    func updateDiagnostics(_ marks: [DiagnosticGutterMark]) {
        diagnosticMarks = Dictionary(uniqueKeysWithValues: marks.map { ($0.id, $0) })
        needsDisplay = true
    }

    func updateGitStatus(_ info: GitGutterInfo) {
        gitLineStatus = info.lineStatus
        needsDisplay = true
    }

    func updateFoldRanges(_ ranges: [FoldRange], folded: Set<Int>) {
        foldableLines = Set(ranges.map(\.startLine))
        foldedLines = folded
        needsDisplay = true
    }

    func updateBreakpoints(_ lines: Set<Int>, verified: Set<Int>) {
        breakpointLines = lines
        verifiedBreakpoints = verified
        needsDisplay = true
    }

    func updateExecutionLine(_ line: Int?) {
        currentExecutionLine = line
        needsDisplay = true
    }

    func computeBlameGroups() {
        blameGroupFirstLines.removeAll()
        guard !blameLines.isEmpty else { return }

        let sortedLines = blameLines.keys.sorted()
        guard let first = sortedLines.first else { return }

        blameGroupFirstLines.insert(first)
        for i in 1..<sortedLines.count {
            let currentLine = sortedLines[i]
            let prevLine = sortedLines[i - 1]
            let currentHash = blameLines[currentLine]?.commitHash
            let prevHash = blameLines[prevLine]?.commitHash
            if currentHash != prevHash || currentLine != prevLine + 1 {
                blameGroupFirstLines.insert(currentLine)
            }
        }
    }

    private func age(of blame: BlameLine) -> String {
        if blameAges.madeAt.timeIntervalSinceNow < -60 { blameAges = (.now, [:]) }
        if let label = blameAges.labels[blame.commitHash] { return label }
        let label = blame.date.timeAgo()
        blameAges.labels[blame.commitHash] = label
        return label
    }

    func drawBlameAnnotation(lineNumber: Int, at y: CGFloat, lineHeight: CGFloat) {
        guard let blame = blameLines[lineNumber] else { return }

        if blameGroupFirstLines.isEmpty && !blameLines.isEmpty {
            computeBlameGroups()
        }

        guard blameGroupFirstLines.contains(lineNumber) else { return }

        let blameX = baseGutterWidth + 6 * zoom
        let blameFont = NSFont.monospacedSystemFont(ofSize: 9 * zoom, weight: .regular)
        let blameColor = NSColor.secondaryLabelColor.withAlphaComponent(0.55)

        let displayText = "\(blame.truncatedAuthor())  \(age(of: blame))"
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: blameFont,
            .foregroundColor: blameColor,
            .paragraphStyle: paragraph
        ]

        let attrStr = NSAttributedString(string: displayText, attributes: attrs)
        let size = attrStr.size()
        let textY = y + (lineHeight - size.height) / 2
        attrStr.draw(in: NSRect(x: blameX, y: textY, width: gutterWidth - 6 * zoom - blameX, height: size.height))
    }
}

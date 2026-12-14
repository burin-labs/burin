//
//  FlowSliceAtomCard.swift
//  burin
//
//  Inline diff card for a single FlowAtom in a slice timeline. Surfaces
//  provenance (persona avatar + principal) with a hover card that exposes
//  tool-call and transcript pointers.
//

import SwiftUI
import AppKit
import CollaborationEngine

struct FlowSliceAtomCard: View {
    let atom: FlowSliceAtomEntry
    let isHovered: Bool
    let onHover: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            atomHeader
            if !atom.hunks.isEmpty {
                Divider()
                hunksView
            }
        }
        .background(BurinColors.surfaceTint)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(BurinColors.borderSubtle, lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var atomHeader: some View {
        HStack(alignment: .top, spacing: BurinSpacing.xsm) {
            personaAvatar
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: BurinSpacing.xs) {
                    Text(atom.persona)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Text(atom.principal)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(atom.displayPath)
                        .font(.burin(BurinFontSize.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let summary = atom.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                }
                if isHovered {
                    hoverCardContent
                        .transition(.opacity)
                }
            }
        }
        .padding(BurinSpacing.xsm)
        .onHover { hovered in onHover(hovered) }
        .contextMenu {
            Button(L10n.FlowSliceReview.copyAtomId) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(atom.atomId, forType: .string)
            }
        }
    }

    private var personaAvatar: some View {
        FlowPersonaAvatar(persona: atom.persona, principal: atom.principal)
    }

    @ViewBuilder
    private var hoverCardContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let toolCall = atom.toolCallId {
                Label(toolCall, systemImage: "wrench.and.screwdriver")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let transcript = atom.transcriptRef {
                Label(transcript, systemImage: "text.alignleft")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let trace = atom.traceId {
                Label(trace, systemImage: "scope")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let timestamp = atom.timestamp {
                Label(timestamp, systemImage: "clock")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.top, 2)
    }

    private var hunksView: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(atom.hunks.enumerated()), id: \.offset) { _, hunk in
                    hunkHeader(hunk)
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                        diffLineRow(line)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func hunkHeader(_ hunk: FlowSliceDiffHunk) -> some View {
        Text("@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@")
            .font(.system(size: BurinFontSize.caption, weight: .medium, design: .monospaced))
            .foregroundColor(BurinColors.textDimmed)
            .padding(.horizontal, BurinSpacing.xsm)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceSubtle)
    }

    private func diffLineRow(_ line: FlowSliceDiffLine) -> some View {
        let prefix: String
        let bg: Color
        let fg: Color
        switch line.kind {
        case .added:
            prefix = "+"
            bg = BurinColors.diffAdded
            fg = BurinColors.diffAddedStrong
        case .removed:
            prefix = "-"
            bg = BurinColors.diffRemoved
            fg = BurinColors.diffRemovedStrong
        case .context:
            prefix = " "
            bg = Color.clear
            fg = .primary
        }
        return HStack(spacing: 0) {
            Text(line.oldNumber.map { String($0) } ?? "")
                .font(.system(size: BurinFontSize.caption - 1, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 32, alignment: .trailing)
                .padding(.trailing, 4)
            Text(line.newNumber.map { String($0) } ?? "")
                .font(.system(size: BurinFontSize.caption - 1, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 32, alignment: .trailing)
                .padding(.trailing, 4)
            Text(prefix)
                .font(.system(size: BurinFontSize.caption, weight: .bold, design: .monospaced))
                .foregroundColor(fg)
                .frame(width: 12)
            Text(line.text)
                .font(.system(size: BurinFontSize.caption, design: .monospaced))
                .foregroundColor(fg)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .padding(.horizontal, BurinSpacing.xsm)
        .background(bg)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

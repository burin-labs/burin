//
//  GitHubPRDetailView+SubviewsExtra.swift
//  burin
//

import SwiftUI

// MARK: - PR file view

struct PRFileView: View {
    let file: GitHubPRFile
    let draftComments: [DraftReviewComment]
    let onAddComment: (Int, String) -> Void

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // File header
            HStack(spacing: 4) {
                                Button(action: { withAnimation(BurinMotion.quick) { isExpanded.toggle() } }, label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                        .frame(width: 12)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(isExpanded ? "Collapse file diff" : "Expand file diff")
                .accessibilityHint("Show or hide this file patch")

                Image(systemName: fileStatusIcon)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(fileStatusColor)

                Text(fileName)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text(fileDirectory)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)

                Spacer()

                if file.additions > 0 {
                    Text("+\(file.additions)")
                        .font(.burin(BurinFontSize.caption, weight: .bold))
                        .foregroundColor(BurinColors.diffAddedStrong)
                }
                if file.deletions > 0 {
                    Text("-\(file.deletions)")
                        .font(.burin(BurinFontSize.caption, weight: .bold))
                        .foregroundColor(BurinColors.diffRemovedStrong)
                }

                // Draft comment count
                if !draftComments.isEmpty {
                    HStack(spacing: 2) {
                        Image(systemName: "bubble.left.fill")
                            .font(.burin(BurinFontSize.micro))
                        Text("\(draftComments.count)")
                            .font(.burin(BurinFontSize.micro, weight: .bold))
                    }
                    .foregroundColor(BurinColors.accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(BurinColors.surfaceChrome)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(BurinMotion.quick) { isExpanded.toggle() }
            }

            // Patch content
            if isExpanded {
                patchView
            }
        }
        .background(Color(.controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(BurinColors.border, lineWidth: 1)
        )
    }

    private var fileName: String {
        URL(fileURLWithPath: file.filename).lastPathComponent
    }

    private var fileDirectory: String {
        let dir = (file.filename as NSString).deletingLastPathComponent
        let components = dir.components(separatedBy: "/")
        if components.count > 2 {
            return components.suffix(2).joined(separator: "/")
        }
        return dir
    }

    private var fileStatusIcon: String {
        switch file.status {
        case "added": return "plus.circle.fill"
        case "removed": return "minus.circle.fill"
        case "modified": return "pencil.circle.fill"
        case "renamed": return "arrow.right.circle.fill"
        default: return "doc.circle.fill"
        }
    }

    private var fileStatusColor: Color {
        switch file.status {
        case "added": return BurinColors.success
        case "removed": return BurinColors.danger
        case "modified": return BurinColors.warning
        case "renamed": return BurinColors.info
        default: return BurinColors.textMuted
        }
    }

    // MARK: - Patch rendering

    @ViewBuilder
    private var patchView: some View {
        if let patch = file.patch {
            let lines = parsePatchLines(patch)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lines.indices, id: \.self) { index in
                    let patchLine = lines[index]
                    HStack(spacing: 0) {
                        // Line number
                        Text(patchLine.lineNumber.map { String($0) } ?? "")
                            .font(.burin(BurinFontSize.caption, design: .monospaced))
                            .foregroundColor(.secondary.opacity(0.5))
                            .frame(width: 32, alignment: .trailing)

                        // Prefix
                        Text(patchLine.prefix)
                            .font(.burin(BurinFontSize.label, weight: .bold, design: .monospaced))
                            .foregroundColor(patchLine.prefixColor)
                            .frame(width: 12)

                        // Content
                        Text(patchLine.text)
                            .font(.burin(BurinFontSize.label, design: .monospaced))
                            .foregroundColor(patchLine.textColor)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 0)

                        // Add comment button (for non-hunk-header lines)
                        if let lineNum = patchLine.lineNumber, patchLine.type != .hunkHeader {
                            Button(action: {
                                let side = patchLine.type == .deletion ? "LEFT" : "RIGHT"
                                onAddComment(lineNum, side)
                                                        }, label: {
                                Image(systemName: "plus.bubble")
                                    .font(.burin(BurinFontSize.caption))
                                    .foregroundColor(BurinColors.accent.opacity(0.5))
                            })
                            .buttonStyle(.plain)
                            .plainButtonHover()
                            .opacity(0.3)
                            .accessibilityLabel("Add review comment")
                            .accessibilityHint("Start an inline review comment on this line")
                        }
                    }
                    .padding(.vertical, 0.5)
                    .padding(.horizontal, 2)
                    .background(patchLine.backgroundColor)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        } else {
            Text("Binary file or patch too large")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .padding(8)
        }
    }
}

// MARK: - Patch line parsing

struct PatchLine {
    enum LineType {
        case hunkHeader
        case addition
        case deletion
        case context
    }

    let type: LineType
    let text: String
    let prefix: String
    let lineNumber: Int?

    var prefixColor: Color {
        switch type {
        case .hunkHeader: return BurinColors.textDimmed
        case .addition: return BurinColors.diffAddedStrong
        case .deletion: return BurinColors.diffRemovedStrong
        case .context: return .secondary.opacity(0.3)
        }
    }

    var textColor: Color {
        switch type {
        case .hunkHeader: return BurinColors.textDimmed
        case .addition: return BurinColors.diffAddedStrong
        case .deletion: return BurinColors.diffRemovedStrong
        case .context: return .primary.opacity(0.7)
        }
    }

    var backgroundColor: Color {
        switch type {
        case .addition: return BurinColors.diffAdded
        case .deletion: return BurinColors.diffRemoved
        case .hunkHeader: return BurinColors.accentWash
        case .context: return .clear
        }
    }
}

func parsePatchLines(_ patch: String) -> [PatchLine] {
    var result: [PatchLine] = []
    var newLine = 0
    var oldLine = 0

    for rawLine in patch.components(separatedBy: "\n") {
        if rawLine.hasPrefix("@@") {
            // Parse hunk header to get starting line numbers
            // Format: @@ -old,count +new,count @@ optional context
            // Use regex to robustly extract line numbers
            if let match = rawLine.range(
                of: #"@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@"#,
                options: .regularExpression
            ) {
                let hunkText = String(rawLine[match])
                let numbers = hunkText.components(separatedBy: CharacterSet.decimalDigits.inverted)
                    .filter { !$0.isEmpty }
                if numbers.count >= 2 {
                    oldLine = Int(numbers[0]) ?? oldLine
                    newLine = Int(numbers[1]) ?? newLine
                }
            }
            result.append(PatchLine(type: .hunkHeader, text: rawLine, prefix: "@@", lineNumber: nil))
        } else if rawLine.hasPrefix("+") {
            let text = String(rawLine.dropFirst())
            result.append(PatchLine(type: .addition, text: text, prefix: "+", lineNumber: newLine))
            newLine += 1
        } else if rawLine.hasPrefix("-") {
            let text = String(rawLine.dropFirst())
            result.append(PatchLine(type: .deletion, text: text, prefix: "-", lineNumber: oldLine))
            oldLine += 1
        } else {
            let text = rawLine.hasPrefix(" ") ? String(rawLine.dropFirst()) : rawLine
            if !rawLine.isEmpty {
                result.append(PatchLine(type: .context, text: text, prefix: " ", lineNumber: newLine))
                newLine += 1
                oldLine += 1
            }
        }
    }

    return result
}

// MARK: - Review entry view

struct ReviewEntryView: View {
    let review: GitHubReview

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: stateIcon)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(stateColor)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(review.user.login)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.primary)
                    Text(stateLabel)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(stateColor)

                    if let date = review.submittedAt {
                        Text(GitHubRelativeTime.ago(date))
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary.opacity(0.7))
                    }
                }

                if let body = review.body, !body.isEmpty {
                    Text(body)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(8)
        .background(Color(.controlBackgroundColor).opacity(0.3))
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var stateIcon: String {
        switch review.state {
        case "APPROVED": return "checkmark.circle.fill"
        case "CHANGES_REQUESTED": return "xmark.circle.fill"
        case "COMMENTED": return "bubble.left.fill"
        default: return "circle"
        }
    }

    private var stateColor: Color {
        switch review.state {
        case "APPROVED": return BurinColors.success
        case "CHANGES_REQUESTED": return BurinColors.danger
        case "COMMENTED": return BurinColors.info
        default: return .secondary
        }
    }

    private var stateLabel: String {
        switch review.state {
        case "APPROVED": return "approved"
        case "CHANGES_REQUESTED": return "requested changes"
        case "COMMENTED": return "commented"
        case "DISMISSED": return "dismissed"
        default: return review.state.lowercased()
        }
    }
}

// MARK: - Comment view

struct CommentView: View {
    let comment: GitHubReviewComment
    let isReplying: Bool
    @Binding var replyBody: String
    let onReplyTap: () -> Void
    let onSubmitReply: () -> Void
    let onCancelReply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(comment.user.login)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.primary)

                if let line = comment.line {
                    Text("line \(line)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.accent)
                }

                Text(GitHubRelativeTime.ago(comment.createdAt))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary.opacity(0.7))

                Spacer()

                Button(action: onReplyTap) {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
            }

            Text(comment.body)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)

            if isReplying {
                HStack(spacing: 6) {
                    TextField("Reply...", text: $replyBody)
                        .textFieldStyle(.burin)
                        .font(.burin(BurinFontSize.label))

                    Button("Cancel", action: onCancelReply)
                        .font(.burin(BurinFontSize.label))
                        .buttonStyle(.plain)
                        .plainButtonHover()

                    Button("Reply", action: onSubmitReply)
                        .font(.burin(BurinFontSize.label, weight: .medium))
                        .disabled(replyBody.isEmpty)
                }
                .padding(.top, 2)
            }
        }
        .padding(6)
    }
}

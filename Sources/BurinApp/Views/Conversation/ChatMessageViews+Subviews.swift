//
//  ChatMessageViews+Subviews.swift
//  burin
//

import SwiftUI
import BurinCore
import os

private let chatSubviewsLogger = Logger(subsystem: "com.burin.code", category: "ChatMessageSubviews")

/// A segment of a user message — either plain text or a file attachment block.
struct UserMessageSegment: Identifiable {
    let id = UUID()
    let kind: Kind
    let displayText: String

    enum Kind {
        case text
        case fileAttachment(fileName: String)
    }

    /// Split message text into plain text and "--- File: X ---...--- End X ---" attachment blocks.
    static func parse(_ text: String) -> [UserMessageSegment] {
        var segments: [UserMessageSegment] = []
        var remaining = text

        while let startRange = remaining.range(of: "--- File: ", options: []) {
            // Find the file name (up to " ---")
            let afterStart = remaining[startRange.upperBound...]
            guard let nameEnd = afterStart.range(of: " ---") else { break }
            let fileName = String(afterStart[..<nameEnd.lowerBound])

            // Find the closing marker "--- End <fileName> ---"
            let closingMarker = "--- End \(fileName) ---"
            guard let endRange = remaining.range(of: closingMarker, range: nameEnd.upperBound..<remaining.endIndex) else { break }

            // Emit any text before the attachment
            let beforeText = String(remaining[..<startRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !beforeText.isEmpty {
                segments.append(UserMessageSegment(kind: .text, displayText: beforeText))
            }

            // Extract file content (between header and closing marker)
            let contentStart = remaining.index(after: nameEnd.upperBound) < remaining.endIndex
                ? remaining.index(nameEnd.upperBound, offsetBy: 1, limitedBy: remaining.endIndex) ?? nameEnd.upperBound
                : nameEnd.upperBound
            let fileContent = String(remaining[contentStart..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)

            segments.append(UserMessageSegment(kind: .fileAttachment(fileName: fileName), displayText: fileContent))

            // Advance past the closing marker
            remaining = String(remaining[endRange.upperBound...])
        }

        // Emit any remaining text
        let trailing = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty {
            segments.append(UserMessageSegment(kind: .text, displayText: trailing))
        }

        // If no segments were produced, return the full text as-is
        if segments.isEmpty {
            segments.append(UserMessageSegment(kind: .text, displayText: text))
        }

        return segments
    }
}

/// Collapsed chip for file attachments — shows just the filename with expand toggle.
struct CollapsedFileAttachmentView: View {
    let fileName: String
    let fullContent: String
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "doc.text")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.info.opacity(0.7))
                Text(fileName)
                    .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                    .foregroundColor(BurinColors.info.opacity(0.8))
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 7))
                    .foregroundColor(.gray)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(BurinColors.diffChanged)
            .continuousCornerRadius(BurinCornerRadius.md)
            .contentShape(Rectangle())
            .accessibilityLabel(fileName)
            .accessibilityHint(isExpanded ? "Collapse attached file preview" : "Expand attached file preview")
            .onTapGesture { isExpanded.toggle() }
            .onHover { hovering in
                if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }

            if isExpanded {
                ScrollView {
                    Text(fullContent)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.primary.opacity(0.8))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                .continuousCornerRadius(BurinCornerRadius.sm)
            }
        }
    }
}

struct AssistantTextView: View {
    let text: String
    let isStreaming: Bool
    var isPlanPhase: Bool = false
    var entryId: UUID = UUID()
    var projectRoot: String = ""

    @State private var isHovering = false
    @AppStorage(BurinAccessibilityDefaultsKey.screenReaderAgentOutput) private var screenReaderOutput = false

    private var accentColor: Color {
        isPlanPhase
            ? BurinColors.modeAccents.plan.swiftUIColor
            : BurinColors.modeAccents.agent.swiftUIColor
    }

    var body: some View {
        // Never render empty bubbles — whether streaming or finished
        if text.isEmpty {
            EmptyView()
        } else if screenReaderOutput {
            screenReaderBody
        } else {
            HStack(alignment: .top, spacing: 10) {
                ChatAvatar(systemName: isPlanPhase ? "map" : "brain.head.profile", tint: accentColor)

                VStack(alignment: .leading, spacing: 0) {
                    ChatMarkdownView(text: text, isStreaming: isStreaming)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(accentColor.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(accentColor.opacity(0.12), lineWidth: 1)
                }
                .shadow(color: .black.opacity(isHovering ? 0.10 : 0.0), radius: 10, y: 4)
                .overlay(alignment: .topTrailing) {
                    if isHovering && !isStreaming && !projectRoot.isEmpty {
                        Button(action: openAsFile) {
                            Image(systemName: "arrow.up.right.square")
                        .font(.burin(BurinFontSize.body, weight: .medium))
                                .foregroundColor(BurinColors.textDimmed)
                        }
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .padding(8)
                        .help("Open in editor")
                        .accessibilityLabel(L10n.Accessibility.openMessageInEditor)
                        .accessibilityHint("Open this assistant response as a markdown file in the editor")
                    }
                }
            }
            .padding(.horizontal, 6)
            .onHover { isHovering = $0 }
        }
    }

    private var screenReaderBody: some View {
        ChatMarkdownView(text: text, isStreaming: isStreaming)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(isPlanPhase ? "Plan response" : "Assistant response")
            .accessibilityValue(text)
    }

    private func openAsFile() {
        let tempDir = (projectRoot as NSString).appendingPathComponent(".burin/temp")
        let filePath = (tempDir as NSString).appendingPathComponent("message-\(entryId.uuidString.prefix(8)).md")
        do {
            try ProjectHousekeeping.write(Data(text.utf8), to: ".burin/temp/\((filePath as NSString).lastPathComponent)", in: projectRoot)
        } catch {
            chatSubviewsLogger.error("Failed to write assistant message temp file \(filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        }
        NotificationCenter.default.post(
            name: .openFileInEditor,
            object: nil,
            userInfo: ["filePath": filePath, Notification.isFromPerson: true]
        )
    }
}

// MARK: - Tool Call View (Enhanced)

struct ToolCallView: View {
    let entry: ChatEntry
    /// Auto-expand write operations so the user always sees what files were changed
    @State private var isExpanded: Bool

    init(entry: ChatEntry) {
        self.entry = entry
        // Auto-expand edits/writes, and also errors (important to see)
        self._isExpanded = State(
            initialValue: ToolPresentation.info(for: entry.toolName ?? "").showsExpandedDetails || entry.isToolError
        )
    }

    var body: some View {
        if entry.toolName == "change_summary" {
            AgentChangeSummaryView(entry: entry)
                .padding(.horizontal, 4)
        } else {
            defaultToolCallBody
        }
    }

    private var defaultToolCallBody: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Tool call header — compact single row
            HStack(spacing: 5) {
                Image(systemName: toolIcon)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(toolColor)

                Text(toolActionLabel)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(toolColor)

                // File/directory path — clickable to open in editor or reveal in tree
                if let filePath = toolFilePath {
                    Text(toolSummary)
                        .font(AgentTypography.font(10, minimum: 10))
                        .foregroundColor(BurinColors.accent.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(filePath)
                        .accessibilityAddTraits(.isButton)
                        .onTapGesture {
                            if isDirectoryTool {
                                NotificationCenter.default.post(
                                    name: .revealDirectoryInTree,
                                    object: nil,
                                    userInfo: ["directoryPath": filePath]
                                )
                            } else {
                                NotificationCenter.default.post(
                                    name: .openFileInEditor,
                                    object: nil,
                                    userInfo: ["filePath": filePath, Notification.isFromPerson: true]
                                )
                            }
                        }
                        .onHover { hovering in
                            if hovering {
                                NSCursor.pointingHand.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                } else {
                    Text(toolSummary)
                        .font(AgentTypography.font(10, minimum: 10))
                        .foregroundColor(.gray)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(toolSummary)
                }

                Spacer(minLength: 4)

                if entry.toolResult != nil {
                    Image(systemName: entry.isToolError ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(entry.isToolError ? .red : .green)

                    // Show result count for search operations
                    if let badge = resultBadge {
                        Text(badge)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(.gray.opacity(0.7))
                    }
                } else if entry.isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                }

                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.gray)
            }
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.toggle() }

            // Live streaming output (shown during execution, disappears when done)
            if let liveOutput = entry.liveOutput, !liveOutput.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(liveOutput)
                            .font(AgentTypography.font(10, minimum: 9))
                            .foregroundColor(.green.opacity(0.7))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("liveBottom")
                    }
                    .frame(maxHeight: 120)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.7))
                    .continuousCornerRadius(BurinCornerRadius.sm)
                    .onChange(of: liveOutput) {
                        proxy.scrollTo("liveBottom", anchor: .bottom)
                    }
                }
            }

            // Expandable details
            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    if let inputJson = entry.toolInputJson {
                        ToolDetailSection(title: String(localized: "Input"), content: inputJson, accentColor: BurinColors.info)
                    }

                    if let result = entry.toolResult {
                        ToolDetailSection(
                            title: entry.isToolError ? "Error" : "Output",
                            content: result,
                            accentColor: entry.isToolError ? .red : .green
                        )
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(6)
        .background(Color.gray.opacity(0.08))
        .continuousCornerRadius(BurinCornerRadius.md)
        .padding(.horizontal, 4)
    }

    private var toolActionLabel: String {
        switch ToolPresentation.canonicalName(entry.toolName ?? "") {
        default:
            return ToolPresentation.info(for: entry.toolName ?? "").displayLabel
        }
    }

    private var toolSummary: String {
        entry.toolInput ?? ""
    }

    private var toolIcon: String {
        switch ToolPresentation.canonicalName(entry.toolName ?? "") {
        case "apply_structured_edit":
            return "rectangle.and.pencil.and.ellipsis"
        case "delete_file":
            return "trash"
        default:
            return ToolPresentation.info(for: entry.toolName ?? "").iconName
        }
    }

    /// Returns the file path if this tool call operates on a file or directory (for click-to-open)
    private var toolFilePath: String? {
        guard let name = entry.toolName else { return nil }
        let canonicalName = ToolPresentation.canonicalName(name)
        let fileBackedTools: Set<String> = [
            "lsp_diagnostics", "lsp_symbols", "lsp_rename"
        ]
        guard ToolPresentation.info(for: canonicalName).fileBacked
            || fileBackedTools.contains(canonicalName) else { return nil }
        // Parse path from the toolInputJson
        if let json = entry.toolInputJson,
           let data = json.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = dict["path"] as? String, !path.isEmpty {
            return path
        }
        return nil
    }

    /// Whether this tool operates on a directory rather than a file
    private var isDirectoryTool: Bool {
        ToolPresentation.info(for: entry.toolName ?? "").directoryBacked
    }

    private var resultBadge: String? {
        guard let result = entry.toolResult, !entry.isToolError else { return nil }
        let searchTools: Set<String> = ["search"]
        guard let name = entry.toolName, searchTools.contains(name) else { return nil }
        if result.contains("No matches") { return "0" }
        // Parse "N match(es):" from the result prefix
        if let match = result.range(of: #"^(\d+) match"#, options: .regularExpression) {
            return String(result[match])
                .components(separatedBy: " ").first ?? nil
        }
        return nil
    }

    private var toolColor: Color {
        if entry.isToolError { return .red }
        switch ToolPresentation.canonicalName(entry.toolName ?? "") {
        case "read", "outline":
            return BurinColors.info
        case "edit", "apply_structured_edit":
            return .orange
        case "delete_file":
            return .red.opacity(0.8)
        case "search":
            return .cyan
        case "run", "poll_command", "wait_command", "kill_command":
            return .green
        case "lsp_diagnostics":
            return .yellow
        case "lsp_definition", "lsp_references", "lsp_hover", "lsp_rename", "lsp_symbols":
            return BurinColors.accent
        default: return .orange
        }
    }
}

// MARK: - Tool Detail Section

struct ToolDetailSection: View {
    let title: String
    let content: String
    let accentColor: Color

    @State private var isSectionExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle()
                    .fill(accentColor.opacity(0.5))
                    .frame(width: 4, height: 4)
                Text(title)
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(accentColor.opacity(0.8))
                Spacer()
                                Button(action: { isSectionExpanded.toggle() }, label: {
                    Image(systemName: isSectionExpanded ? "minus" : "plus")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(isSectionExpanded ? "Collapse details" : "Expand details")
            }

            if isSectionExpanded {
                ScrollView {
                    Text(formatContent(content))
                        .font(AgentTypography.font(10, minimum: 10))
                        .foregroundColor(.gray.opacity(0.8))
                        .textSelection(.enabled)
                        .lineLimit(nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(6)
        .background(accentColor.opacity(0.03))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func formatContent(_ raw: String) -> String {
        // Try to pretty-print JSON
        if let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data),
           let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let str = String(data: pretty, encoding: .utf8) {
            return str
        }
        // Truncate very long content
        if raw.count > 3000 {
            return String(raw.prefix(3000)) + "\n... (\(raw.count) chars total)"
        }
        return raw
    }
}

// MARK: - Pipeline phase indicator

/// Lightweight status line for Harn pipeline phase transitions.
/// Rendered as small gray text without a chat bubble.
struct PipelinePhaseView: View {
    let text: String

    var body: some View {
        if !text.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "gearshape.2")
                    .font(.burin(BurinFontSize.caption))
                Text(text)
                    .font(.system(.caption2))
            }
            .foregroundColor(.secondary.opacity(0.7))
            .padding(.vertical, 2)
            .padding(.horizontal, 8)
        }
    }
}

// MARK: - Internal step view (debug mode only)

struct InternalStepView: View {
    let entry: ChatEntry
    @State private var isExpanded = false

    private var hasExpandableContent: Bool {
        entry.debugDetail != nil || entry.toolResult != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header — clickable to expand only if there's content
            Button(action: {
                if hasExpandableContent {
                    isExpanded.toggle()
                }
            }, label: {
                HStack(spacing: 6) {
                    if hasExpandableContent {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.burin(BurinFontSize.micro, weight: .medium))
                            .foregroundColor(.gray.opacity(0.6))
                            .frame(width: 10)
                    } else {
                        Spacer().frame(width: 10)
                    }

                    Image(systemName: iconForKind)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.gray.opacity(0.7))

                    Text(entry.text.prefix(120))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray.opacity(0.8))
                        .lineLimit(1)

                    Spacer()

                    if let toolName = entry.toolName {
                        Text(toolName)
                            .font(AgentTypography.font(9, weight: .medium, minimum: 8))
                            .foregroundColor(.gray.opacity(0.5))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.gray.opacity(0.1))
                            .continuousCornerRadius(BurinCornerRadius.xs)
                    }
                }
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .contentShape(Rectangle())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            // Expanded detail
            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if let detail = entry.debugDetail {
                        ScrollView {
                            Text(detail)
                                .font(AgentTypography.font(10, minimum: 9))
                                .foregroundColor(.gray.opacity(0.7))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: entry.toolName == "llm_call" ? 400 : 200)
                    }

                    if entry.debugDetail == nil, let result = entry.toolResult {
                        Text("Result:")
                            .font(.burin(BurinFontSize.micro, weight: .semibold))
                            .foregroundColor(.gray.opacity(0.5))
                        Text(result.prefix(500))
                            .font(AgentTypography.font(10, minimum: 9))
                            .foregroundColor(.gray.opacity(0.6))
                            .textSelection(.enabled)
                            .lineLimit(10)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 4)
                .transition(.opacity.animation(BurinMotion.standard))
            }
        }
        .background(Color.gray.opacity(0.04))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .padding(.horizontal, 4)
    }

    private var iconForKind: String {
        switch entry.toolName {
        case "llm_call": return "brain"
        case "builtin": return "gear"
        case "host_call": return "arrow.left.arrow.right"
        case "agent_tool": return "wrench.and.screwdriver"
        default: break
        }
        switch entry.kind {
        case .toolCall: return "wrench"
        case .pipelinePhase: return "gearshape.2"
        case .thinkingStep: return "brain"
        case .subAgentActivity: return "arrow.triangle.branch"
        default: return "text.alignleft"
        }
    }
}

/// What happened to the person's message instead of a reply, and a way to send it again.
struct MessageRetryLine: View {
    let text: String
    var onRetry: (() -> Void)?

    var body: some View {
        HStack(spacing: BurinSpacing.sm) {
            Text(text)
                .foregroundColor(BurinColors.danger)
            if let onRetry {
                Button(L10n.Chat.sendAgain, action: onRetry)
                    .buttonStyle(.plain)
                    .plainButtonHover()
            }
        }
        .font(.burin(BurinFontSize.caption))
    }
}

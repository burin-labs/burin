//
//  HarnLogsView.swift
//  burin
//
//  Bottom-panel Output tab. Streams from HarnLogStream (fan-in of VM
//  stderr, BurinLogger Harn entries, DAP output, and REPL results) with
//  level / substring / session filters and an inline REPL that routes
//  through the active DAP session when paused.
//

import AppKit
import SwiftUI
import BurinCore

struct HarnLogsView: View {
    @ObservedObject private var stream = HarnLogStream.shared
    @ObservedObject private var registry = HarnSessionRegistry.shared
    @ObservedObject private var debugManager = DebugManager.shared
    @State private var filterText: String = ""
    @State private var minLevel: HarnLogLevel = .debug
    @State private var sessionFilter: SessionFilter = .all
    @State private var replText: String = ""
    /// Source-tag set hidden from view. Seeded with `dap.host_call` so the
    /// default view is not drowned in the 100s of host_call round-trips that
    /// every pipeline emits; user can toggle individual sources back on from
    /// the Sources menu.
    @State private var hiddenSources: Set<String> = ["dap.host_call"]
    /// Auto-scroll toggle. When true, the view pins to the latest entry.
    /// Auto-disables when the user scrolls up off the tail, auto-re-enables
    /// when they scroll back to the bottom — matching browser dev tools.
    @State private var isFollowing: Bool = true
    @State private var scrolledOffTail: Bool = false
    /// Log entry IDs whose long/tokenized payload the user has chosen to
    /// expand inline. Tokenized entries start collapsed so 2k-token LLM
    /// reasoning dumps don't swamp the Output tab.
    @State private var expandedLogEntries: Set<UUID> = []

    enum SessionFilter: Hashable {
        case all
        case active
        case session(UUID)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            logList
            if debugManager.isDebugging {
                Divider()
                replInput
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Picker("Level", selection: $minLevel) {
                ForEach(HarnLogLevel.allCases, id: \.self) { level in
                    Text(level.rawValue.capitalized).tag(level)
                }
            }
            .pickerStyle(.menu)
            // Wider so "Debug" / "Warning" don't ellipsize the label.
            .frame(minWidth: 130)
            .fixedSize()

            Picker("Session", selection: $sessionFilter) {
                Text("All sessions").tag(SessionFilter.all)
                Text("Active session").tag(SessionFilter.active)
                ForEach(registry.entries) { entry in
                    Text(entry.label).tag(SessionFilter.session(entry.id))
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 200)

            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 11))
                TextField("Filter", text: $filterText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5),
                        in: RoundedRectangle(cornerRadius: 4))

            sourcesMenu

            Toggle(isOn: $isFollowing) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down.to.line")
                    Text("Follow")
                }
                .font(.system(size: 11))
            }
            .toggleStyle(.burinCheckbox)
            .help("Auto-scroll to the latest entry as new logs arrive")

            Spacer()

            Button {
                copyVisibleToClipboard()
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Copy all visible rows to clipboard")

            Button {
                stream.clear()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc")
                        .font(.system(size: 11))
                    Text("Clear").font(.system(size: 11))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    /// Menu listing every source tag present in the live stream (plus any
    /// currently-hidden tag so it can be re-enabled even when the
    /// corresponding source has stopped emitting). Checkmarked rows are
    /// visible; unchecked rows are hidden from the log list.
    private var sourcesMenu: some View {
        let tags = distinctSourceTags
        return Menu {
            Button("Show all") { hiddenSources.removeAll() }
            Button("Hide noisy (host_call + telemetry)") {
                hiddenSources = ["dap.host_call", "dap.telemetry"]
            }
            Divider()
            ForEach(tags, id: \.self) { tag in
                Button {
                    if hiddenSources.contains(tag) {
                        hiddenSources.remove(tag)
                    } else {
                        hiddenSources.insert(tag)
                    }
                } label: {
                    HStack {
                        Image(systemName: hiddenSources.contains(tag) ? "square" : "checkmark.square.fill")
                        Text(tag)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 11))
                Text("Sources\(hiddenSources.isEmpty ? "" : " (\(hiddenSources.count) hidden)")")
                    .font(.system(size: 11))
            }
            .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter log rows by source — click to hide/show categories like dap.host_call")
    }

    /// Union of every source tag seen in the current stream plus any tag
    /// that is currently hidden (even if no entries remain with that tag).
    private var distinctSourceTags: [String] {
        var set = hiddenSources
        for entry in stream.entries {
            set.insert(sourceTag(entry.source))
        }
        return set.sorted()
    }

    /// Copy every currently-filtered row to the clipboard as plain text,
    /// one row per line. Used by the `doc.on.doc` toolbar button so the
    /// user can paste a debug-session slice into a bug report or a chat
    /// without selecting individual rows.
    private func copyVisibleToClipboard() {
        let lines = filteredEntries.map { entry in
            let ts = timeString(entry.timestamp)
            let level = entry.level.rawValue.uppercased()
            let src = sourceTag(entry.source)
            return "\(ts) \(level) \(src)  \(entry.message)"
        }
        let text = lines.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private var filteredEntries: [HarnLogEntry] {
        let minIdx = HarnLogLevel.allCases.firstIndex(of: minLevel) ?? 0
        let needle = filterText.lowercased()
        let activeId = debugManager.activeDebugSessionId
        return stream.entries.filter { entry in
            guard let entryIdx = HarnLogLevel.allCases.firstIndex(of: entry.level),
                  entryIdx >= minIdx else { return false }
            if hiddenSources.contains(sourceTag(entry.source)) { return false }
            switch sessionFilter {
            case .all:
                break
            case .active:
                if entry.sessionId != activeId { return false }
            case .session(let id):
                if entry.sessionId != id { return false }
            }
            if needle.isEmpty { return true }
            return entry.message.lowercased().contains(needle)
        }
    }

    private var logList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(filteredEntries) { entry in
                        logRow(entry)
                            .id(entry.id)
                    }
                    // Invisible anchor at the very bottom + a GeometryReader
                    // that flips `scrolledOffTail` when the tail leaves view.
                    // This is how we detect "user scrolled up" without
                    // having to hook into AppKit NSScrollView directly.
                    Color.clear
                        .frame(height: 1)
                        .id(tailAnchorId)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: TailVisibilityPreferenceKey.self,
                                    value: TailVisibility(frame: geo.frame(in: .global))
                                )
                            }
                        )
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .coordinateSpace(name: "logScroll")
            .onPreferenceChange(TailVisibilityPreferenceKey.self) { visibility in
                // If the tail anchor is below the reasonable visible area,
                // the user has scrolled up: pause auto-follow. When it
                // returns to view, resume following.
                let screenHeight = NSScreen.main?.frame.height ?? 1200
                let offTail = visibility.frame.minY > screenHeight
                if offTail != scrolledOffTail {
                    scrolledOffTail = offTail
                    if offTail, isFollowing {
                        isFollowing = false
                    }
                }
            }
            .onChange(of: filteredEntries.count) { _, _ in
                guard isFollowing else { return }
                withAnimation(.linear(duration: 0.05)) {
                    proxy.scrollTo(tailAnchorId, anchor: .bottom)
                }
            }
            .onChange(of: isFollowing) { _, following in
                guard following else { return }
                withAnimation(.linear(duration: 0.1)) {
                    proxy.scrollTo(tailAnchorId, anchor: .bottom)
                }
            }
        }
    }

    private var tailAnchorId: String { "harn-logs-tail-anchor" }

    private var replInput: some View {
        HStack(spacing: 4) {
            Text(">")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(BurinColors.accent)
            TextField(
                debugManager.isPaused ? "Evaluate expression..." : "Pause to evaluate",
                text: $replText
            )
            .textFieldStyle(.plain)
            .font(.system(size: 11, design: .monospaced))
            .disabled(!debugManager.isPaused)
            .onSubmit(submitRepl)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func submitRepl() {
        let expr = replText.trimmingCharacters(in: .whitespaces)
        guard !expr.isEmpty, debugManager.isPaused else { return }
        replText = ""
        HarnLogStream.shared.append(
            sessionId: debugManager.activeDebugSessionId,
            source: .dapOutput("repl"),
            level: .info,
            message: "> \(expr)"
        )
        Task {
            if let result = await debugManager.evaluate(expression: expr) {
                HarnLogStream.shared.append(
                    sessionId: debugManager.activeDebugSessionId,
                    source: .dapOutput("repl"),
                    level: .info,
                    message: result
                )
            }
        }
    }

    private func logRow(_ entry: HarnLogEntry) -> some View {
        HStack(alignment: .top, spacing: 6) {
            // 90pt fits "HH:mm:ss.SSS" (12 chars) at 10pt monospaced
            // without wrapping; 64pt was clipping the milliseconds onto
            // a second line.
            Text(timeString(entry.timestamp))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 90, alignment: .leading)
                .lineLimit(1)
            Text(entry.level.rawValue.uppercased())
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(levelColor(entry.level))
                .frame(width: 38, alignment: .leading)
            Text(sourceTag(entry.source))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)
                .lineLimit(1)
            logMessage(entry)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
        // Right-click → Copy row, mirrors VS Code / Console.app gesture.
        .contextMenu {
            Button("Copy row") { copyRow(entry) }
            Button("Copy message only") { copyMessage(entry) }
        }
    }

    /// Chooses the log message renderer. Entries with noisy tokenized
    /// payloads (long prose interspersed with " | " delimiters, or any
    /// entry over ~2KB) collapse behind a single summary row with an
    /// expand affordance, so the Output panel stays readable even when
    /// a pipeline dumps an entire LLM reasoning trace.
    @ViewBuilder
    private func logMessage(_ entry: HarnLogEntry) -> some View {
        if Self.shouldCollapse(entry.message) {
            collapsedLogBody(entry)
        } else {
            Text(entry.message)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    private func collapsedLogBody(_ entry: HarnLogEntry) -> some View {
        let isExpanded = expandedLogEntries.contains(entry.id)
        let summary = Self.summarize(entry.message)
        return VStack(alignment: .leading, spacing: 3) {
            Button {
                if isExpanded {
                    expandedLogEntries.remove(entry.id)
                } else {
                    expandedLogEntries.insert(entry.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(summary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(0.05))
                )
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse" : "Expand — \(entry.message.count) characters")

            if isExpanded {
                Text(Self.cleanTokenized(entry.message))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.35))
                    )
            }
        }
    }

    private static func shouldCollapse(_ message: String) -> Bool {
        if message.count > 2000 { return true }
        let pipeCount = message.components(separatedBy: " | ").count - 1
        return pipeCount > 16 && message.count > 400
    }

    private static func summarize(_ message: String) -> String {
        let firstLine = message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? message
        let head = firstLine.prefix(80)
        let tokenCount = message.components(separatedBy: " | ").count
        if tokenCount > 16 {
            return "\(head)…, \(tokenCount) tokens"
        }
        return "\(head)…, \(message.count) chars"
    }

    /// Best-effort de-tokenizer: strips the ` | ` delimiters that some
    /// providers insert between streamed chunks so the expanded view
    /// reads as natural prose instead of a wall of `word | word | word`.
    private static func cleanTokenized(_ message: String) -> String {
        guard message.contains(" | ") else { return message }
        let joined = message.replacingOccurrences(of: " | ", with: "")
        // Protect intentional " | " tables (rare in logs). Only return
        // the cleaned string when the raw version is dominated by pipes.
        let pipeCount = message.components(separatedBy: " | ").count - 1
        return pipeCount > 20 ? joined : message
    }

    private func copyRow(_ entry: HarnLogEntry) {
        let line = "\(timeString(entry.timestamp)) \(entry.level.rawValue.uppercased()) \(sourceTag(entry.source))  \(entry.message)"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(line, forType: .string)
    }

    private func copyMessage(_ entry: HarnLogEntry) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(entry.message, forType: .string)
    }

    private func timeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    private func levelColor(_ level: HarnLogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info:  return .primary
        case .warn:  return .orange
        case .error: return .red
        }
    }

    private func sourceTag(_ source: HarnLogSource) -> String {
        switch source {
        case .vmStderr: return "vm.stderr"
        case .burinLogger(let cat): return "log.\(cat)"
        case .dapOutput(let cat): return "dap.\(cat)"
        }
    }
}

/// Carries the tail-anchor's global frame out of the ScrollView so the
/// Follow toggle can detect when the user has scrolled away from the end.
private struct TailVisibility: Equatable {
    var frame: CGRect = .zero
}

private struct TailVisibilityPreferenceKey: PreferenceKey, Sendable {
    static let defaultValue = TailVisibility()
    static func reduce(value: inout TailVisibility, nextValue: () -> TailVisibility) {
        value = nextValue()
    }
}

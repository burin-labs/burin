//
//  DebugSidebarView+Sections.swift
//  burin
//

import SwiftUI
import LSPClient

// MARK: - DebugSidebarView Call Stack & Breakpoints

extension DebugSidebarView {

    // MARK: - Call stack

    var callStackSection: some View {
        DisclosureGroup(isExpanded: $callStackExpanded) {
            if debugManager.canInspectSelectedThread {
                callStackFrames
                if debugManager.stackFrames.isEmpty {
                    Text("No frames")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                        .padding(.leading, 16)
                        .padding(.vertical, 4)
                }
            } else {
                Text(L10n.Debug.notPaused)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .padding(.leading, 16)
                    .padding(.vertical, 4)
            }
        } label: {
            HStack(spacing: 6) {
                sectionHeader(String(localized: "Call stack"), icon: "arrow.up.arrow.down")
                Spacer()
                Toggle(isOn: $foldLibraryFrames) {
                    Image(systemName: "rectangle.compress.vertical")
                        .font(.system(size: 10))
                }
                .toggleStyle(.burinChip)
                .controlSize(.mini)
                .help("Fold lib/ and stdlib frames")
                .accessibilityLabel("Fold library frames")
            }
        }
        .padding(.horizontal, 8)
    }

    /// Renders the call-stack rows with optional folding (#101).
    /// Groups consecutive library frames (source path under
    /// `pipelines/lib/` or empty) into a single `… N library frames`
    /// row that expands on click into the individual frames.
    @ViewBuilder
    private var callStackFrames: some View {
        let groups = Self.groupFrames(
            debugManager.stackFrames,
            fold: foldLibraryFrames
        )
        ForEach(Array(groups.enumerated()), id: \.offset) { pair in
            let (idx, group) = pair
            switch group {
            case .user(let frame):
                CallStackRow(
                    frame: frame,
                    isSelected: frame.id == debugManager.selectedFrameId,
                    onSelect: { Task { await debugManager.selectFrame(frame) } },
                    onRestart: {
                        Task {
                            do {
                                try await debugManager.restartFrame(frameId: frame.id)
                            } catch {
                                debugManager.appendOutput(
                                    category: "console",
                                    text: "Restart frame failed: \(error.localizedDescription)"
                                )
                            }
                        }
                    }
                )
            case .library(let frames):
                if expandedLibraryGroups.contains(idx) {
                    ForEach(frames, id: \.id) { frame in
                        CallStackRow(
                            frame: frame,
                            isSelected: frame.id == debugManager.selectedFrameId,
                            onSelect: { Task { await debugManager.selectFrame(frame) } },
                            onRestart: {
                                Task { try? await debugManager.restartFrame(frameId: frame.id) }
                            }
                        )
                    }
                    Button {
                        expandedLibraryGroups.remove(idx)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 9))
                            Text("Fold \(frames.count) library frames")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.leading, 16)
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        expandedLibraryGroups.insert(idx)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                            Text("\(frames.count) library frames")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 16)
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                    .help("Click to expand stdlib / lib frames")
                    .accessibilityLabel("\(frames.count) library frames, collapsed")
                }
            }
        }
    }

    /// Grouping helper — public for testability.
    enum CallStackGroup {
        case user(DAPStackFrame)
        case library([DAPStackFrame])
    }

    /// Classify + group frames. A frame is library when its source
    /// path is empty (stdlib synthetic frames) or starts with
    /// `pipelines/lib/` (Harn shared libraries). Runs of consecutive
    /// library frames collapse into one group when `fold == true`;
    /// otherwise every frame is its own .user group.
    static func groupFrames(
        _ frames: [DAPStackFrame],
        fold: Bool
    ) -> [CallStackGroup] {
        if !fold {
            return frames.map { .user($0) }
        }
        var out: [CallStackGroup] = []
        var bucket: [DAPStackFrame] = []
        func flush() {
            if !bucket.isEmpty {
                out.append(.library(bucket))
                bucket.removeAll()
            }
        }
        for frame in frames {
            if isLibraryFrame(frame) {
                bucket.append(frame)
            } else {
                flush()
                out.append(.user(frame))
            }
        }
        flush()
        return out
    }

    static func isLibraryFrame(_ frame: DAPStackFrame) -> Bool {
        guard let path = frame.source?.path, !path.isEmpty else {
            return true
        }
        if path.contains("/pipelines/lib/") { return true }
        if path.contains("/stdlib/") { return true }
        return false
    }

    // MARK: - Breakpoints list
}

/// Single row in the call-stack pane with a hover-revealed
/// ↻ Restart frame affordance. Hit-testing covers the whole row so
/// clicking the name selects the frame; the restart glyph has its own
/// button inside so it doesn't trigger selection. Matches Xcode's
/// debug bar pattern where frame controls live under hover.
private struct CallStackRow: View {
    let frame: DAPStackFrame
    let isSelected: Bool
    let onSelect: () -> Void
    let onRestart: () -> Void
    @State private var isHovered = false
    @State private var showRestartConfirm = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 4) {
                if isSelected {
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 6))
                        .foregroundColor(.yellow)
                } else {
                    Spacer().frame(width: 8)
                }

                Text(frame.name)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(isSelected ? .primary : .secondary)
                    .lineLimit(1)

                Spacer()

                if isHovered {
                    Button {
                        showRestartConfirm = true
                    } label: {
                        Image(systemName: "arrow.counterclockwise.circle")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Restart this frame — rewind to entry and replay with current locals. Side effects already performed are not rolled back.")
                    .confirmationDialog(
                        "Restart frame?",
                        isPresented: $showRestartConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Restart", role: .destructive, action: onRestart)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("The function \(frame.name) will rewind to its entry point. Tool calls, file writes, or LLM round-trips already performed in this frame are not undone.")
                    }
                }

                if let source = frame.source {
                    Text("\(source.name ?? "?"):\(frame.line)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary.opacity(0.6))
                }
            }
            .padding(.leading, 8)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .onHover { isHovered = $0 }
    }
}

extension DebugSidebarView {

    var breakpointsSection: some View {
        DisclosureGroup(isExpanded: $breakpointsExpanded) {
            lifecycleBreakpointToggles

            let allBreakpoints = debugManager.breakpoints.sorted(by: { $0.key < $1.key })

            if allBreakpoints.isEmpty {
                Text("No breakpoints set")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .padding(.leading, 16)
                    .padding(.vertical, 4)
            }

            ForEach(allBreakpoints, id: \.key) { filePath, bps in
                breakpointFileGroup(filePath: filePath, breakpoints: bps)
            }
        } label: {
            sectionHeader(String(localized: "Breakpoints"), icon: "circle.fill")
        }
        .padding(.horizontal, 8)
    }

    /// Lifecycle breakpoint toggles (B-06 / #959). Always visible — they
    /// drive DAP `setExceptionBreakpoints` and apply across every Harn
    /// debug session in this IDE.
    private var lifecycleBreakpointToggles: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(LifecycleBreakpoint.allCases, id: \.self) { filter in
                lifecycleBreakpointRow(filter)
            }
        }
        .padding(.bottom, 4)
    }

    private func lifecycleBreakpointRow(_ filter: LifecycleBreakpoint) -> some View {
        let isOn = debugManager.lifecycleBreakpoints.contains(filter)
        return Button(action: {
            debugManager.toggleLifecycleBreakpoint(filter)
        }, label: {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11))
                    .foregroundColor(isOn ? .accentColor : .secondary)

                Image(systemName: filter.symbolName)
                    .font(.system(size: 10))
                    .foregroundColor(isOn ? .accentColor : .secondary)

                Text(filter.displayLabel)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .padding(.leading, 16)
        .padding(.vertical, 2)
        .accessibilityLabel(filter.displayLabel)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    func breakpointFileGroup(filePath: String, breakpoints: [DebugManager.DebugBreakpoint]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(URL(fileURLWithPath: filePath).lastPathComponent)
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(.secondary)
                .padding(.leading, 16)
                .padding(.vertical, 2)

            ForEach(breakpoints) { bp in
                HStack(spacing: 4) {
                    // Navigation lives on the icon+label area only so it
                    // doesn't swallow clicks on the trailing X button.
                    Button(action: {
                        selectedFilePath = filePath
                        NotificationCenter.default.post(
                            name: .debugNavigateToLine,
                            object: nil,
                            userInfo: ["filePath": filePath, "line": bp.line, "column": 1]
                        )
                    }, label: {
                        HStack(spacing: 4) {
                            Image(systemName: bp.verified ? "circle.fill" : "circle")
                                .font(.system(size: 6))
                                .foregroundColor(bp.enabled ? .red : .secondary)

                            Text("Line \(bp.line)")
                                .font(.burin(BurinFontSize.body))
                                .foregroundColor(.primary)

                            if let condition = bp.condition {
                                Text("(\(condition))")
                                    .font(.burin(BurinFontSize.caption))
                                    .foregroundColor(.orange)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()

                    Button(action: {
                        let projectRoot = ProjectStateManager.shared.projectRoot
                            ?? URL(fileURLWithPath: filePath).deletingLastPathComponent().path
                        debugManager.toggleBreakpoint(
                            filePath: filePath,
                            line: bp.line,
                            projectRoot: projectRoot
                        )
                    }, label: {
                        Image(systemName: "xmark")
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.secondary)
                            .padding(2)
                            .contentShape(Rectangle())
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityLabel("Remove breakpoint at line \(bp.line)")
                }
                .padding(.leading, 24)
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - No session

    var noSessionView: some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: "ant")
                .font(.system(size: 32))
                .foregroundColor(.secondary.opacity(0.3))

            Text("No debug session")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)

            Text("Set breakpoints in the gutter,\nthen run a debug configuration")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary.opacity(0.6))
                .multilineTextAlignment(.center)

            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    // MARK: - Helpers

    /// Single canonical section header. All sections (Locals / Watch /
    /// Metadata / Call stack / Breakpoints) use this so the pane reads as
    /// one cohesive surface — no mix of caps/lowercase, no mismatched
    /// font sizes. Sentence case is consistent with the rest of Burin
    /// per the localization style guide.
    func sectionHeader(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.primary.opacity(0.85))
            Spacer()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
    }
}

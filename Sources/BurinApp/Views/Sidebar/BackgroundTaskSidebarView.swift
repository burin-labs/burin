//
//  BackgroundTaskSidebarView.swift
//  burin
//
//  Dedicated IDE surface for delegated/background task execution.
//

import AppKit
import SwiftUI

struct BackgroundTaskSidebarView: View {
    @ObservedObject var store: BackgroundTaskStore
    @State var pendingDirectiveSheet: WorkerDirectiveSheetContext?
    @State var pendingCancelConfirmation: BackgroundTaskSnapshot?

    var body: some View {
        VStack(spacing: 0) {
            header

            if store.tasks.isEmpty {
                emptyState
            } else {
                SidebarListDetail(page: "tasks") {
                    taskList
                } detail: {
                    taskDetail
                }
            }
        }
        .sheet(item: $pendingDirectiveSheet) { context in
            WorkerDirectiveSheet(context: context) { instruction in
                submitDirective(context: context, instruction: instruction)
            }
        }
        .alert(
            "Cancel \(pendingCancelConfirmation?.workerName ?? "worker")?",
            isPresented: cancelConfirmationBinding,
            presenting: pendingCancelConfirmation
        ) { task in
            Button("Cancel worker", role: .destructive) {
                store.cancelTask(id: task.id)
            }
            Button("Keep running", role: .cancel) { }
        } message: { task in
            Text(
                "Burin will write a cancellation marker so the pipeline stops at its next safe checkpoint. "
                + "The worker '\(task.workerName)' will be marked cancelled in the sidebar immediately."
            )
        }
    }

    private var cancelConfirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingCancelConfirmation != nil },
            set: { newValue in
                if !newValue { pendingCancelConfirmation = nil }
            }
        )
    }

    private var header: some View {
        FlowLayout(spacing: 8) {
            Text("Background sessions")
                .font(.burin(BurinFontSize.headline, weight: .semibold))
                .lineLimit(1)
            if store.activeTaskCount > 0 {
                statusPill(
                    text: String(localized: "\(store.activeTaskCount) active"),
                    tint: .orange
                )
            }
            if store.terminalFailureCount > 0 {
                statusPill(
                    text: String(localized: "\(store.terminalFailureCount) attention"),
                    tint: .red
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    private var taskList: some View {
        List(store.tasks, selection: selectionBinding) { task in
            BackgroundTaskRow(task: task)
                .tag(task.id)
                .sidebarRow(isSelected: store.selectedTask?.id == task.id)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }

    private var taskDetail: some View {
        Group {
            if let task = store.selectedTask {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        detailHeader(for: task)
                        controlsSection(for: task)
                        summarySection(for: task)
                        lineageSection(for: task)
                        if !task.directives.isEmpty {
                            directivesSection(for: task)
                        }
                        timelineSection(for: task)
                        if !task.artifacts.isEmpty {
                            artifactSection(for: task)
                        }
                    }
                    .padding(BurinSpacing.md)
                }
            } else {
                emptyDetailState
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "checklist")
                .font(.system(size: 26))
                .foregroundColor(.secondary.opacity(0.45))
            Text("No background sessions yet")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Text("Delegated workers will appear here with live status and history.")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, BurinSpacing.lg)
    }

    private var emptyDetailState: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 22))
                .foregroundColor(.secondary.opacity(0.45))
            Text("Select a task")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Text("Choose a task to inspect its timeline, result summary, and produced artifacts.")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func detailHeader(for task: BackgroundTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: task.statusIconName)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(task.statusTint)

                VStack(alignment: .leading, spacing: 4) {
                    Text(task.workerName)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    Text(task.task)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            FlowLayout(spacing: 6) {
                statusPill(text: task.statusLabel, tint: task.statusTint)
                if let artifactCount = task.artifactCount {
                    detailPill(
                        icon: "shippingbox",
                        text: String(localized: "\(artifactCount) artifact\(artifactCount == 1 ? "" : "s")")
                    )
                }
                if task.hasTranscript {
                    detailPill(icon: "text.bubble", text: String(localized: "Transcript"))
                }
                if !task.childTaskIDs.isEmpty {
                    detailPill(
                        icon: "square.stack.3d.up",
                        text: String(localized: "\(task.childTaskIDs.count) child")
                    )
                }
                if task.isResumable {
                    detailPill(icon: "arrow.uturn.right", text: String(localized: "Resumable"))
                }
                if task.pendingCancel {
                    detailPill(icon: "stop.circle", text: String(localized: "Cancel pending"))
                }
                if task.needsAttention {
                    detailPill(icon: "exclamationmark.circle.fill", text: String(localized: "Needs attention"))
                }
                if let elapsed = task.elapsed {
                    detailPill(icon: "clock", text: formatDuration(elapsed))
                }
            }

            childRunActions(for: task)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    @ViewBuilder
    private func childRunActions(for task: BackgroundTaskSnapshot) -> some View {
        if let childRunPath = task.childRunPath {
            HStack(spacing: 8) {
                Button("Open child run") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: childRunPath))
                }
                .buttonStyle(.plain)
                .plainButtonHover()

                Button("Reveal run") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: childRunPath)])
                }
                .buttonStyle(.plain)
                .plainButtonHover()
            }
            .font(.burin(BurinFontSize.body, weight: .medium))
            .foregroundColor(BurinColors.accent)
        }
    }

    private func summarySection(for task: BackgroundTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(String(localized: "Summary"))

            summaryRow(label: String(localized: "Task"), value: task.task)
            summaryRow(label: String(localized: "Status"), value: task.status.label)

            if let createdAt = task.createdAt {
                summaryRow(label: String(localized: "Created"), value: createdAt.formatted(date: .abbreviated, time: .standard))
            }
            if let startedAt = task.startedAt {
                summaryRow(label: String(localized: "Started"), value: startedAt.formatted(date: .abbreviated, time: .standard))
            }
            if let finishedAt = task.finishedAt {
                summaryRow(label: String(localized: "Finished"), value: finishedAt.formatted(date: .abbreviated, time: .standard))
            }
            if let errorText = task.errorText, !errorText.isEmpty {
                summaryRow(label: String(localized: "Error"), value: errorText)
            }
            if !task.summaryText.isEmpty && task.summaryText != task.task {
                summaryRow(label: String(localized: "Result"), value: task.summaryText)
            }
        }
    }

    private func lineageSection(for task: BackgroundTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(String(localized: "Lineage"))

            if let parentWorkerID = task.parentWorkerID,
               let parent = store.tasks.first(where: { $0.id == parentWorkerID }) {
                Button(action: { store.selectTask(id: parent.id) }, label: {
                    lineageRow(icon: "arrow.turn.up.left", title: String(localized: "Parent"), value: parent.workerName)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
            } else if let parentStageID = task.parentStageID {
                lineageRow(icon: "arrow.turn.up.left", title: String(localized: "Parent stage"), value: parentStageID)
            }

            if !task.childTaskIDs.isEmpty {
                ForEach(task.childTaskIDs, id: \.self) { childTaskID in
                    if let child = store.tasks.first(where: { $0.id == childTaskID }) {
                        Button(action: { store.selectTask(id: child.id) }, label: {
                            lineageRow(icon: "arrow.turn.down.right", title: String(localized: "Child"), value: child.workerName)
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                    }
                }
            }

            if task.parentWorkerID == nil && task.parentStageID == nil && task.childTaskIDs.isEmpty {
                Text("No lineage metadata recorded for this task.")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func timelineSection(for task: BackgroundTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(String(localized: "Timeline"))

            if task.events.isEmpty {
                Text("No timeline events persisted for this task.")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(task.events.sorted { ($0.timestamp ?? .distantFuture) < ($1.timestamp ?? .distantFuture) }) { event in
                        HStack(alignment: .top, spacing: 10) {
                            Circle()
                                .fill(event.status.tint)
                                .frame(width: 8, height: 8)
                                .padding(.top, 4)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(event.label)
                                        .font(.burin(BurinFontSize.body, weight: .semibold))
                                    Spacer()
                                    if let timestamp = event.timestamp {
                                        Text(timestamp.formatted(date: .omitted, time: .standard))
                                            .font(.burin(BurinFontSize.caption))
                                            .foregroundColor(.secondary)
                                    }
                                }
                                if let detail = event.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.burin(BurinFontSize.body))
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func artifactSection(for task: BackgroundTaskSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(String(localized: "Artifacts"))

            ForEach(task.artifacts) { artifact in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: artifactIcon(for: artifact.kind))
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(BurinColors.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(artifact.title)
                                .font(.burin(BurinFontSize.body, weight: .semibold))
                            Text(artifact.kind)
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }

                    if let preview = artifact.preview {
                        Text(preview)
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let command = artifact.command, !command.isEmpty {
                        artifactMetadataPill(icon: "terminal", text: command)
                    }

                    if !artifact.filePaths.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(artifact.filePaths, id: \.self) { path in
                                    Button(action: { openFile(path) }, label: {
                                        artifactMetadataPill(
                                            icon: "doc",
                                            text: URL(fileURLWithPath: path).lastPathComponent
                                        )
                                    })
                                    .buttonStyle(.plain)
                                    .plainButtonHover()
                                }
                            }
                        }
                    }
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
                .continuousCornerRadius(BurinCornerRadius.md)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
    }

    private func summaryRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func lineageRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.burin(BurinFontSize.body))
            }
            Spacer()
        }
    }

    private func statusPill(text: String, tint: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.caption, weight: .semibold))
            .foregroundColor(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func detailPill(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.burin(BurinFontSize.caption))
            Text(text)
                .font(.burin(BurinFontSize.caption, weight: .medium))
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func artifactMetadataPill(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.burin(BurinFontSize.caption))
            Text(text)
                .font(.burin(BurinFontSize.caption, weight: .medium))
                .lineLimit(1)
        }
        .foregroundColor(BurinColors.accent)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(BurinColors.accentWash)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func artifactIcon(for kind: String) -> String {
        switch kind {
        case "verify", "test":
            return "checkmark.seal"
        case "worker_result":
            return "sparkles.rectangle.stack"
        case "workspace_file":
            return "doc.text"
        case "plan":
            return "list.clipboard"
        case "summary", "analysis_note":
            return "text.alignleft"
        default:
            return "shippingbox"
        }
    }

    private func openFile(_ path: String) {
        NotificationCenter.default.post(
            name: .openFileInEditor,
            object: nil,
            userInfo: ["filePath": path, Notification.isFromPerson: true]
        )
    }

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { store.selectedTaskID },
            set: { newValue in
                if let newValue {
                    store.selectTask(id: newValue)
                }
            }
        )
    }
}

private struct BackgroundTaskRow: View {
    let task: BackgroundTaskSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: task.statusIconName)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(task.statusTint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.workerName)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(task.workerName)
                    Text(task.task)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Text(task.statusLabel)
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(task.statusTint)
                if let latest = task.latestTimestamp {
                    Text(relativeDateText(latest))
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
                if let artifactCount = task.artifactCount {
                    Text("\(artifactCount)")
                        .font(.burin(BurinFontSize.caption, weight: .semibold))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func relativeDateText(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

private extension BackgroundTaskSnapshot {
    var needsAttention: Bool {
        status == .running && awaitingStartedAt != nil
    }

    var statusTint: Color {
        needsAttention ? .orange : status.tint
    }

    var statusIconName: String {
        needsAttention ? "exclamationmark.circle.fill" : status.iconName
    }

    var statusLabel: String {
        needsAttention ? String(localized: "Needs attention") : status.label
    }
}

private extension BackgroundTaskStatus {
    var tint: Color {
        switch self {
        case .running:
            return .orange
        case .completed:
            return .green
        case .failed:
            return .red
        case .cancelled:
            return .secondary
        case .unknown:
            return .secondary
        }
    }

    var iconName: String {
        switch self {
        case .running:
            return "clock.badge"
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.octagon.fill"
        case .cancelled:
            return "slash.circle.fill"
        case .unknown:
            return "questionmark.circle"
        }
    }

    var label: String {
        switch self {
        case .running: return String(localized: "Running")
        case .completed: return String(localized: "Completed")
        case .failed: return String(localized: "Failed")
        case .cancelled: return String(localized: "Cancelled")
        case .unknown: return String(localized: "Unknown")
        }
    }
}

struct WorkerDirectiveSheetContext: Identifiable {
    let id = UUID()
    let task: BackgroundTaskSnapshot
    let kind: WorkerDirectiveKind
}

private struct WorkerDirectiveSheet: View {
    let context: WorkerDirectiveSheetContext
    var onSubmit: (String) -> Void

    @State private var instruction: String = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.md) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: context.kind.iconName)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(BurinColors.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.burin(BurinFontSize.headline, weight: .semibold))
                    Text(subtitle)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Original task")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(.secondary)
                Text(context.task.task)
                    .font(.burin(BurinFontSize.body))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
                    .continuousCornerRadius(BurinCornerRadius.sm)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(promptLabel)
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(.secondary)
                TextEditor(text: $instruction)
                    .font(.burin(BurinFontSize.body))
                    .padding(6)
                    .frame(minHeight: 110)
                    .background(Color(nsColor: .textBackgroundColor))
                    .continuousCornerRadius(BurinCornerRadius.sm)
                    .overlay(
                        RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                    )
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
                Button(submitTitle) {
                    onSubmit(instruction)
                    dismiss()
                }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(BurinSpacing.md)
        .frame(minWidth: 460, minHeight: 320)
    }

    private var title: String {
        switch context.kind {
        case .cancel: return String(localized: "Cancel \(context.task.workerName)")
        case .continue: return String(localized: "Continue \(context.task.workerName)")
        case .retask: return String(localized: "Retask from \(context.task.workerName)")
        }
    }

    private var subtitle: String {
        switch context.kind {
        case .cancel:
            return String(localized: "Optional reason — recorded in the worker's instruction history.")
        case .continue:
            return String(localized: "Resume this worker with a follow-up. The agent will reuse its existing context, transcript, and artifacts.")
        case .retask:
            return String(localized: "Spawn a related child worker that inherits this worker's context and lineage.")
        }
    }

    private var promptLabel: String {
        switch context.kind {
        case .cancel: return "Reason (optional)"
        case .continue: return "Follow-up instruction"
        case .retask: return "New task for the child worker"
        }
    }

    private var submitTitle: String {
        switch context.kind {
        case .cancel: return "Request cancellation"
        case .continue: return "Continue worker"
        case .retask: return "Spawn child worker"
        }
    }
}

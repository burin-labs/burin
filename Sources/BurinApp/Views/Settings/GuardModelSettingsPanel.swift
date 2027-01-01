import SwiftUI
import BurinCore

@MainActor
final class GuardModelSettingsStore: ObservableObject {
    @Published private(set) var snapshot: HarnGuardModelSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var operationModelID: String?
    @Published var message: String?

    private let manager = HarnGuardModelManager()

    func refreshIfNeeded(projectRoot: String) {
        guard snapshot == nil, !isLoading else { return }
        refresh(projectRoot: projectRoot)
    }

    func refresh(projectRoot: String) {
        isLoading = true
        message = nil
        Task {
            do {
                let next = try await manager.snapshot(projectRoot: normalized(projectRoot))
                applySnapshot(next, projectRoot: projectRoot)
            } catch {
                message = error.localizedDescription
            }
            isLoading = false
        }
    }

    func remove(model: HarnGuardModelInfo, projectRoot: String) {
        operationModelID = model.id
        message = "Removing \(model.displayName)."
        Task {
            do {
                let result = try await manager.remove(modelID: model.id, projectRoot: normalized(projectRoot))
                message = result.output.isEmpty ? "Removed \(model.displayName)." : result.output
                let next = try await manager.snapshot(projectRoot: normalized(projectRoot))
                applySnapshot(next, projectRoot: projectRoot)
            } catch {
                message = error.localizedDescription
            }
            operationModelID = nil
        }
    }

    func verify(projectRoot: String) {
        operationModelID = "__verify__"
        message = "Verifying installed guard models."
        Task {
            do {
                let result = try await manager.verify(projectRoot: normalized(projectRoot))
                message = result.output.isEmpty ? "Installed guard models verified." : result.output
                let next = try await manager.snapshot(projectRoot: normalized(projectRoot))
                applySnapshot(next, projectRoot: projectRoot)
            } catch {
                message = error.localizedDescription
            }
            operationModelID = nil
        }
    }

    private func applySnapshot(_ next: HarnGuardModelSnapshot, projectRoot: String) {
        snapshot = next
    }

    private func normalized(_ projectRoot: String) -> String? {
        let trimmed = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct GuardModelSettingsPanel: View {
    @ObservedObject var store: GuardModelSettingsStore
    let projectRoot: String

    private var models: [HarnGuardModelInfo] {
        store.snapshot?.models ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(SettingsRow.protectionModels.title)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Text(SettingsRow.protectionModels.help)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                }

                Spacer()

                Button(action: { store.refresh(projectRoot: projectRoot) }, label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                })
                .controlSize(.small)
                .disabled(store.isLoading || store.operationModelID != nil)
            }

            if store.isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading guard catalog")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(models) { model in
                        guardModelRow(model)
                    }
                }
            }

            if let message = store.message, !message.isEmpty {
                Text(message)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(message.localizedCaseInsensitiveContains("exited with status") ? BurinColors.danger : BurinColors.textMuted)
                    .textSelection(.enabled)
                    .lineLimit(6)
            }
        }
        .onAppear {
            store.refreshIfNeeded(projectRoot: projectRoot)
        }
        .onChange(of: projectRoot) { _, newValue in
            store.refresh(projectRoot: newValue)
        }
    }

    private func guardModelRow(_ model: HarnGuardModelInfo) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.displayName)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                    if model.isDefault {
                        Text("default")
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(BurinColors.textMuted)
                    }
                    if model.isGated {
                        Text("gated")
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(BurinColors.warning)
                    }
                }

                Text(model.id)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .foregroundColor(BurinColors.textMuted)

                HStack(spacing: 8) {
                    Text(model.licenseId)
                    if let size = model.estimatedSizeBytes {
                        Text(formatBytes(size))
                    }
                    Text(statusLabel(model))
                        .foregroundColor(statusColor(model))
                }
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)

                if let detail = model.detail, !detail.isEmpty {
                    Text(CatalogCopyL10n.text(detail))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                        .lineLimit(2)
                }
            }

            Spacer()

            HStack(spacing: 6) {
                // No model can be added: chats run on Burin's own program,
                // which doesn't include them.
                if model.isInstalled {
                    Button(action: { store.verify(projectRoot: projectRoot) }, label: {
                        Label("Verify", systemImage: "checkmark.shield")
                    })
                    Button(action: { store.remove(model: model, projectRoot: projectRoot) }, label: {
                        Label("Remove", systemImage: "trash")
                    })
                }
            }
            .controlSize(.small)
            .disabled(store.operationModelID != nil)
        }
    }

    private func statusLabel(_ model: HarnGuardModelInfo) -> String {
        switch model.integrity {
        case .ok:
            return String(localized: "installed, verified")
        case .failed:
            return String(localized: "installed, failed verification")
        case .unknown:
            return model.isInstalled ? String(localized: "installed") : String(localized: "not installed")
        case .notInstalled:
            return String(localized: "not installed")
        }
    }

    private func statusColor(_ model: HarnGuardModelInfo) -> Color {
        switch model.integrity {
        case .ok:
            return BurinColors.success
        case .failed:
            return BurinColors.danger
        case .unknown:
            return model.isInstalled ? BurinColors.warning : BurinColors.textMuted
        case .notInstalled:
            return BurinColors.textMuted
        }
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

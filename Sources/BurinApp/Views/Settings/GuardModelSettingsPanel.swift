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

    func install(model: HarnGuardModelInfo, projectRoot: String) {
        operationModelID = model.id
        message = "Installing \(model.displayName) \(formattedSizePhrase(model.estimatedSizeBytes))"
        Task {
            do {
                let result = try await manager.install(modelID: model.id, projectRoot: normalized(projectRoot))
                message = result.output.isEmpty ? "Installed \(model.displayName)." : result.output
                let next = try await manager.snapshot(projectRoot: normalized(projectRoot))
                applySnapshot(next, projectRoot: projectRoot)
            } catch {
                message = error.localizedDescription
            }
            operationModelID = nil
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
        HarnGuardModelSnapshotCache.store(next, projectRoot: normalized(projectRoot))
    }

    private func normalized(_ projectRoot: String) -> String? {
        let trimmed = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct GuardModelSettingsPanel: View {
    @ObservedObject var store: GuardModelSettingsStore
    let projectRoot: String

    @AppStorage(SecurityDetectionMode.guardModelDefaultsKey)
    private var selectedGuardModelID = HarnGuardModelManager.recommendedModelID

    @State private var installConfirmation: HarnGuardModelInfo?

    private var models: [HarnGuardModelInfo] {
        store.snapshot?.models ?? []
    }

    private var neuralRuntimeFeatureEnabled: Bool {
        FeatureFlags.shared.variant("security.guard_neural_runtime", fallback: "off").isOn
    }

    private var neuralCompanionPresent: Bool {
        HarnVMBridge.findGuardNeuralCompanion() != nil
    }

    private var availability: HarnGuardModelAvailability {
        HarnGuardModelAvailability.resolve(
            preferredModelID: selectedGuardModelID,
            models: models,
            neuralRuntimeFeatureEnabled: neuralRuntimeFeatureEnabled,
            neuralCompanionPresent: neuralCompanionPresent
        )
    }

    private var runtimeState: (label: String, color: Color) {
        switch availability.neuralRuntime {
        case .featureFlagOff:
            return (String(localized: "Model checking is turned off"), BurinColors.textMuted)
        case .companionMissing:
            return (String(localized: "Model checking isn't included in this build"), BurinColors.warning)
        case .available:
            return (String(localized: "Model checking is ready"), BurinColors.success)
        }
    }

    private var activeModelPickerEnabled: Bool {
        !availability.selectableModels.isEmpty && availability.isNeuralRuntimeUsable
    }

    /// Sentinel so the active picker can show `None` when preference is not runnable.
    private static let noneActiveModelTag = "__burin_guard_active_none__"

    private var activePickerSelection: Binding<String> {
        Binding(
            get: { availability.effectiveActiveModelID ?? Self.noneActiveModelTag },
            set: { newValue in
                guard newValue != Self.noneActiveModelTag else { return }
                selectedGuardModelID = newValue
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(SettingsRow.protectionModels.title)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Text(SettingsRow.protectionModels.help)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.accent.opacity(0.7))
                }

                Spacer()

                Button(action: { store.refresh(projectRoot: projectRoot) }, label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                })
                .controlSize(.small)
                .disabled(store.isLoading || store.operationModelID != nil)
            }

            HStack(spacing: 8) {
                Text(runtimeState.label)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(runtimeState.color)

                if let stateDirectory = store.snapshot?.stateDirectory {
                    Text(stateDirectory)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            activeModelRow

            // Always offer the preference picker so a different catalog/gated
            // model can be designated before install without changing Active.
            preferredModelRow

            Text(NSLocalizedString(availability.fallbackProtectionSummary, comment: "Guard runtime availability"))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.accent.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)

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
        .confirmationDialog(
            "Install guard model?",
            isPresented: installConfirmationPresented,
            titleVisibility: .visible
        ) {
            if let model = installConfirmation {
                Button("Accept \(model.licenseId) and Install") {
                    store.install(model: model, projectRoot: projectRoot)
                    installConfirmation = nil
                }
            }
            Button("Cancel", role: .cancel) {
                installConfirmation = nil
            }
        } message: {
            if let model = installConfirmation {
                Text(installConfirmationMessage(model))
            }
        }
    }

    @ViewBuilder
    private var activeModelRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Active model")
                .font(.burin(BurinFontSize.label, weight: .medium))

            if activeModelPickerEnabled {
                Picker("Active model", selection: activePickerSelection) {
                    if availability.effectiveActiveModelID == nil {
                        Text("None").tag(Self.noneActiveModelTag)
                    }
                    ForEach(availability.selectableModels) { model in
                        Text(modelPickerLabel(model)).tag(model.id)
                    }
                }
                .pickerStyle(.menu)
                .settingsPicker()
            } else {
                Text("None")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(BurinColors.textMuted)
            }
        }
    }

    @ViewBuilder
    private var preferredModelRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Preferred model after installation")
                .font(.burin(BurinFontSize.label, weight: .medium))

            Picker("Preferred model after installation", selection: $selectedGuardModelID) {
                ForEach(models) { model in
                    Text(preferredPickerLabel(model)).tag(model.id)
                }
                if !models.contains(where: { $0.id == selectedGuardModelID }) {
                    Text(selectedGuardModelID).tag(selectedGuardModelID)
                }
            }
            .pickerStyle(.menu)
            .settingsPicker()
        }
    }

    private var installConfirmationPresented: Binding<Bool> {
        Binding(
            get: { installConfirmation != nil },
            set: { isPresented in
                if !isPresented {
                    installConfirmation = nil
                }
            }
        )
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
                        .foregroundColor(BurinColors.accent.opacity(0.7))
                        .lineLimit(2)
                }
            }

            Spacer()

            HStack(spacing: 6) {
                if model.isInstalled {
                    Button(action: { store.verify(projectRoot: projectRoot) }, label: {
                        Label("Verify", systemImage: "checkmark.shield")
                    })
                    Button(action: { store.remove(model: model, projectRoot: projectRoot) }, label: {
                        Label("Remove", systemImage: "trash")
                    })
                } else {
                    Button(action: { installConfirmation = model }, label: {
                        Label("Install", systemImage: "arrow.down.circle")
                    })
                }
            }
            .controlSize(.small)
            .disabled(store.operationModelID != nil)
        }
    }

    private func modelPickerLabel(_ model: HarnGuardModelInfo) -> String {
        String(localized: "\(model.displayName) (installed, verified)")
    }

    private func preferredPickerLabel(_ model: HarnGuardModelInfo) -> String {
        if model.isInstalled {
            switch model.integrity {
            case .ok:
                return String(localized: "\(model.displayName) (installed, verified)")
            case .failed:
                return String(localized: "\(model.displayName) (installed, failed verification)")
            case .unknown:
                return String(localized: "\(model.displayName) (installed)")
            case .notInstalled:
                return String(localized: "\(model.displayName) (not installed)")
            }
        }
        if model.isGated {
            return String(localized: "\(model.displayName) (not installed, gated)")
        }
        return String(localized: "\(model.displayName) (not installed)")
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

    private func installConfirmationMessage(_ model: HarnGuardModelInfo) -> String {
        let size = model.estimatedSizeBytes.map(formatBytes) ?? "model files"
        if model.isGated {
            return "This downloads \(size) after you have access to \(model.licenseId) terms."
        }
        return "This downloads \(size) under the \(model.licenseId) license."
    }
}

private func formattedSizePhrase(_ bytes: Int64?) -> String {
    guard let bytes else { return "" }
    return "(\(formatBytes(bytes)))"
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

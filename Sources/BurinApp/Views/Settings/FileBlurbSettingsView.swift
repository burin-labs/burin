import BurinCore
import SwiftUI

struct FileBlurbSettingsView: View {
    @State private var settings = FileBlurbSettings.load()
    @State private var modelDraft = ""
    @State private var saveProblem: String?
    @State private var runReason: String?
    @FocusState private var modelFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRegistry.fileTreeCaptions.title)
                .font(.headline)
                .foregroundColor(BurinColors.accent)
            Text("Descriptions written in your repository appear automatically. You can let a model fill the gaps within a daily limit for each project.")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)

            SettingsToggle(.fileCaptionModel, isOn: binding(\.enabled))

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Model")
                    Spacer()
                    TextField("auto", text: $modelDraft)
                        .textFieldStyle(.burin)
                        .frame(width: 220)
                        .accessibilityLabel("Caption model")
                        .focused($modelFieldFocused)
                        .onSubmit(commitModelDraft)
                }
                Text("Auto tries a model on this Mac first, then a low-cost cloud model.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Stepper(value: binding(\.dailySpendCapUSD), in: 0...10, step: 0.05) {
                    Text("Daily cloud limit per project: \(settings.dailySpendCapUSD, format: .currency(code: "USD"))")
                }
                Stepper(value: binding(\.maxPathsPerPass), in: 1...128) {
                    Text("Model items per pass: \(settings.maxPathsPerPass)")
                }
            }
            .disabled(!settings.enabled)
            .opacity(settings.enabled ? 1 : 0.5)

            Stepper(value: binding(\.rescanIntervalSeconds), in: 60...86_400, step: 900) {
                Text("Recheck repository captions every \(settings.rescanIntervalSeconds / 60) minutes")
            }

            if let saveProblem {
                Text(saveProblem).font(.caption).foregroundColor(BurinColors.warning)
            }
            if let runReason, let explanation = Self.explanation(for: runReason) {
                Text(explanation).font(.caption).foregroundColor(.secondary)
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRegistry.fileTreeCaptions)
        .onAppear {
            settings = FileBlurbSettings.load()
            modelDraft = settings.model
            runReason = FileBlurbStatus.reason
        }
        .onChange(of: modelFieldFocused) { _, focused in
            if !focused { commitModelDraft() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fileBlurbGenerationStatusChanged)) { _ in
            runReason = FileBlurbStatus.reason
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<FileBlurbSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { newValue in
                do {
                    settings = try FileBlurbSettings.update { $0[keyPath: keyPath] = newValue }
                    saveProblem = nil
                    NotificationCenter.default.post(name: .fileBlurbSettingsChanged, object: nil)
                } catch {
                    settings = FileBlurbSettings.load()
                    saveProblem = "Could not save caption settings. Check that your Burin settings file is writable."
                }
            }
        )
    }

    private func commitModelDraft() {
        let normalized = modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != settings.model else {
            modelDraft = settings.model
            return
        }
        modelDraft = normalized
        binding(\.model).wrappedValue = normalized
    }

    private static func explanation(for reason: String) -> String? {
        switch reason {
        case "off": return "Model captions are off. Repository descriptions still appear."
        case "model_unavailable": return "No available local model or cloud allowance. File names and paths remain visible."
        case "repository_unavailable": return "Repository descriptions could not be read. File names and paths remain visible."
        case "usage_unavailable": return "Usage tracking is unavailable, so model captions are paused."
        case "provider_failed", "generation_unavailable":
            return "Caption generation could not finish. File names and paths remain visible."
        default: return nil
        }
    }
}

extension Notification.Name {
    static let fileBlurbSettingsChanged = Notification.Name("burin.fileBlurbSettingsChanged")
    static let fileBlurbGenerationStatusChanged = Notification.Name("burin.fileBlurbGenerationStatusChanged")
}

//
//  SettingsStrings+Editor.swift
//  burin
//

import Foundation

enum SettingsL10n {
    enum Model {
        static let llmModel = String(localized: "LLM model")
        static let provider = String(localized: "Provider")
        static let modelProvider = String(localized: "Model provider")
        static func unavailableForProvider(_ provider: String) -> String {
            String(localized: "Unavailable for \(provider)")
        }
        static func switchProviderToUse(_ provider: String) -> String {
            String(localized: "Switch provider to \(provider) to use this variant")
        }
        static func notAvailableForProvider(_ provider: String) -> String {
            String(localized: "Not available for \(provider)")
        }
        static let openWeight = String(localized: "Open-weight")
        static let openRouter = String(localized: "OpenRouter")
        static let ollamaLocal = String(localized: "Ollama (local)")
        static let localServer = String(localized: "Local server")
        static let mlxLocal = String(localized: "MLX (Apple Silicon)")
        static let mlxInstallHint = String(localized: "First-time setup: scripts/install-mlx-server.sh — pulls Qwen3.6 35B-A3B (4-bit MLX) into ~/models/qwen3.6-35b-a3b-mlx")
        static let mlxStartHint = String(localized: "Launch: scripts/local-mlx-qwen36-27b.sh start (port 8002). Set BURIN_AUTO_START_MLX=1 to auto-launch on first chat.")
        static let tools = String(localized: "tools")
        static let changingModelHint = String(localized: "Changing the model takes effect on the next conversation.")
        static let modelScopeHint = String(localized: "This model choice and saved API keys are shared with the Burin terminal and headless runs on this Mac.")
        static func modelSelectionSaveFailed(_ error: String) -> String {
            String(localized: "This model is active, but Burin couldn't save it for future sessions: \(error)")
        }
        static func retiredModel(_ model: String) -> String {
            String(localized: "\(model) is retired and cannot be selected for new conversations.")
        }
        static func retiredModelSuccessor(_ model: String) -> String {
            String(localized: "Use \(model) instead.")
        }
        static let retiredModelsHint = String(localized: "Saved choices remain visible. Retired models cannot be selected or used for new conversations.")
        // Data handling. Three facts live here and the copy keeps them apart:
        // what Burin Labs does, the data posture Burin's requests carry, and
        // what the selected model's provider publishes. The posture and the
        // model's answer are Harn's admission preview for the selected route,
        // never a value restated here.
        static let dataHandlingTitle = String(localized: "How your data is used")
        static let dataHandlingBurinPromise = String(localized: "Burin Labs does not train on your data.")
        static let dataHandlingPostureDefault = String(localized: "Requests carry no retention or training preference, so what happens to your prompts is set by the provider you chose. What it publishes is below.")
        static let dataHandlingPostureStrictest = String(localized: "Requests ask for the strictest data handling the provider offers, using every retention and training control it publishes. What it publishes is below.")
        static let dataHandlingPostureUnread = String(localized: "Burin could not read the data posture its requests carry. What the provider publishes is below.")
        static let dataHandlingPostureUnreadable = String(localized: "Burin's privacy settings could not be read, so model requests are refused until they are repaired. What the provider publishes is below.")
        static let dataHandlingPostureRefuses = String(localized: "This posture refuses the selected model: the catalog records that it trains on API traffic and it offers no control to stop that. Choose another model to send requests.")
        static func dataHandlingRouteTrains(_ model: String) -> String {
            String(localized: "\(model) is a route its provider trains on.")
        }
        static func dataHandlingRouteDoesNotTrain(_ model: String) -> String {
            String(localized: "\(model) is a route its provider does not train on.")
        }
        static func dataHandlingRouteUnspecified(_ model: String) -> String {
            String(localized: "The provider publishes no answer about training on \(model).")
        }
        static func dataHandlingTrains(_ provider: String) -> String {
            String(localized: "\(provider) publishes that it trains on API traffic.")
        }
        static func dataHandlingDoesNotTrain(_ provider: String) -> String {
            String(localized: "\(provider) publishes that it does not train on API traffic.")
        }
        static func dataHandlingUnspecified(_ provider: String) -> String {
            String(localized: "\(provider) publishes no answer about training on API traffic.")
        }
        static func dataHandlingUnresearched(_ provider: String) -> String {
            String(localized: "Burin has not researched what \(provider) does with API traffic. Check that provider's own privacy policy.")
        }
        static func dataHandlingCheckedOn(_ date: String) -> String {
            String(localized: "Read from the provider's own documentation on \(date).")
        }
        static let dataHandlingSourceLink = String(localized: "Provider's privacy terms")

        static let smartModelRouting = String(localized: "Smart model routing")
        static let smartModelRoutingHelp = String(localized: "Automatically use cheaper models for simple tasks like explanations and summaries.")
        static let cheapModel = String(localized: "Cheap model:")
        static let expensiveModel = String(localized: "Expensive model:")
        static let routingCriteria = String(localized: "Routing criteria:")
        static let cheapCriteria = String(localized: "Cheap: short questions, \"explain\", \"what is\", summaries, commit messages")
        static let expensiveCriteria = String(localized: "Expensive: \"implement\", \"refactor\", \"fix\", code blocks, @-mentions, multi-step")
    }

    enum EditorSettings {
        static let editorProfile = String(localized: "Editor profile")
        static let editorProfileHelp = String(localized: "Choose a preset that controls which editor features are visible by default. You can override individual features below.")
        static let editorFeatures = String(localized: "Editor features")
        static let resetToProfileDefaults = String(localized: "Reset to profile defaults")
        static let editorFeaturesHelp = String(localized: "Toggle individual features on or off. Changes override the selected profile.")
        static let custom = String(localized: "custom")
        static let recoveryCopies = String(localized: "Recovery copies")
        static let recoveryCopiesHelp = String(localized: "Keep unsaved changes for recovery. Save writes your original files.")
        static let keepRecoveryCopies = String(localized: "Keep recovery copies")
        static let saveTrigger = String(localized: "Update copies")
        static let interval = String(localized: "Interval")
    }

    enum Formatter {
        static let formatOnSave = String(localized: "Format on save")
        static let formatFilesOnSave = String(localized: "Format files on save")
        static let formatFilesOnSaveHelp = String(localized: "Automatically run the configured formatter when you save a file (Cmd+S).")
        static let autoCloseBrackets = String(localized: "Auto-close brackets and quotes")
        static let autoCloseBracketsHelp = String(localized: "Automatically insert closing ), ], }, \", ', ` when typing opening characters.")
        static let trimWhitespace = String(localized: "Trim trailing whitespace")
        static let trimWhitespaceHelp = String(localized: "Remove trailing spaces and tabs from every line when saving.")
        static let indentation = String(localized: "Indentation")
        static let autoDetectIndentation = String(localized: "Auto-detect indentation")
        static let autoDetectIndentationHelp = String(localized: "Detect tabs vs. spaces and indent size from the file content.")
        static let insertSpaces = String(localized: "Insert spaces")
        static let tabSize = String(localized: "Tab size:")
        static let indentationFallbackHelp = String(localized: "When auto-detect is on, these are used as fallbacks for new or empty files.")
        static let languageFormatters = String(localized: "Language formatters")
        static let languageFormattersWarning = String(localized: "These commands run on your files when you save. Verify the resolved paths below are trusted.")
        static let addLanguage = String(localized: "Add language")
        static let off = String(localized: "off")
        static let resetToDefault = String(localized: "Reset to default")
        static func found(_ path: String) -> String { String(localized: "Found: \(path)") }
        static func notFoundOnPath(_ command: String) -> String { String(localized: "\(command) not found on PATH") }
        static func notFound(_ command: String) -> String { String(localized: "\(command) not found") }
    }

    enum AppearanceSettings {
        static let appearance = String(localized: "Appearance")
        static let appearanceMode = String(localized: "Appearance mode:")
        static let colorTheme = String(localized: "Color theme:")
        static let terminalTheme = String(localized: "Terminal theme:")
        static let sessionTranscriptFormat = String(localized: "Session transcript format:")
        static let followEditor = String(localized: "Follow editor")
        static let alwaysDark = String(localized: "Always dark")
        static let alwaysLight = String(localized: "Always light")
        static let panelLayout = String(localized: "Panel layout")
        static let fileTreePosition = String(localized: "File tree position:")
        static let left = String(localized: "Left")
        static let right = String(localized: "Right")
        static let aiPanelPosition = String(localized: "AI panel position:")
        static let font = String(localized: "Font")
        static let editorFont = String(localized: "Editor font:")
        static let systemMonospaced = String(localized: "System monospaced")
        static let jetBrainsNerd = String(localized: "JetBrains Mono Nerd Font")
        static let uiFont = String(localized: "UI font:")
        static let size = String(localized: "Size:")
        static let fontPreview = String(localized: "The quick brown fox jumps over the lazy dog. 0123456789 {} [] () => ->")
        // Custom theme import/export
        static let customThemes = String(localized: "Custom themes")
        static let customThemesHelp = String(localized: "Import community theme JSON files or share your own. Imported themes are stored under ~/.burin/themes/ and persist across launches.")
        static let importTheme = String(localized: "Import theme...")
        static let exportTheme = String(localized: "Export theme...")
        static let noCustomThemes = String(localized: "No custom themes imported yet.")
        static let apply = String(localized: "Apply")
        static let deactivate = String(localized: "Deactivate")
        static let activeBadge = String(localized: "Active")
        static let removeTheme = String(localized: "Remove theme")
    }
}

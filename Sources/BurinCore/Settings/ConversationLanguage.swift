//
//  ConversationLanguage.swift
//  BurinCore
//
//  User-facing language preference for the agent conversation surface.
//  Distinct from `lib/lang/` (programming-language profiles) and from the
//  ConfigurationLanguage enum in editor-side code.
//

import Foundation

/// The language the agent should use when conversing with the user.
///
/// The pipeline receives it as `pipeline_input.user_language`, carrying
/// the BCP-47 `code` (e.g. `fr`, `zh-Hans`). `system` is resolved to the
/// host's preferred language first so the Harn pipeline never sees the
/// sentinel.
public enum ConversationLanguage: String, CaseIterable, Sendable, Codable {
    case system
    case english
    case french
    case spanish
    case german
    case italian
    case portuguese
    case japanese
    case korean
    case simplifiedChinese
    case traditionalChinese
    case russian

    /// BCP-47 language code sent as `pipeline_input.user_language.code` to the Harn
    /// pipeline. `system` falls back to the host locale at write time, so
    /// this returns the canonical English code as a default.
    public var code: String {
        switch self {
        case .system: return "en"
        case .english: return "en"
        case .french: return "fr"
        case .spanish: return "es"
        case .german: return "de"
        case .italian: return "it"
        case .portuguese: return "pt"
        case .japanese: return "ja"
        case .korean: return "ko"
        case .simplifiedChinese: return "zh-Hans"
        case .traditionalChinese: return "zh-Hant"
        case .russian: return "ru"
        }
    }

    /// English display name shown in language pickers.
    public var displayName: String {
        switch self {
        case .system: return "System default"
        case .english: return "English"
        case .french: return "French"
        case .spanish: return "Spanish"
        case .german: return "German"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .simplifiedChinese: return "Simplified Chinese"
        case .traditionalChinese: return "Traditional Chinese"
        case .russian: return "Russian"
        }
    }

    /// Endonym — the language's own name for itself. Used in the picker
    /// so a French-only speaker can recognize their language.
    public var nativeName: String {
        switch self {
        case .system: return "System default"
        case .english: return "English"
        case .french: return "Français"
        case .spanish: return "Español"
        case .german: return "Deutsch"
        case .italian: return "Italiano"
        case .portuguese: return "Português"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        case .russian: return "Русский"
        }
    }

    /// Resolve `.system` to a concrete language via the supplied locale
    /// list. Falls back to `.english` when nothing matches.
    public static func resolved(
        from preference: ConversationLanguage,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> ConversationLanguage {
        guard preference == .system else { return preference }
        for raw in preferredLanguages {
            if let match = ConversationLanguage.matching(localeIdentifier: raw) {
                return match
            }
        }
        return .english
    }

    /// Map a locale identifier (e.g. `fr-CA`, `zh-Hant-TW`) to the
    /// closest supported `ConversationLanguage`. Returns nil when nothing
    /// reasonable lines up.
    public static func matching(localeIdentifier: String) -> ConversationLanguage? {
        let locale = Locale(identifier: localeIdentifier.replacingOccurrences(of: "_", with: "-"))
        let language = locale.language
        if language.languageCode?.identifier == "zh" {
            if let script = language.script?.identifier {
                switch script {
                case "Hans": return .simplifiedChinese
                case "Hant": return .traditionalChinese
                default: return nil
                }
            }
            return ["TW", "HK", "MO"].contains(language.region?.identifier ?? "")
                ? .traditionalChinese : .simplifiedChinese
        }
        switch language.languageCode?.identifier {
        case "en": return .english
        case "fr": return .french
        case "es": return .spanish
        case "de": return .german
        case "it": return .italian
        case "pt": return .portuguese
        case "ja": return .japanese
        case "ko": return .korean
        case "ru": return .russian
        default: return nil
        }
    }

    /// English-language name the LLM should use when generating its
    /// response. The system-prompt directive reads better with the
    /// English form ("Respond in French.") than the endonym
    /// ("Respond in Français.") since the surrounding directive is in
    /// English and models trained on English-language instructions
    /// follow it more reliably.
    public var promptInstructionName: String {
        self == .system ? Self.english.displayName : displayName
    }

    /// `pipeline_input.user_language` for a resolved preference; English sends none
    /// so the default prompt stays byte-for-byte unchanged.
    public var pipelineInputValue: HarnValue? {
        guard self != .english, self != .system else { return nil }
        return .dict(["code": .string(code), "name": .string(promptInstructionName)])
    }
}

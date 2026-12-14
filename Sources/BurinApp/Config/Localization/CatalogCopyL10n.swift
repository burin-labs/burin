import Foundation
import BurinCore

/// Catalog prose is canonical data; only its native presentation is translated.
enum CatalogCopyL10n {
    static func text(_ source: String) -> String {
        NSLocalizedString(source, comment: "Canonical model catalog copy")
    }

    static func valueLabel(_ value: ProviderRegistry.ModelFamilyValue, kind: String) -> String {
        kind == "model" ? value.label : text(value.label)
    }
}

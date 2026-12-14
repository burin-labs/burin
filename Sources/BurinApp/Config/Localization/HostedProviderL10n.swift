import Foundation
import BurinCore

/// Rust owns disclosure copy; native presentation resolves it through Bundle.main.
enum HostedProviderL10n {
    static func suggestedModelDisclosure(provider: String, hasOtherProviders: Bool) -> String {
        let destination = render(HostCoreDefaults.suggestedModelDisclosure(provider: "%@"), names: [provider])
        guard hasOtherProviders else { return destination }
        let automatic = HostCoreDefaults.automaticRoutingDisclosure()
        return destination + " " + NSLocalizedString(automatic, comment: "Hosted provider disclosure")
    }

    static func addedNotice(_ names: [String]) -> String {
        render(HostCoreDefaults.addedHostedProviderNotice(["%@"]), names: names)
    }

    private static func render(_ template: String, names: [String]) -> String {
        String(format: NSLocalizedString(template, comment: "Hosted provider disclosure"), names.joined(separator: ", "))
    }
}

import Foundation
import Combine
import BurinCore

@MainActor
final class CommandAllowlistStore: ObservableObject {
    static let shared = CommandAllowlistStore()

    @Published var allowedCommands: [String] {
        didSet { defaults.set(allowedCommands, forKey: HarnHostServer.commandAllowlistDefaultsKey) }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        allowedCommands = defaults.stringArray(forKey: HarnHostServer.commandAllowlistDefaultsKey) ?? []
    }

    func resetToDefaults() {
        allowedCommands = []
    }
}

import Foundation
import BurinCore
import BurinHostCoreBindings

extension ConversationManager {
    func configureSessionInputs(on context: AgentContext) -> HostSessionInputs {
        let storage = sessionInputs.storage
        context.sessionInputs = storage
        context.onSessionInputsChanged = { [weak controller = sessionInputs] in
            Task { @MainActor in
                guard let controller, controller.storage === storage else { return }
                controller.refresh()
            }
        }
        context.onSessionInputRequested = { [weak controller = sessionInputs] name in
            Task { @MainActor in
                guard let controller, controller.storage === storage else { return }
                controller.requestedName = name
            }
        }
        return storage
    }
}

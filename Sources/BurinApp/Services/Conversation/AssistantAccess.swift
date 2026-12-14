import Foundation
import BurinCore

enum AssistantAccess: String, CaseIterable {
    case automatic = "automatic"
    case readOnly = "read_only"
    case plan = "plan"

    init(mode: ChatMode) {
        switch mode {
        case .agent: self = .automatic
        case .ask, .research: self = .readOnly
        case .plan, .architect: self = .plan
        }
    }

    var title: String {
        switch self {
        case .automatic: return String(localized: "Automatic")
        case .readOnly: return String(localized: "Read only")
        case .plan: return String(localized: "Plan")
        }
    }

    var detail: String {
        switch self {
        case .automatic: return "Answer, run, or edit what you ask for."
        case .readOnly: return "Inspect and answer without changing files."
        case .plan: return "Prepare a plan without changing files."
        }
    }

    var mode: ChatMode {
        switch self {
        case .automatic: return .agent
        case .readOnly: return .ask
        case .plan: return .plan
        }
    }
}

/// A plan the host hands the pipeline with a turn. It rides the typed pipeline
/// input; the turn's own message stays the person's words or a plain line.
enum PlanHandoff: Equatable {
    /// The person approved this plan; the turn executes it.
    case approved(HarnValue)
    /// The person wants this plan revised as the turn's message asks.
    case revision(HarnValue)

    var inputField: (key: String, value: HarnValue) {
        switch self {
        case .approved(let plan): ("approved_plan_document", plan)
        case .revision(let plan): ("revise_plan_document", plan)
        }
    }
}

struct AcceptedAssistantTurn {
    enum Authority: String {
        case automatic
        case readOnly = "read_only"
        case plan
        case write
    }

    let mode: ChatMode
    let authority: Authority
    let approvedPlan: Bool
    let planHandoff: PlanHandoff?
    let task: String
    let generation: UUID

    init(mode: ChatMode, task: String, generation: UUID, approvedPlan: Bool = false, planHandoff: PlanHandoff? = nil) {
        self.mode = mode
        self.task = task
        self.generation = generation
        self.approvedPlan = approvedPlan
        self.planHandoff = planHandoff
        if approvedPlan {
            authority = .write
        } else {
            switch AssistantAccess(mode: mode) {
            case .automatic: authority = .automatic
            case .readOnly: authority = .readOnly
            case .plan: authority = .plan
            }
        }
    }
}

extension ConversationManager {
    var assistantAccess: AssistantAccess { AssistantAccess(mode: executionChatMode) }

    var assistantAccessTitle: String {
        currentAcceptedAssistantTurn?.approvedPlan == true ? "Approved edits" : assistantAccess.title
    }

    var assistantAccessDetail: String {
        currentAcceptedAssistantTurn?.approvedPlan == true
            ? "Editing is approved for this turn."
            : assistantAccess.detail
    }

    var canChangeAssistantAccess: Bool { !isProcessing && !admittingTurn }

    func setAssistantAccess(_ access: AssistantAccess) {
        guard canChangeAssistantAccess else { return }
        chatMode = access.mode
    }

    var executionChatMode: ChatMode {
        currentAcceptedAssistantTurn?.mode ?? chatMode
    }

    var currentAcceptedAssistantTurn: AcceptedAssistantTurn? {
        guard isProcessing || admittingTurn,
              acceptedAssistantTurn?.generation == executionGeneration else { return nil }
        return acceptedAssistantTurn
    }

    func acceptAssistantTurn(task: String) {
        acceptedAssistantTurn = AcceptedAssistantTurn(
            mode: chatMode, task: task, generation: executionGeneration, approvedPlan: pendingPlanApproval,
            planHandoff: pendingPlanHandoff
        )
        pendingPlanApproval = false
        pendingPlanHandoff = nil
    }
}

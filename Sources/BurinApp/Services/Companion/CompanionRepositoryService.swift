import Foundation
import BurinCompanionKit
import BurinCore

@MainActor
enum CompanionRepositoryService {
    private struct Output: Decodable {
        let repository: String?
        let headSHA: String?
        let branch: String?
        let dirty: Bool?
        let pullRequests: [CompanionRepositoryStatus.PullRequest]
        let checks: CompanionRepositoryStatus.Checks?
        let error: String?
    }

    static func read(_ request: CompanionRepositoryRequest, conversation: ConversationManager) async -> CompanionRepositoryStatus {
        do {
            let runner = LightweightPipelineRunner(projectRoot: conversation.projectRoot)
            guard let text = try? await runner.run(pipeline: "companion/repository-status", timeout: 35),
                  let data = text.data(using: .utf8) else { throw LocalAgentServerError.transport("Repository evidence is unavailable.") }
            let output = try JSONDecoder().decode(Output.self, from: data)
            return .init(requestID: request.id, target: request.target, repository: output.repository,
                         headSHA: output.headSHA, branch: output.branch, dirty: output.dirty,
                         pullRequests: output.pullRequests, checks: output.checks, error: output.error)
        } catch {
            return .init(requestID: request.id, target: request.target, error: error.localizedDescription)
        }
    }
}

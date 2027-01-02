//
//  LightweightPipelineRunner+Ask.swift
//  burin
//
//  One question to the chosen model, outside a chat.
//

import BurinCore

extension LightweightPipelineRunner {
    /// Runs `pipeline` with the model, provider and effort that a chat would send now.
    /// A `.env` in `project` counts as it does there.
    @MainActor
    static func ask(
        _ pipeline: String, about: [String: HarnValue], in folder: String, project: String?
    ) async throws -> String? {
        let environment = await HarnLLMEnvironment.build(projectRoot: project)
        var input = about
        input["selected_model"] = environment["HARN_LLM_MODEL"].map(HarnValue.string)
        ConversationManager.applyModelSelectionMetadata(to: &input)
        // Several providers can serve one model. The credentials are this one's.
        input["selected_provider"] = environment["HARN_LLM_PROVIDER"].map(HarnValue.string)
        return try await LightweightPipelineRunner(projectRoot: folder, extraEnvironment: environment)
            .run(pipeline: pipeline, input: .dict(input))
    }
}

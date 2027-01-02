//
//  SessionTitleService.swift
//  burin
//
//  The IDE's half of session naming. Thin adapter over the SAME
//  `oneshot/title-gen` Harn pipeline the TUI uses, so the name a session gets
//  does not depend on which surface happened to ask (bc#6905).
//
//  Before this, the IDE and the TUI each derived a name from the opening
//  message alone, differently: the IDE truncated to 200 characters and asked a
//  model for 3-5 words, the TUI truncated to 80 characters and asked nobody.
//  Neither could see what the session had since done, and neither could see
//  what its sibling sessions were already called, so five sessions opened with
//  near-identical prompts got five near-identical names.
//
//  Graceful degradation is mandatory: any failure returns `nil` and the session
//  keeps the deterministic name it already has. Never throws.
//

import Foundation
import BurinCore

enum SessionTitleService {
    /// The pipeline's JSON result shape (`{ ok, title }`), decoded at the
    /// boundary instead of poking at untyped JSON.
    private struct TitleResult: Decodable {
        let ok: Bool
        let title: String?
    }

    /// Cap the opening message and the recon summary we send. Beyond this the
    /// tail stops adding signal and only costs tokens.
    private static let maxContextCharacters = 600

    /// Most sibling names to show the namer.
    private static let maxSiblings = 10

    /// The provider and model the session itself runs on.
    ///
    /// Without it, and without a local model, the pipeline asks nobody
    /// (`auto-model-ladder.harn`). Names and notification summaries both send
    /// it, here and in the TUI.
    struct SessionRoute: Equatable {
        let provider: String
        let model: String

        init?(provider: String, model: String) {
            let provider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !provider.isEmpty, !model.isEmpty else { return nil }
            self.provider = provider
            self.model = model
        }

        /// The model a turn ran on, as the session registry recorded it.
        init?(_ entry: HarnSessionEntry?) {
            self.init(provider: entry?.provider ?? "", model: entry?.model ?? "")
        }

        func add(to input: inout [String: HarnValue]) {
            input["session_provider"] = .string(provider)
            input["session_model"] = .string(model)
        }
    }

    /// Everything the namer is told about one session.
    ///
    /// `recon` is what the session has done so far. It is the only input that
    /// separates sessions whose opening messages are near-identical, so pass it
    /// whenever there is anything to pass. `siblingTitles` are the names already
    /// taken in this project, sent as an explicit constraint.
    struct Request {
        let projectRoot: String
        let firstPrompt: String
        let recon: String?
        let siblingTitles: [String]
        let model: String
        let sessionRoute: SessionRoute?

        /// The `oneshot/title-gen` input, or `nil` when there is nothing to name.
        var pipelineInput: [String: HarnValue]? {
            guard !projectRoot.isEmpty else { return nil }
            let trimmedPrompt = firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPrompt.isEmpty else { return nil }

            var input: [String: HarnValue] = [
                "first_prompt": .string(String(trimmedPrompt.prefix(maxContextCharacters))),
                "project": .string((projectRoot as NSString).lastPathComponent),
                "model": .string(model),
                "sibling_titles": .list(
                    siblingTitles.prefix(maxSiblings).map { HarnValue.string($0) }
                )
            ]
            if let recon = recon?.trimmingCharacters(in: .whitespacesAndNewlines), !recon.isEmpty {
                input["recon"] = .string(String(recon.prefix(maxContextCharacters)))
            }
            sessionRoute?.add(to: &input)
            return input
        }
    }

    /// Ask the shared pipeline for a name, or return `nil` when one could not be
    /// produced.
    static func generate(_ request: Request, timeout: TimeInterval = 20) async -> String? {
        guard let input = request.pipelineInput else { return nil }

        let result = await HarnPipelineInvocation.runJSONData(
            pipeline: "oneshot/title-gen",
            projectRoot: request.projectRoot,
            input: input,
            route: request.sessionRoute,
            timeout: timeout
        )
        switch result {
        case .success(let data):
            guard let decoded = try? JSONDecoder().decode(TitleResult.self, from: data),
                  decoded.ok,
                  let title = decoded.title else {
                return nil
            }
            return SessionTitleNaming.normalize(title)
        case .failure:
            return nil
        }
    }
}

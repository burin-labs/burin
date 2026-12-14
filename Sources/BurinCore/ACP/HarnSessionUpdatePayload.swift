//
//  HarnSessionUpdatePayload.swift
//  BurinCore
//
//  The single seam between a raw `session/update` object and Harn's generated
//  typed extension payloads.
//
//  Canonical ACP variants are decoded by their own shapes. Everything Harn
//  adds on top rides under `update._meta.harn`, and `HarnACPTypedSessionUpdate`
//  — generated from the adapter's own schema — is the only description of those
//  payloads Burin holds. No host code re-picks an identity field off the raw
//  dictionary, so a required field Harn adds cannot be silently dropped: its
//  generated struct stops decoding until a consumer carries it.
//

import Foundation

/// What Harn's extension contract said about one `session/update`.
public enum HarnExtensionPayload: Sendable, Equatable {
    /// The update satisfied the generated contract for its discriminator.
    case typed(HarnACPTypedSessionUpdate)
    /// `sessionUpdate` names no extension Harn advertises as typed.
    case unmodeled
    /// An advertised extension that did not satisfy its generated contract —
    /// a missing or malformed required identity field. Carries the generated
    /// decoder's reason so the refusal is inspectable rather than a silently
    /// dropped event.
    case refused(String)
}

public enum HarnSessionUpdatePayload {
    /// Request Harn's generated update vocabulary, including nonstandard
    /// user-message and session-history events outside its typed extension list.
    public static var clientCapabilities: ACPValue {
        .object([
            "_meta": .object([
                "harn": .object([
                    "sessionUpdateExtensions": .array(
                        HarnACPSessionUpdate.allCases.map { .string($0.rawValue) }
                    )
                ])
            ])
        ])
    }

    /// The generated decoder's message for a discriminator it does not model.
    /// Distinguishing "Harn never advertised this" from "Harn advertised it
    /// and the frame broke the contract" is the difference between forwarding
    /// an update and reporting a protocol defect, so the two are never merged.
    private static let unknownKindReason = "unknown typed session update"

    /// Decode one `session/update` `update` object through Harn's generated
    /// contract.
    public static func decode(_ update: [String: ACPValue]) -> HarnExtensionPayload {
        let value = ACPValue.object(update)
        do {
            let data = try JSONEncoder().encode(value)
            let typed = try JSONDecoder().decode(HarnACPTypedSessionUpdate.self, from: data)
            return .typed(typed)
        } catch let DecodingError.dataCorrupted(context) {
            return context.debugDescription.hasPrefix(unknownKindReason)
                ? .unmodeled
                : .refused(context.debugDescription)
        } catch {
            return .refused(String(describing: error))
        }
    }

    // swiftlint:disable cyclomatic_complexity
    /// The discriminator Harn publishes for one typed payload.
    ///
    /// The switch is exhaustive on purpose: when Harn adds a session-update
    /// extension, the regenerated union gains a case and this function stops
    /// compiling until Burin decides what the new kind means. That compile
    /// error is the drift gate — a new kind cannot reach the product as an
    /// untyped update while every existing test still passes. The
    /// branches are that contract rather than incidental complexity, so the
    /// exhaustive switch keeps its lint exemption.
    public static func kind(of payload: HarnACPTypedSessionUpdate) -> String {
        switch payload {
        case .artifact: return "artifact"
        case .available_commands_update: return "available_commands_update"
        case .fs_watch: return "fs_watch"
        case .handoff: return "handoff"
        case .hitl_request: return "hitl_request"
        case .hitl_resolved: return "hitl_resolved"
        case .inference_speed: return "inference_speed"
        case .live_session_client: return "live_session_client"
        case .log: return "log"
        case .progress: return "progress"
        case .reminder_emitted: return "reminder_emitted"
        case .skill_activated: return "skill_activated"
        case .skill_deactivated: return "skill_deactivated"
        case .skill_narrow: return "skill_narrow"
        case .skill_scope_tools: return "skill_scope_tools"
        case .stance_transition: return "stance_transition"
        case .state_update: return "state_update"
        case .tool_search_query: return "tool_search_query"
        case .tool_search_result: return "tool_search_result"
        case .transcript_compacted: return "transcript_compacted"
        case .transcript_projected: return "transcript_projected"
        case .worker_update: return "worker_update"
        }
    }
    // swiftlint:enable cyclomatic_complexity
}

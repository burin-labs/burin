//
//  HarnAgentEventParams+IterationEnd.swift
//  BurinCore
//
//  Typed projection of iteration_end's iteration_info. The curated event used
//  to drop skip_reason and provider_error, then the trace hard-coded success.
//

import Foundation

public struct HarnIterationEndInfo: Sendable, Equatable {
    public let skipReason: String?
    public let providerErrorMessage: String?
    public let providerErrorCategory: String?
    public let providerErrorReason: String?
    public let providerErrorProvider: String?
    public let durationMs: Int?
    public let responseMs: Int?
    public let wallClockMs: Int?
    public let dispatchSkipped: Bool?
    public let providerStatus: String?
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let inferenceBoundaryRule: String?

    public var isProviderFailure: Bool {
        if providerErrorMessage != nil { return true }
        switch skipReason {
        case "provider_failure", "escalation_provider_failure":
            return true
        default:
            return false
        }
    }

    public var resolvedDurationMs: Int? {
        durationMs ?? responseMs ?? wallClockMs
    }
}

extension HarnAgentEventParams {
    public var iterationEndInfo: HarnIterationEndInfo? {
        guard case .iterationEnd(let body) = payload, let info = body.iterationInfo.objectValue else {
            return nil
        }
        // `iterationInfo` is the agent loop's own snake_case record.
        let providerError = info["provider_error"]?.objectValue
        let message = info["provider_error_message"]?.stringValue ?? providerError?["message"]?.stringValue
        return HarnIterationEndInfo(
            skipReason: info["skip_reason"]?.stringValue,
            providerErrorMessage: message.trimmedNonEmpty,
            providerErrorCategory: providerError?["category"]?.stringValue
                ?? providerError?["kind"]?.stringValue,
            providerErrorReason: providerError?["reason"]?.stringValue,
            providerErrorProvider: providerError?["provider"]?.stringValue.trimmedNonEmpty,
            durationMs: info["duration_ms"]?.intValue,
            responseMs: info["response_ms"]?.intValue,
            wallClockMs: info["wall_clock_ms"]?.intValue,
            dispatchSkipped: info["dispatch_skipped"]?.boolValue,
            providerStatus: info["provider_status"]?.stringValue,
            inputTokens: info["input_tokens"]?.intValue,
            outputTokens: info["output_tokens"]?.intValue,
            inferenceBoundaryRule: info["inference_boundary_rule"]?.stringValue
        )
    }

    /// Trace call status for an iteration_end. A skipped or failed provider
    /// call is never "ok" — that was the "Succeeded · 0ms" lie.
    public var traceCallStatus: String {
        guard kind == .iterationEnd else { return "ok" }
        return iterationEndInfo?.isProviderFailure == true ? "error" : "ok"
    }

    public var traceDurationMs: Int {
        iterationEndInfo?.resolvedDurationMs ?? 0
    }
}

/// A model call whose provider answered and refused the key.
public struct HarnKeyRejection: Sendable, Equatable {
    public let provider: String?

    public init(provider: String?) {
        self.provider = provider
    }
}

extension PipelineTrace {
    /// The last failed model turn's refusal of the key, if that is how it failed.
    public var lastKeyRejection: HarnKeyRejection? {
        let lastFailure = steps.flatMap(\.events).last { $0.kind == .llm && $0.isError }
        guard lastFailure?.metadata["error_reason"] as? String == HarnLlmErrorReason.authFailure.rawValue else {
            return nil
        }
        return HarnKeyRejection(provider: lastFailure?.metadata["error_provider"] as? String)
    }

    /// The last failed model turn's provider error, when the iteration_end
    /// event carried one. Used to present a cause after Harn's terminal
    /// outcome collapsed to "unknown: exception".
    public var lastProviderFailureMessage: String? {
        steps.flatMap(\.events).reversed().compactMap { event -> String? in
            guard event.kind == .llm, event.isError else { return nil }
            let raw = event.metadata["error"] as? String
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }.first
    }
}

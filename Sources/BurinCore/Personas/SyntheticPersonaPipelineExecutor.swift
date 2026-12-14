//
//  SyntheticPersonaPipelineExecutor.swift
//  BurinCore
//
//  Default executor used by the persona manager's "Run fixture locally" flow
//  when the user has not yet wired up real `gh`/`git` execution. Produces a
//  realistic-looking run record by interpreting the manifest's handoff
//  declarations and the fixture payload, so users can see what a real run
//  would surface (transcript lines, typed handoffs, redacted receipt) before
//  granting the persona real-world credentials.
//
//  The synthetic executor is not a replacement for end-to-end Harn execution
//  — it intentionally never spawns processes, never touches the network, and
//  never calls an LLM. The manager UI can swap in a real executor that wraps
//  HarnVMBridge once the user opts into a non-fixture run.
//

import Foundation

public final class SyntheticPersonaPipelineExecutor: PersonaPipelineExecuting, @unchecked Sendable {
    private let clock: () -> Date

    public init(clock: @escaping () -> Date = Date.init) {
        self.clock = clock
    }

    public func run(
        pipeline: String,
        input: HarnValue,
        manifest: PersonaManifest
    ) async throws -> PersonaPipelineRunRecord {
        let started = clock()
        let transcript = synthesizeTranscript(manifest: manifest, input: input)
        let handoffs = synthesizeHandoffs(manifest: manifest, input: input)
        let metadata = HarnValue.dict([
            "recipe_name": .string(manifest.id),
            "synthetic": .bool(true),
            "input": input,
            "auth": .dict([
                "mode": .string(extractAuthMode(input: input) ?? "synthetic"),
                "token": .string("[redacted]")
            ]),
            "handoffs": .dict(handoffs),
            manifest.id: .dict([
                "events": .list(transcript.map { line in
                    .dict([
                        "type": .string(line.kind.rawValue),
                        "summary": .string(line.text)
                    ])
                })
            ])
        ])
        let ended = clock()
        let estimatedCost = manifest.fixtures.first(where: { _ in true })?.estimatedCostCents
        let costUSD: Double? = estimatedCost.map { Double($0) / 100.0 }

        return PersonaPipelineRunRecord(
            status: "completed",
            visibleText: "Synthetic run of \(manifest.name) — produced \(handoffs.count) handoff(s).",
            metadata: metadata,
            transcript: transcript,
            costUSD: costUSD,
            tokensIn: estimatedTokensIn(manifest: manifest),
            tokensOut: estimatedTokensOut(manifest: manifest),
            startedAt: started,
            endedAt: ended
        )
    }

    private func synthesizeTranscript(
        manifest: PersonaManifest,
        input: HarnValue
    ) -> [PersonaTranscriptLine] {
        var lines: [PersonaTranscriptLine] = []
        lines.append(PersonaTranscriptLine(
            kind: .start,
            text: "[\(manifest.id)] starting synthetic run",
            timestamp: clock()
        ))
        for trigger in manifest.triggers.prefix(2) {
            lines.append(PersonaTranscriptLine(
                kind: .event,
                text: "[\(manifest.id)] would respond to: \(trigger.label)",
                timestamp: clock()
            ))
        }
        for handoff in manifest.handoffs {
            lines.append(PersonaTranscriptLine(
                kind: .handoff,
                text: "[\(manifest.id)] producing handoff: \(handoff.name)",
                timestamp: clock()
            ))
        }
        lines.append(PersonaTranscriptLine(
            kind: .complete,
            text: "[\(manifest.id)] synthetic run complete",
            timestamp: clock()
        ))
        return lines
    }

    private func synthesizeHandoffs(
        manifest: PersonaManifest,
        input: HarnValue
    ) -> [String: HarnValue] {
        var handoffs: [String: HarnValue] = [:]
        // Surface only the top-level keys of the input as a hint of what the
        // handoff would contain — never echo the full payload, so secrets
        // captured inside the input never leak through the handoff snapshot.
        let inputKeys: HarnValue
        if case .dict(let dict) = input {
            inputKeys = .list(dict.keys.sorted().map { .string($0) })
        } else {
            inputKeys = .list([])
        }
        for declared in manifest.handoffs {
            handoffs[declared.name] = .dict([
                "name": .string(declared.name),
                "synthetic": .bool(true),
                "schema_ref": .string(declared.schemaRef ?? ""),
                "summary": .string(declared.description),
                "input_keys": inputKeys
            ])
        }
        return handoffs
    }

    private func extractAuthMode(input: HarnValue) -> String? {
        guard case .dict(let top) = input else { return nil }
        for (_, value) in top {
            if case .dict(let inner) = value,
               case .dict(let auth) = inner["auth"] ?? .nilValue,
               case .string(let mode) = auth["mode"] ?? .nilValue {
                return mode
            }
        }
        return nil
    }

    private func estimatedTokensIn(manifest: PersonaManifest) -> Int? {
        manifest.budgets.maxTokens.map { Int(Double($0) * 0.1) }
    }

    private func estimatedTokensOut(manifest: PersonaManifest) -> Int? {
        manifest.budgets.maxTokens.map { Int(Double($0) * 0.05) }
    }
}

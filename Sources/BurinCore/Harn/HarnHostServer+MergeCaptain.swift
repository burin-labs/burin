//
//  HarnHostServer+MergeCaptain.swift
//  BurinCore
//
//  `merge_captain.*` host capabilities backing the `captain/supervise.harn`
//  pipeline. The pipeline owns dispatch + rendering + envelope shaping;
//  this file just exposes opaque "give me the sweep JSON" / "give me the
//  lifecycle JSON" / "mutate lifecycle" calls. Both calls shell out to
//  the Harn binary (`harn run personas/merge_captain/manifest.harn`
//  and `harn persona ...`) so the Swift side stays limited to host
//  capability plumbing.
//

import Foundation

extension HarnHostServer {

    // MARK: - Registration

    func mergeCaptainHostHandlers() -> [String: HostInvokeHandler] {
        [
            "sweep": { _ in await self.handleMergeCaptainSweep() },
            "status": { _ in self.handleMergeCaptainLifecycle(action: .status) },
            "pause": { _ in self.handleMergeCaptainLifecycle(action: .pause) },
            "resume": { _ in self.handleMergeCaptainLifecycle(action: .resume) },
            "disable": { _ in self.handleMergeCaptainLifecycle(action: .disable) }
        ]
    }

    // MARK: - Sweep

    private func handleMergeCaptainSweep() async -> ACPValue {
        let env = ProcessInfo.processInfo.environment
        let projectRoot = environment.projectRoot.isEmpty ? nil : environment.projectRoot

        guard let binaryPath = HarnVMBridge.findHarnBinary(config: HarnVMConfig()) else {
            return .object(["error": .string("harn binary not found on PATH or under .cargo/bin")])
        }
        guard let manifestPath = PersonaManifestDiscovery.locate(
            personaName: "merge_captain",
            projectRoot: projectRoot,
            environment: env,
            fileManager: .default
        ) else {
            return .object([
                "error": .string("no harn.toml registered persona 'merge_captain'")
            ])
        }
        let manifestDir = URL(fileURLWithPath: manifestPath)
            .deletingLastPathComponent().path
        let pipelinePath = (manifestDir as NSString).appendingPathComponent("manifest.harn")
        guard FileManager.default.fileExists(atPath: pipelinePath) else {
            return .object([
                "error": .string("merge_captain manifest pipeline missing at \(pipelinePath)")
            ])
        }
        if let refusal = HostRequest.refusal { return .object(["error": .string(refusal)]) }
        let result: SubprocessDrainResult
        do {
            let invocationEnv = try HarnVMBridge.harnModelProcessEnvironment(extra: env)
            result = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: ["run", pipelinePath],
                currentDirectory: manifestDir,
                environment: invocationEnv,
                timeout: 60,
                drainQueueLabel: "burin.merge-captain.drain"
            )
        } catch SubprocessDrainError.launchFailed(let message) {
            return .object(["error": .string("Failed to launch harn run: \(message)")])
        } catch SubprocessDrainError.timedOut(let seconds, let command) {
            return .object([
                "error": .string("harn run timed out after \(Int(seconds))s: \(command)")
            ])
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
        if result.exitCode != 0 {
            let combined = [result.stdout, result.stderr]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .object([
                "error": .string("harn run exited \(result.exitCode): \(combined)")
            ])
        }
        guard let summary = Self.decodeSweepSummary(from: result.stdout) else {
            let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return .object([
                "error": .string("merge_captain sweep did not emit a parseable JSON summary: \(trimmed)")
            ])
        }
        return Self.acpValue(fromJSON: summary)
    }

    /// Find the last line that looks like the `merge_sweep_summary` JSON
    /// envelope. Mirrors the Swift `MergeCaptainSweepHost.decodeSummary`
    /// logic from before the port.
    private static func decodeSweepSummary(from rawOutput: String) -> [String: Any]? {
        let lines = rawOutput.split(whereSeparator: \.isNewline)
        let candidate = lines.reversed().first { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("{") && trimmed.contains("\"_type\"")
        }
        guard let candidate else { return nil }
        guard let data = candidate.trimmingCharacters(in: .whitespaces).data(using: .utf8) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: - Lifecycle (status / pause / resume / disable)

    private enum MergeCaptainLifecycleAction {
        case status, pause, resume, disable

        var argument: String {
            switch self {
            case .status: return "status"
            case .pause: return "pause"
            case .resume: return "resume"
            case .disable: return "disable"
            }
        }
    }

    private func handleMergeCaptainLifecycle(action: MergeCaptainLifecycleAction) -> ACPValue {
        let host = Self.makeSupervisionHost()
        let personaName = "merge_captain"
        let projectRoot = environment.projectRoot.isEmpty ? nil : environment.projectRoot
        let result: Result<[String: Any], PersonaSupervisionError>
        switch action {
        case .status:
            result = host.status(personaName: personaName, projectRoot: projectRoot)
        case .pause:
            result = host.pause(personaName: personaName, projectRoot: projectRoot)
        case .resume:
            result = host.resume(personaName: personaName, projectRoot: projectRoot)
        case .disable:
            result = host.disable(personaName: personaName, projectRoot: projectRoot)
        }
        switch result {
        case .success(let payload):
            return Self.acpValue(fromJSON: payload)
        case .failure(let error):
            return .object([
                "error": .string(error.localizedDescription)
            ])
        }
    }

    /// Build a `PersonaSupervisionHost`, honouring the
    /// `BURIN_HARN_PERSONA_STATE_DIR` env override that tests and
    /// headless merge-captain flows use for isolated state.
    private static func makeSupervisionHost() -> PersonaSupervisionHost {
        let override = ProcessInfo.processInfo.environment["BURIN_HARN_PERSONA_STATE_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let override, !override.isEmpty {
            return PersonaSupervisionHost(stateDirectoryResolver: { _ in override })
        }
        return PersonaSupervisionHost()
    }

    // MARK: - JSON → ACPValue helper

    static func acpValue(fromJSON value: Any) -> ACPValue {
        if value is NSNull { return .null }
        // JSONSerialization wraps every JSON number/bool in NSNumber. Order
        // matters: `value as? Bool` succeeds for any 0/1 NSNumber thanks to
        // Swift bridging, so we MUST disambiguate via `CFGetTypeID` first.
        // Without this, every `0` integer collapses to `false` and every `1`
        // to `true` in the dispatched envelope.
        if let number = value as? NSNumber {
            // CFGetTypeID/CFBooleanGetTypeID are Apple-only — on
            // Linux/Windows we lean on objCType, which encodes BOOL as
            // `c` or `B`. Same disambiguation either way.
#if canImport(Darwin)
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
#endif
            let raw = String(cString: number.objCType)
#if !canImport(Darwin)
            if raw == "c" || raw == "B" {
                return .bool(number.boolValue)
            }
#endif
            if raw == "q" || raw == "i" || raw == "l" || raw == "s" || raw == "c" {
                return .int(number.intValue)
            }
            return .double(number.doubleValue)
        }
        if let bool = value as? Bool { return .bool(bool) }
        if let int = value as? Int { return .int(int) }
        if let int64 = value as? Int64 { return .int(Int(int64)) }
        if let double = value as? Double { return .double(double) }
        if let string = value as? String { return .string(string) }
        if let array = value as? [Any] {
            return .array(array.map { acpValue(fromJSON: $0) })
        }
        if let object = value as? [String: Any] {
            return .object(object.mapValues { acpValue(fromJSON: $0) })
        }
        return .null
    }
}

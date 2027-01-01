//
//  ConnectedServiceAdmission.swift
//  BurinCore
//
//  Which connected services reach the agent's tool surface.
//

import Foundation

/// Resolves the connectors this session's agent may use.
///
/// Harn's connector registry is the authority on whether a connector is
/// installed and credentialed. `~/.burin/config.json` records only the user's
/// explicit overrides on top of it. One rule combines them —
/// Harn-usable plus the user's opt-ins, minus the user's opt-outs — so every
/// supported way of connecting a service reaches the agent identically: a
/// Burin setup flow, `harn connect`, or a manifest-declared environment
/// variable (bc#6257, bc#6294).
///
/// The Rust host applies the same rule in `burin_tui_util::connected_services`.
/// `contracts/connected_service_admission_cases.json` is the decision table
/// both implementations are tested against, so the IDE and the TUI cannot
/// drift into disagreeing about what the agent can see.
public enum ConnectedServiceAdmission {
    /// How long a session start will wait on the connector registry.
    ///
    /// The read is a local `harn connect status` and normally finishes in tens
    /// of milliseconds. It runs while a turn is coming up, so it is bounded: a
    /// wedged registry must cost the user their connector tools for that turn,
    /// never their turn. Matches `REGISTRY_READ_TIMEOUT` on the Rust host.
    static let registryReadTimeout: TimeInterval = 5

    /// How long one registry read serves later turns.
    ///
    /// The IDE resolves admission on every pipeline start, so without this a
    /// long session would spawn `harn connect status` once per turn. A
    /// connector connected outside Burin becomes visible within this window;
    /// one connected through a Burin setup flow is immediate, because that
    /// flow writes the service into `enabled` and force-admits it.
    static let registryFreshness: TimeInterval = 60

    private struct RegistryRead {
        let projectRoot: String
        let trusted: Bool
        let report: HarnConnectStatusReport?
        let readAt: Date
    }

    private static let cachedRead = MutexBox<RegistryRead?>(initialState: nil)

    /// The connector ids admitted for this turn.
    public static func resolve(
        projectRoot: String,
        settings: ConnectedServicesSettings = .load(),
        vmConfig: HarnVMConfig = HarnVMConfig()
    ) -> [String] {
        settings.admittedIdentifiers(
            usable: usableConnectors(projectRoot: projectRoot, vmConfig: vmConfig)
        )
    }

    /// The `connected_services` fragment the pipeline-input seam injects.
    ///
    /// Admission and safe recovery facts only. Credentials and raw diagnostics
    /// stay in Harn and the native secret store and never cross this seam.
    public static func pipelineInputValue(
        projectRoot: String,
        vmConfig: HarnVMConfig = HarnVMConfig()
    ) -> ACPValue {
        let settings = ConnectedServicesSettings.load()
        let report = statusReport(projectRoot: projectRoot, vmConfig: vmConfig)
        return pipelineInputValue(report: report, settings: settings)
    }

    static func pipelineInputValue(
        report: HarnConnectStatusReport?,
        settings: ConnectedServicesSettings
    ) -> ACPValue {
        let usable = report?.connectors
            .filter(\.usable)
            .compactMap { ConnectedService(rawValue: $0.id) } ?? []
        let admitted = settings.admittedIdentifiers(usable: usable)
        let unavailable = report?.connectors.compactMap { status -> ACPValue? in
            guard status.installed, !status.usable,
                  let service = ConnectedService(rawValue: status.id),
                  !settings.disabled.contains(service),
                  let name = status.service?.name, !name.isEmpty,
                  status.status != .healthy,
                  status.status != .missingInstall,
                  status.status != .unknown else { return nil }
            let recovery = status.recovery.copy(for: status.status)
                .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                ?? "Check this service's connection settings."
            return .object([
                "id": .string(service.rawValue),
                "name": .string(name),
                "status": .string(status.status.rawValue),
                "recovery": .string(recovery)
            ])
        } ?? []
        return .object([
            "enabled": .array(admitted.map { .string($0) }),
            "unavailable": .array(unavailable)
        ])
    }

    /// Discard the cached registry read so the next resolve re-reads Harn.
    static func forgetCachedRegistryRead() {
        cachedRead.withLock { $0 = nil }
    }

    /// Cached by project root: one root's registry answer is the same whichever
    /// pipeline asks for it during the freshness window.
    static func usableConnectors(
        projectRoot: String,
        vmConfig: HarnVMConfig = HarnVMConfig(),
        now: Date = Date()
    ) -> [ConnectedService] {
        statusReport(projectRoot: projectRoot, vmConfig: vmConfig, now: now)?
            .connectors.filter(\.usable).compactMap { ConnectedService(rawValue: $0.id) } ?? []
    }

    private static func statusReport(
        projectRoot: String,
        vmConfig: HarnVMConfig,
        now: Date = Date()
    ) -> HarnConnectStatusReport? {
        let trusted = WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot)
        let cached = cachedRead.withLock { $0 }
        if let cached,
           cached.projectRoot == projectRoot, cached.trusted == trusted,
           now.timeIntervalSince(cached.readAt) < registryFreshness {
            return cached.report
        }
        let report = readStatusReport(projectRoot: projectRoot, vmConfig: vmConfig)
        cachedRead.withLock {
            $0 = RegistryRead(projectRoot: projectRoot, trusted: trusted, report: report, readAt: now)
        }
        return report
    }

    /// Connectors Harn reports as installed and credentialed right now.
    ///
    /// Harn owns this fact; Burin never re-derives it from credential files. An
    /// unreachable or failing registry yields an empty list, which leaves the
    /// user's explicit `enabled` list as the only admission source — the
    /// behavior Burin had before it consulted the registry at all.
    private static func readStatusReport(
        projectRoot: String,
        vmConfig: HarnVMConfig
    ) -> HarnConnectStatusReport? {
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: vmConfig) else {
            return nil
        }
        guard let package = try? HarnConnectorRuntimePackage.prepare(projectRoot: projectRoot) else {
            return nil
        }
        defer { package.cleanup() }

        guard let result = try? SubprocessDrain.run(
            executable: binaryPath,
            arguments: ["connect", "status", "--json"],
            currentDirectory: package.workingDirectory.path,
            environment: HarnVMBridge.runtimeEnvironment(
                projectRoot: projectRoot,
                baseEnvironment: ProcessInfo.processInfo.environment
            ),
            timeout: registryReadTimeout,
            drainQueueLabel: "burin.connected-services.status"
        ), result.exitCode == 0 else {
            return nil
        }
        return try? HarnJsonEnvelopeDecoder.decode(
            HarnConnectStatusReport.self,
            from: result.stdout
        )
    }
}

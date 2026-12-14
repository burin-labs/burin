//
//  MCPConnectionService+ConnectorSetup.swift
//  BurinApp
//
//  Native connected-service setup lifecycle. Harn owns setup semantics and
//  events; this projection owns secure native input and product presentation.
//

import BurinCore
import Foundation

extension MCPConnectionService {
    @discardableResult
    func beginConnectorSetup(
        connector: String,
        serviceName: String,
        projectRoot: String?
    ) async -> ConnectorSetupPresentation {
        if isConnectorSetupActive(connector) {
            return connectorSetupPresentations[connector] ?? .init(
                connector: connector,
                serviceName: serviceName,
                phase: .running,
                message: "Service setup is already in progress."
            )
        }
        let preparing = ConnectorSetupPresentation(
            connector: connector,
            serviceName: serviceName,
            phase: .preparing,
            message: "Preparing secure setup…"
        )
        updateConnectorSetupPresentation(preparing)
        do {
            let plan = try await connectorSetupPlan(connector: connector, projectRoot: projectRoot)
            let resolvedName = plan.service?.name ?? serviceName
            switch plan.nativeSetupMethod {
            case let .credential(account):
                setPendingConnectorCredentialAccount(account, for: connector)
                let presentation = ConnectorSetupPresentation(
                    connector: connector,
                    serviceName: resolvedName,
                    phase: .awaitingCredential,
                    message: "Paste the \(resolvedName) key. It stays in your local credential store."
                )
                updateConnectorSetupPresentation(presentation)
                return presentation
            case let .browser(arguments):
                beginActiveConnectorSetup(connector)
                let presentation = ConnectorSetupPresentation(
                    connector: connector,
                    serviceName: resolvedName,
                    phase: .running,
                    message: "Opening \(resolvedName) sign-in in your browser…"
                )
                updateConnectorSetupPresentation(presentation)
                Task { @MainActor [weak self] in
                    await self?.runBrowserConnectorSetup(
                        connector: connector,
                        serviceName: resolvedName,
                        arguments: arguments,
                        projectRoot: projectRoot
                    )
                }
                return presentation
            case .instructionsOnly:
                return failConnectorSetup(
                    connector: connector,
                    serviceName: resolvedName,
                    message: "This service needs setup that this Burin build cannot complete yet."
                )
            }
        } catch {
            return failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "Service setup could not start. Refresh services and try again."
            )
        }
    }

    func submitConnectorCredential(
        connector: String,
        value: String,
        projectRoot: String?
    ) async -> ConnectorSetupPresentation {
        let current = connectorSetupPresentations[connector]
        let serviceName = current?.serviceName
            ?? connectorRecoveryRows.first(where: { $0.id == connector })?.name
            ?? connector
        guard let account = pendingConnectorCredentialAccount(for: connector) else {
            return failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "Start service setup before entering a key."
            )
        }
        let credential = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !credential.isEmpty else {
            let presentation = ConnectorSetupPresentation(
                connector: connector,
                serviceName: serviceName,
                phase: .awaitingCredential,
                message: "Enter a key to continue."
            )
            updateConnectorSetupPresentation(presentation)
            return presentation
        }

        guard await BurinCredentialClient.shared.setAndVerify(account.rawValue, value: credential) else {
            return failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "The key could not be saved in your local credential store."
            )
        }
        clearPendingConnectorCredentialAccount(for: connector)
        guard enableConnectedService(connector) else {
            return failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "The key was saved, but the service could not be enabled."
            )
        }
        await refreshConnectorRecovery(projectRoot: projectRoot)
        guard connectorRecoveryRows.first(where: { $0.id == connector })?.isUsable == true else {
            return failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "The key was saved, but the service could not be verified."
            )
        }
        let presentation = ConnectorSetupPresentation(
            connector: connector,
            serviceName: serviceName,
            phase: .succeeded,
            message: "\(serviceName) is connected."
        )
        updateConnectorSetupPresentation(presentation)
        return presentation
    }

    func cancelConnectorCredentialEntry(connector: String) {
        clearPendingConnectorCredentialAccount(for: connector)
        removeConnectorSetupPresentation(for: connector)
    }

    private func runBrowserConnectorSetup(
        connector: String,
        serviceName: String,
        arguments: [String],
        projectRoot: String?
    ) async {
        defer { finishActiveConnectorSetup(connector) }
        let context = harnLaunchContext(projectRoot: projectRoot)
        guard !context.binaryPath.isEmpty else {
            _ = failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "Service setup could not start."
            )
            return
        }
        let package: HarnConnectorRuntimePackage
        do {
            package = try HarnConnectorRuntimePackage.prepare(
                projectRoot: context.projectRoot,
                environment: context.environment
            )
        } catch {
            _ = failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "Service setup resources are unavailable. Reinstall Burin and try again."
            )
            return
        }
        defer { package.cleanup() }

        let stream = ConnectorSetupEventStream(expectedConnector: connector)
        let streamResult = ConnectorSetupStreamResult()
        let result = await BoundedCLIProcessRunner.runStreamingStandardOutput(
            BoundedCLIProcessInvocation(
                binaryPath: context.binaryPath,
                arguments: arguments,
                projectRoot: package.workingDirectory.path,
                environment: context.environment,
                timeoutSeconds: 600
            )
        ) { [weak self] line in
            let accepted = stream.accept(line: line)
            streamResult.record(accepted)
            guard case let .success(event) = accepted else { return }
            Task { @MainActor [weak self] in
                self?.presentConnectorSetupEvent(event, serviceName: serviceName)
            }
        }

        let snapshot = streamResult.snapshot
        guard !snapshot.protocolViolation else {
            _ = failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "Service setup returned invalid progress. Refresh services and try again."
            )
            return
        }
        guard let terminal = snapshot.terminalEvent else {
            _ = failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: result.exitCode == 0
                    ? "Service setup ended without a result."
                    : "Service setup stopped before sign-in finished."
            )
            return
        }
        guard terminal.status == .succeeded, result.exitCode == 0 else { return }
        await finishSuccessfulBrowserConnectorSetup(
            connector: connector,
            serviceName: serviceName,
            projectRoot: projectRoot
        )
    }

    private func finishSuccessfulBrowserConnectorSetup(
        connector: String,
        serviceName: String,
        projectRoot: String?
    ) async {
        guard enableConnectedService(connector) else {
            _ = failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "Sign-in finished, but the service could not be enabled."
            )
            return
        }
        await refreshConnectorRecovery(projectRoot: projectRoot)
        guard connectorRecoveryRows.first(where: { $0.id == connector })?.isUsable == true else {
            _ = failConnectorSetup(
                connector: connector,
                serviceName: serviceName,
                message: "Sign-in finished, but the service could not be verified. Review its permissions and reconnect."
            )
            return
        }
        updateConnectorSetupPresentation(ConnectorSetupPresentation(
            connector: connector,
            serviceName: serviceName,
            phase: .succeeded,
            message: "\(serviceName) is connected."
        ))
    }

    private func presentConnectorSetupEvent(
        _ event: HarnConnectorSetupEvent,
        serviceName: String
    ) {
        let phase: ConnectorSetupPresentation.Phase
        switch event.status {
        case .inProgress: phase = .running
        // Authentication is necessary but not sufficient. Keep the row busy
        // until enablement and a fresh authoritative status probe both pass.
        case .succeeded: phase = .running
        case .failed, .cancelled, .timedOut: phase = .failed
        }
        let message = event.recovery.map { "\(event.message) \($0)" } ?? event.message
        updateConnectorSetupPresentation(.init(
            connector: event.connector,
            serviceName: serviceName,
            phase: phase,
            message: message
        ))
    }

    @discardableResult
    private func enableConnectedService(_ connector: String) -> Bool {
        guard let service = ConnectedService(rawValue: connector) else { return false }
        do {
            _ = try ConnectedServicesSettings.setEnabled(service, enabled: true)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func failConnectorSetup(
        connector: String,
        serviceName: String,
        message: String
    ) -> ConnectorSetupPresentation {
        let presentation = ConnectorSetupPresentation(
            connector: connector,
            serviceName: serviceName,
            phase: .failed,
            message: message
        )
        updateConnectorSetupPresentation(presentation)
        return presentation
    }
}

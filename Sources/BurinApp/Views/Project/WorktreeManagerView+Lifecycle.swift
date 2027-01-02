//
//  WorktreeManagerView+Lifecycle.swift
//  burin
//
//  Lifecycle setup/teardown editor for linked worktrees.
//

import SwiftUI
import BurinCore

extension WorktreeManagerView {
    var worktreeLifecycleEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()

            environmentProfileStatus

            syncManifestStatus

            Divider()

            HStack {
                Text(L10n.Worktrees.lifecyclePlan)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Button {
                    openLifecyclePlan()
                } label: {
                    Image(systemName: "doc.text")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Worktrees.openLifecyclePlan)
                .accessibilityLabel(L10n.Worktrees.openLifecyclePlan)
                Button {
                    openLifecycleReceipts()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Worktrees.openLifecycleReceipts)
                .accessibilityLabel(L10n.Worktrees.openLifecycleReceipts)
                Button {
                    runLifecyclePhase(.setup)
                } label: {
                    Image(systemName: "play.circle")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(lifecycleRunInProgress != nil)
                .help(L10n.Worktrees.runSetup)
                .accessibilityLabel(L10n.Worktrees.runSetup)
                Button {
                    showLifecycleTeardownConfirmation = true
                } label: {
                    Image(systemName: "trash.circle")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(lifecycleRunInProgress != nil)
                .help(L10n.Worktrees.runTeardown)
                .accessibilityLabel(L10n.Worktrees.runTeardown)
                Button(L10n.Worktrees.refreshProfile) {
                    refreshWorktreeEnvironment()
                }
                .controlSize(.small)
            }

            Toggle(L10n.Worktrees.lifecycleEnabled, isOn: $lifecyclePlan.enabled)
                .font(.burin(BurinFontSize.body))
            Toggle(L10n.Worktrees.runSetupOnCreate, isOn: $lifecyclePlan.setupOnCreate)
                .font(.burin(BurinFontSize.body))
            Toggle(L10n.Worktrees.runTeardownOnRemove, isOn: $lifecyclePlan.teardownOnRemove)
                .font(.burin(BurinFontSize.body))

            if let lifecycleRunMessage {
                Text(lifecycleRunMessage)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            WorktreeLifecycleCommandListView(
                title: L10n.Worktrees.setupCommands,
                addLabel: L10n.Worktrees.addSetupCommand,
                phase: .setup,
                commands: $lifecyclePlan.setupCommands
            )
            WorktreeLifecycleCommandListView(
                title: L10n.Worktrees.teardownCommands,
                addLabel: L10n.Worktrees.addTeardownCommand,
                phase: .teardown,
                commands: $lifecyclePlan.teardownCommands
            )
            commandEditor(label: L10n.Worktrees.testCommands, text: $testCommandsText)
            commandEditor(label: L10n.Worktrees.serviceCommands, text: $serviceCommandsText)
            profileMetadataSummary
        }
    }

    func loadWorktreeEnvironment() {
        guard let root = gitService.projectRoot else { return }
        let inspection = RepoEnvironmentProfileDoctor.inspect(projectRoot: root)
        environmentProfile = inspection.profile
        environmentProfileDoctor = inspection.report
        environmentProfileUsesDetectedFallback = inspection.usingDetectedFallback
        let syncInspection = WorktreeSyncManifestDoctor.inspect(projectRoot: root)
        syncManifestDoctor = syncInspection.report
        syncManifestUsesDefaultFallback = syncInspection.usingDefaultFallback

        do {
            if FileManager.default.fileExists(atPath: WorktreeLifecyclePlanStore.path(projectRoot: root)) {
                lifecyclePlan = try WorktreeLifecyclePlanStore.load(projectRoot: root)
            } else {
                lifecyclePlan = WorktreeLifecyclePlanStore.defaultPlan(projectRoot: root)
            }
            hydrateWorktreeEnvironmentEditor()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshWorktreeEnvironment() {
        guard let root = gitService.projectRoot else { return }
        environmentProfile = EnvironmentPipeline.deriveProfile(projectRoot: root)
            ?? RepoEnvironmentProfile()
        environmentProfileDoctor = RepoEnvironmentProfileDoctor.report(
            profile: environmentProfile,
            projectRoot: root,
            source: RepoEnvironmentProfileDoctor.detectedProfileSource,
            profileExists: FileManager.default.fileExists(atPath: RepoEnvironmentProfile.path(projectRoot: root))
        )
        environmentProfileUsesDetectedFallback = false
        let syncInspection = WorktreeSyncManifestDoctor.inspect(projectRoot: root)
        syncManifestDoctor = syncInspection.report
        syncManifestUsesDefaultFallback = syncInspection.usingDefaultFallback
        lifecyclePlan = WorktreeLifecyclePlanStore.defaultPlan(projectRoot: root)
        hydrateWorktreeEnvironmentEditor()
    }

    func saveWorktreeEnvironment(root: String) throws {
        let existingTestCommands = environmentProfile.testCommands
        let existingServiceCommands = environmentProfile.serviceCommands
        if environmentProfileUsesDetectedFallback {
            throw NSError(
                domain: "RepoEnvironmentProfile",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L10n.Worktrees.environmentProfileFixSavedProfile]
            )
        }
        let validationErrors = WorktreeLifecyclePlanStore.validate(lifecyclePlan)
        if let firstValidationError = validationErrors.first {
            throw NSError(
                domain: "WorktreeLifecyclePlan",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: firstValidationError]
            )
        }

        // Nothing saved and nothing typed: there are no settings to check or keep.
        if !FileManager.default.fileExists(atPath: RepoEnvironmentProfile.path(projectRoot: root)),
           lifecyclePlan.setupCommands == loadedSetupCommands,
           testCommandsText == commandLines(existingTestCommands),
           serviceCommandsText == commandLines(existingServiceCommands) {
            try WorktreeLifecyclePlanStore.write(lifecyclePlan, projectRoot: root)
            return
        }

        environmentProfile.setupCommands = repoEnvironmentCommands(from: lifecyclePlan.setupCommands)
        environmentProfile.testCommands = editableCommands(
            text: testCommandsText,
            prefix: "test",
            label: L10n.Worktrees.testCommand,
            existingCommands: existingTestCommands
        )
        environmentProfile.serviceCommands = editableCommands(
            text: serviceCommandsText,
            prefix: "service",
            label: L10n.Worktrees.serviceCommand,
            existingCommands: existingServiceCommands
        )
        let profileValidationErrors = RepoEnvironmentProfileDoctor.validate(environmentProfile, projectRoot: root)
        if let firstValidationError = profileValidationErrors.first {
            throw NSError(
                domain: "RepoEnvironmentProfile",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: firstValidationError]
            )
        }
        try WorktreeLifecyclePlanStore.write(lifecyclePlan, projectRoot: root)
        try environmentProfile.save(projectRoot: root)
        environmentProfileDoctor = RepoEnvironmentProfileDoctor.report(
            profile: environmentProfile,
            projectRoot: root,
            source: RepoEnvironmentProfileDoctor.savedProfileSource,
            profileExists: true
        )
        environmentProfileUsesDetectedFallback = false
    }

    private func commandEditor(label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            TextEditor(text: text)
                .font(.burin(BurinFontSize.label))
                .frame(height: 50)
                .border(Color.secondary.opacity(0.25))
        }
    }

    private func hydrateWorktreeEnvironmentEditor() {
        loadedSetupCommands = lifecyclePlan.setupCommands
        testCommandsText = commandLines(environmentProfile.testCommands)
        serviceCommandsText = commandLines(environmentProfile.serviceCommands)
    }

    private func commandLines(_ commands: [RepoEnvironmentCommand]) -> String {
        commands.map(\.command).joined(separator: "\n")
    }

    private func editableCommands(
        text: String,
        prefix: String,
        label: String,
        existingCommands: [RepoEnvironmentCommand]
    ) -> [RepoEnvironmentCommand] {
        let existingByCommand = Dictionary(grouping: existingCommands, by: \.command)
        var usedCommandCounts: [String: Int] = [:]

        return editableCommandLines(text)
            .enumerated()
            .map { index, command in
                let usedCount = usedCommandCounts[command, default: 0]
                usedCommandCounts[command] = usedCount + 1
                let matchingCommands = existingByCommand[command] ?? []
                if usedCount < matchingCommands.count {
                    return matchingCommands[usedCount]
                }

                return RepoEnvironmentCommand(
                    id: "user-\(prefix)-\(index + 1)",
                    label: label,
                    command: command,
                    workingDirectory: ".",
                    reason: "Edited in the worktree manager."
                )
            }
    }

    private func editableCommandLines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func repoEnvironmentCommands(
        from commands: [WorktreeLifecycleCommand]
    ) -> [RepoEnvironmentCommand] {
        commands
            .filter { $0.enabled }
            .map {
                RepoEnvironmentCommand(
                    id: $0.id,
                    label: $0.label,
                    command: $0.command,
                    workingDirectory: $0.workingDirectory,
                    environment: $0.environment,
                    reason: $0.reason ?? "Edited in the worktree manager."
                )
            }
    }

    private var environmentProfileStatus: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let report = environmentProfileDoctor {
                    Image(systemName: report.valid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(report.valid ? .green : .orange)
                } else {
                    Image(systemName: "questionmark.circle")
                        .foregroundColor(.secondary)
                }

                Text(L10n.Worktrees.environmentProfile)
                    .font(.burin(BurinFontSize.body, weight: .semibold))

                Spacer()

                Button {
                    openEnvironmentProfile()
                } label: {
                    Image(systemName: "doc.text")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Worktrees.openEnvironmentProfile)
                .accessibilityLabel(L10n.Worktrees.openEnvironmentProfile)
            }

            if let report = environmentProfileDoctor {
                Text(environmentProfileStatusText(report))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(report.valid ? .secondary : .orange)
                    .lineLimit(2)
                    .textSelection(.enabled)

                if environmentProfileUsesDetectedFallback {
                    Text(L10n.Worktrees.environmentProfileFallback)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                ForEach(Array(report.issues.prefix(3).enumerated()), id: \.offset) { _, issue in
                    Text(issue)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.orange)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var syncManifestStatus: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let report = syncManifestDoctor {
                    Image(systemName: report.valid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(report.valid ? .green : .orange)
                } else {
                    Image(systemName: "questionmark.circle")
                        .foregroundColor(.secondary)
                }

                Text(L10n.Worktrees.syncManifest)
                    .font(.burin(BurinFontSize.body, weight: .semibold))

                Spacer()

                Button {
                    openSyncManifest()
                } label: {
                    Image(systemName: "doc.text")
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Worktrees.openSyncManifest)
                .accessibilityLabel(L10n.Worktrees.openSyncManifest)
            }

            if let report = syncManifestDoctor {
                Text(syncManifestStatusText(report))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(report.valid ? .secondary : .orange)
                    .lineLimit(2)
                    .textSelection(.enabled)

                if syncManifestUsesDefaultFallback {
                    Text(L10n.Worktrees.syncManifestFallback)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                ForEach(Array(report.issues.prefix(3).enumerated()), id: \.offset) { _, issue in
                    Text(issue)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.orange)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var profileMetadataSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            profileMetadataSection(
                title: L10n.Worktrees.artifactPolicies,
                rows: artifactPolicyRows,
                empty: L10n.Worktrees.noArtifactPolicies
            )
            profileMetadataSection(
                title: L10n.Worktrees.concurrencyGuards,
                rows: concurrencyGuardRows,
                empty: L10n.Worktrees.noConcurrencyGuards
            )
        }
    }

    private func profileMetadataSection(
        title: String,
        rows: [String],
        empty: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            if rows.isEmpty {
                Text(empty)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            } else {
                ForEach(rows, id: \.self) { row in
                    Text(row)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var artifactPolicyRows: [String] {
        environmentProfile.artifactPolicies.map { policy in
            var row = "\(policy.path): \(artifactStrategyLabel(policy.strategy))"
            if let cachePath = policy.cachePath, !cachePath.isEmpty {
                row += " -> \(cachePath)"
            }
            return row
        }
    }

    private var concurrencyGuardRows: [String] {
        environmentProfile.concurrencyGuards.map { guardPolicy in
            var row = "\(guardPolicy.system) @ \(guardPolicy.scope): \(guardPolicy.policy)"
            if !guardPolicy.environment.isEmpty {
                let environment = guardPolicy.environment
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: ", ")
                row += " [\(environment)]"
            }
            return row
        }
    }

    private func artifactStrategyLabel(_ strategy: RepoArtifactPolicy.Strategy) -> String {
        switch strategy {
        case .exclude:
            return L10n.Worktrees.artifactStrategyExclude
        case .isolatePerWorktree:
            return L10n.Worktrees.artifactStrategyIsolate
        case .linkOrInstallFromLockfile:
            return L10n.Worktrees.artifactStrategyInstall
        case .syncFromMain:
            return L10n.Worktrees.artifactStrategySync
        }
    }

    private func environmentProfileStatusText(
        _ report: RepoEnvironmentProfileDoctorReport
    ) -> String {
        let source = report.source == RepoEnvironmentProfileDoctor.savedProfileSource
            ? L10n.Worktrees.environmentProfileSavedSource
            : L10n.Worktrees.environmentProfileDetectedSource
        let validation = report.valid
            ? L10n.Worktrees.environmentProfileValidationOK
            : L10n.Worktrees.environmentProfileValidationFailed
        let setup = L10n.Worktrees.environmentProfileCommandSummary(
            report.setupCommands.runnable,
            report.setupCommands.total
        )
        let test = L10n.Worktrees.environmentProfileCommandSummary(
            report.testCommands.runnable,
            report.testCommands.total
        )
        let service = L10n.Worktrees.environmentProfileCommandSummary(
            report.serviceCommands.runnable,
            report.serviceCommands.total
        )
        return L10n.Worktrees.environmentProfileSummary(
            source,
            validation,
            setup,
            test,
            service
        )
    }

    func openEnvironmentProfile() {
        guard let root = gitService.projectRoot else { return }
        let path = RepoEnvironmentProfile.path(projectRoot: root)
        do {
            if !FileManager.default.fileExists(atPath: path) {
                let report = RepoEnvironmentProfileDoctor.report(
                    profile: environmentProfile,
                    projectRoot: root,
                    source: RepoEnvironmentProfileDoctor.detectedProfileSource,
                    profileExists: false
                )
                if let firstIssue = report.issues.first {
                    throw NSError(
                        domain: "RepoEnvironmentProfile",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: firstIssue]
                    )
                }
                try environmentProfile.save(projectRoot: root)
                environmentProfileDoctor = RepoEnvironmentProfileDoctor.report(
                    profile: environmentProfile,
                    projectRoot: root,
                    source: RepoEnvironmentProfileDoctor.savedProfileSource,
                    profileExists: true
                )
                environmentProfileUsesDetectedFallback = false
            }
            openFileInEditor(path)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncManifestStatusText(_ report: WorktreeSyncManifestDoctorReport) -> String {
        let source = report.source == WorktreeSyncManifestDoctor.savedManifestSource
            ? L10n.Worktrees.syncManifestSavedSource
            : L10n.Worktrees.syncManifestDefaultSource
        let validation = report.valid
            ? L10n.Worktrees.environmentProfileValidationOK
            : L10n.Worktrees.environmentProfileValidationFailed
        return L10n.Worktrees.syncManifestSummary(
            source,
            validation,
            report.enabledPaths,
            report.totalPaths,
            report.skippedPaths
        )
    }

    func openSyncManifest() {
        guard let root = gitService.projectRoot else { return }
        let path = WorktreeSyncManifestStore.path(projectRoot: root)
        do {
            if !FileManager.default.fileExists(atPath: path) {
                let manifest = WorktreeSyncManifestStore.defaultManifest(projectRoot: root)
                let report = WorktreeSyncManifestDoctor.report(
                    manifest: manifest,
                    projectRoot: root,
                    source: WorktreeSyncManifestDoctor.defaultManifestSource,
                    manifestExists: false
                )
                if let firstIssue = report.issues.first {
                    throw NSError(
                        domain: "WorktreeSyncManifest",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: firstIssue]
                    )
                }
                try WorktreeSyncManifestStore.write(manifest, projectRoot: root)
                syncManifestDoctor = WorktreeSyncManifestDoctor.report(
                    manifest: manifest,
                    projectRoot: root,
                    source: WorktreeSyncManifestDoctor.savedManifestSource,
                    manifestExists: true
                )
                syncManifestUsesDefaultFallback = false
            }
            openFileInEditor(path)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openLifecyclePlan() {
        guard let root = gitService.projectRoot else { return }
        do {
            try WorktreeLifecyclePlanStore.write(lifecyclePlan, projectRoot: root)
            openFileInEditor(WorktreeLifecyclePlanStore.path(projectRoot: root))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openLifecycleReceipts() {
        guard let root = gitService.projectRoot else { return }
        let path = WorktreeLifecycleRunner.receiptPath(projectRoot: root)
        guard FileManager.default.fileExists(atPath: path) else {
            lifecycleRunMessage = L10n.Worktrees.noLifecycleReceipts
            return
        }
        openFileInEditor(path)
    }

    func runLifecyclePhase(_ phase: WorktreeLifecyclePhase) {
        guard let root = gitService.projectRoot else { return }
        lifecycleRunInProgress = phase
        lifecycleRunMessage = phase == .setup ? L10n.Worktrees.setupRunning : L10n.Worktrees.teardownRunning
        Task {
            do {
                try saveWorktreeEnvironment(root: root)
            } catch {
                await MainActor.run {
                    lifecycleRunInProgress = nil
                    errorMessage = error.localizedDescription
                }
                return
            }

            let result = await WorktreeLifecycleRunner.run(phase: phase, projectRoot: root)
            await MainActor.run {
                lifecycleRunInProgress = nil
                lifecycleRunMessage = lifecycleRunMessage(for: result)
            }
        }
    }

    private func lifecycleRunMessage(for result: WorktreeLifecycleRunResult) -> String {
        if let failure = result.failureSummary {
            return failure
        }
        if let skipped = result.skippedReason {
            return skipped
        }
        switch result.phase {
        case .setup:
            return L10n.Worktrees.setupComplete
        case .teardown:
            return "\(L10n.Worktrees.teardownComplete): \(result.executedCount)"
        }
    }

    private func openFileInEditor(_ path: String) {
        NotificationCenter.default.post(
            name: .openFileInEditor,
            object: nil,
            userInfo: ["filePath": path, Notification.isFromPerson: true]
        )
    }
}

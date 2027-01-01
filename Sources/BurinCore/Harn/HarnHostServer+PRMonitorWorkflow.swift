//
//  HarnHostServer+PRMonitorWorkflow.swift
//  BurinCore
//
//  Host capabilities backing `pipelines/pr/monitor.harn` +
//  `pipelines/workflow/supervise.harn`. The pipelines own every branch
//  of the runner state machine + the rendering; this file is just the
//  shelling for `gh` / `git` / `harn workflow|crystallize` and the
//  workflow-bundle persistence under `<projectRoot>/.burin/`.
//

import Foundation

extension HarnHostServer {

    // MARK: - prmonitor.* host handlers

    func prmonitorHostHandlers() -> [String: HostInvokeHandler] {
        [
            "gh_snapshot": { params in await self.handlePRMonitorGHSnapshot(params: params) },
            "prepare_worktree": { params in await self.handlePRMonitorPrepareWorktree(params: params) },
            "run_commands": { params in await self.handlePRMonitorRunCommands(params: params) },
            "commit_and_push": { params in await self.handlePRMonitorCommitAndPush(params: params) },
            "persist_bundle": { params in self.handlePRMonitorPersistBundle(params: params) },
            "persist_report": { params in self.handlePRMonitorPersistReport(params: params) },
            "log_query": { params in self.handlePRMonitorLogQuery(params: params) },
            "append_supervision": { params in self.handlePRMonitorAppendSupervision(params: params) },
            "resolve_repository": { params in self.handlePRMonitorResolveRepository(params: params) },
            "now_iso": { _ in .string(PRMonitorWorkflowDates.string(from: Date())) },
            "schedule_iso": { params in self.handlePRMonitorScheduleISO(params: params) }
        ]
    }

    private func handlePRMonitorGHSnapshot(params: ACPValue) async -> ACPValue {
        let object = params.objectValue ?? [:]
        let repository = object["repository"]?.stringValue ?? ""
        let prNumber = object["pr_number"]?.intValue ?? 0
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        guard !repository.isEmpty, prNumber > 0 else {
            return .object(["error": .string("gh_snapshot requires {repository, pr_number}")])
        }
        guard WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else {
            return .object(["error": .string("gh_unavailable: \(PRMonitorHostShell.needsTrust.output)")])
        }
        let result = await PRMonitorHostShell.run(
            executable: "gh",
            arguments: [
                "pr", "view", "\(prNumber)",
                "--repo", repository,
                "--json", "number,title,url,headRefName,baseRefName,headRefOid,mergeable,merged,updatedAt,statusCheckRollup,reviews"
            ],
            currentDirectory: projectRoot
        )
        guard result.exitCode == 0 else {
            return .object(["error": .string("gh_unavailable: \(result.output)")])
        }
        guard let data = result.output.data(using: .utf8),
              let snapshot = try? JSONDecoder().decode(GHPullRequestSnapshot.self, from: data) else {
            return .object(["error": .string("gh_decode_failed")])
        }
        return snapshot.acpValue(fallbackNumber: prNumber)
    }

    private func handlePRMonitorPrepareWorktree(params: ACPValue) async -> ACPValue {
        let object = params.objectValue ?? [:]
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        let prNumber = object["pr_number"]?.intValue ?? 0
        let headRef = object["head_ref"]?.stringValue ?? "HEAD"
        let headSHA = object["head_sha"]?.stringValue ?? ""
        let overridePath = object["worktree_path"]?.stringValue ?? ""
        let path: String
        do {
            try PRMonitorHostPolicy.validateHeadRef(headRef)
            path = try PRMonitorHostPolicy.prepareWorktreePath(
                projectRoot: projectRoot,
                prNumber: prNumber,
                overridePath: overridePath
            )
        } catch {
            return Self.prMonitorWorktreePolicyError(error, path: overridePath, reused: false)
        }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: path) {
            _ = await PRMonitorHostShell.git(
                ["fetch", "origin", headRef],
                currentDirectory: path
            )
            do {
                try PRMonitorHostPolicy.writeReceipt(worktreePath: path, projectRoot: projectRoot, headRef: headRef)
                return .object([
                    "path": .string(path),
                    "reused": .bool(true)
                ])
            } catch {
                return Self.prMonitorWorktreePolicyError(error, prefix: "policy_failed", path: path, reused: true)
            }
        }
        do {
            try fileManager.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
        } catch {
            return .object([
                "error": .string("git_failed: \(error.localizedDescription)"),
                "path": .string(path),
                "reused": .bool(false)
            ])
        }
        let branch = "burin/pr-\(prNumber)-monitor"
        let ref = headSHA.isEmpty ? "origin/\(headRef)" : headSHA
        let result = await PRMonitorHostShell.git(
            ["worktree", "add", "-B", branch, path, ref],
            currentDirectory: projectRoot
        )
        guard result.exitCode == 0 else {
            return .object([
                "error": .string("git_failed: \(result.output)"),
                "path": .string(path),
                "reused": .bool(false)
            ])
        }
        do {
            try PRMonitorHostPolicy.writeReceipt(worktreePath: path, projectRoot: projectRoot, headRef: headRef)
        } catch {
            return Self.prMonitorWorktreePolicyError(error, prefix: "policy_failed", path: path, reused: false)
        }
        return .object([
            "path": .string(path),
            "reused": .bool(false)
        ])
    }

    private func handlePRMonitorRunCommands(params: ACPValue) async -> ACPValue {
        let object = params.objectValue ?? [:]
        let worktree: String
        do {
            worktree = try PRMonitorHostPolicy.preparedWorktreePath(
                object["worktree_path"]?.stringValue ?? "",
                projectRoot: environment.projectRoot
            )
        } catch {
            return .array([
                Self.commandResultACP(
                    command: "prmonitor.policy",
                    exitCode: 126,
                    output: "policy_denied: \(error.localizedDescription)"
                )
            ])
        }
        let commands = object["commands"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        var results: [ACPValue] = []
        for command in commands {
            let result = WorkspaceTrustStore.shared.allowsProjectPrograms(in: worktree)
                ? await PRMonitorHostShell.runShell(command, currentDirectory: worktree)
                : PRMonitorHostShell.needsTrust
            results.append(.object([
                "command": .string(command),
                "exit_code": .int(Int(result.exitCode)),
                "output": .string(result.output)
            ]))
            if result.exitCode != 0 {
                break
            }
        }
        return .array(results)
    }

    private func handlePRMonitorCommitAndPush(params: ACPValue) async -> ACPValue {
        let object = params.objectValue ?? [:]
        let worktree: String
        do {
            worktree = try PRMonitorHostPolicy.preparedWorktreePath(
                object["worktree_path"]?.stringValue ?? "",
                projectRoot: environment.projectRoot
            )
        } catch {
            return Self.commandResultACP(
                command: "prmonitor.policy",
                exitCode: 126,
                output: "policy_denied: \(error.localizedDescription)"
            )
        }
        let headRef = object["head_ref"]?.stringValue ?? "HEAD"
        let message = object["message"]?.stringValue ?? "Repair"
        do {
            try PRMonitorHostPolicy.validateHeadRef(headRef)
            let receipt = try PRMonitorHostPolicy.readReceipt(worktreePath: worktree)
            guard receipt.headRef == headRef else {
                return Self.commandResultACP(
                    command: "prmonitor.policy",
                    exitCode: 126,
                    output: "policy_denied: push target \(headRef) does not match prepared PR head \(receipt.headRef)"
                )
            }
        } catch {
            return Self.commandResultACP(
                command: "prmonitor.policy",
                exitCode: 126,
                output: "policy_denied: \(error.localizedDescription)"
            )
        }

        let status = await PRMonitorHostShell.git(
            ["status", "--porcelain"],
            currentDirectory: worktree
        )
        guard status.exitCode == 0 else {
            return Self.commandResultACP(command: "git status --porcelain", exitCode: status.exitCode, output: status.output)
        }
        guard !status.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.commandResultACP(
                command: "git commit/push",
                exitCode: 0,
                output: "No changes to push."
            )
        }
        let add = await PRMonitorHostShell.git(
            ["add", "-A"],
            currentDirectory: worktree
        )
        guard add.exitCode == 0 else {
            return Self.commandResultACP(command: "git add -A", exitCode: add.exitCode, output: add.output)
        }
        let commit = await PRMonitorHostShell.git(
            ["commit", "-m", message],
            currentDirectory: worktree
        )
        guard commit.exitCode == 0 else {
            return Self.commandResultACP(command: "git commit -m ...", exitCode: commit.exitCode, output: commit.output)
        }
        let push = await PRMonitorHostShell.git(
            ["push", "origin", "HEAD:\(headRef)"],
            currentDirectory: worktree
        )
        return Self.commandResultACP(
            command: "git push origin HEAD:\(headRef)",
            exitCode: push.exitCode,
            output: push.output
        )
    }

    private static func commandResultACP(command: String, exitCode: Int32, output: String) -> ACPValue {
        .object([
            "command": .string(command),
            "exit_code": .int(Int(exitCode)),
            "output": .string(output)
        ])
    }

    private static func prMonitorWorktreePolicyError(
        _ error: Error,
        prefix: String = "policy_denied",
        path: String,
        reused: Bool
    ) -> ACPValue {
        .object([
            "error": .string("\(prefix): \(error.localizedDescription)"),
            "path": .string(path),
            "reused": .bool(reused)
        ])
    }

    private func handlePRMonitorPersistBundle(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let projectRoot = environment.projectRoot
        let prNumber = object["pr_number"]?.intValue ?? 0
        guard let bundleValue = object["bundle"] else {
            return .string("")
        }
        let path = persistJSON(
            bundleValue,
            into: workflowDirectory(projectRoot: projectRoot, prNumber: prNumber),
            filename: "bundle.json",
            projectRoot: projectRoot
        )
        return .string(path)
    }

    private func handlePRMonitorPersistReport(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let projectRoot = environment.projectRoot
        let prNumber = object["pr_number"]?.intValue ?? 0
        guard let reportValue = object["report"] else {
            return .string("")
        }
        let path = persistJSON(
            reportValue,
            into: workflowDirectory(projectRoot: projectRoot, prNumber: prNumber),
            filename: "report.json",
            projectRoot: projectRoot
        )
        return .string(path)
    }

    private func workflowDirectory(projectRoot: String, prNumber: Int) -> String {
        (projectRoot as NSString)
            .appendingPathComponent(".burin/workflows/pr-monitor/pr-\(prNumber)")
    }

    private func persistJSON(
        _ value: ACPValue,
        into directory: String,
        filename: String,
        projectRoot: String
    ) -> String {
        do {
            try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true
            )
            let path = (directory as NSString).appendingPathComponent(filename)
            let raw = ACPValueJSONBridge.jsonObject(of: value) ?? [:]
            let data = try JSONSerialization.data(
                withJSONObject: raw,
                options: [.prettyPrinted, .sortedKeys]
            )
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return path
        } catch {
            return ""
        }
    }

    private func handlePRMonitorLogQuery(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let followupObj = object["followup"]?.objectValue ?? [:]
        let connectorId = followupObj["connectorId"]?.stringValue ?? ""
        let query = followupObj["query"]?.stringValue ?? ""
        // Use the same mock-behavior surface the legacy Swift dispatcher
        // exposed (`BURIN_PR_MONITOR_LOG_MOCK`). Until burin ships a
        // first-class adapter for a hosted log connector, the mock
        // provider keeps the steel thread runnable end-to-end and routes
        // the user to `/connectors setup ...` when nothing is configured.
        let env = ProcessInfo.processInfo.environment
        let raw = env["BURIN_PR_MONITOR_LOG_MOCK"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let queriedAt = PRMonitorWorkflowDates.string(from: Date())
        if raw.isEmpty {
            return .object([
                "connector_id": .string(connectorId),
                "status": .string(PRMonitorLogQueryStatus.connectorUnavailable.rawValue),
                "summary": .string("Log connector `\(connectorId)` is not usable yet."),
                "matching_lines": .int(0),
                "recovery_hint": .string("Configure BURIN_PR_MONITOR_LOG_MOCK or wire a real PRMonitorLogQueryProvider."),
                "queried_at": .string(queriedAt)
            ])
        }
        if raw == "healthy" {
            return .object([
                "connector_id": .string(connectorId),
                "status": .string(PRMonitorLogQueryStatus.healthy.rawValue),
                "summary": .string("No new error log lines for query `\(query)`."),
                "matching_lines": .int(0),
                "queried_at": .string(queriedAt)
            ])
        }
        if raw.hasPrefix("anomalies:") {
            let detail = String(raw.dropFirst("anomalies:".count))
            let parts = detail.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let matchCount = parts.first.flatMap(Int.init) ?? 1
            let body = parts.count > 1 ? parts[1] : "Mock anomaly preview."
            return .object([
                "connector_id": .string(connectorId),
                "status": .string(PRMonitorLogQueryStatus.anomaliesDetected.rawValue),
                "summary": .string("\(matchCount) anomalous log lines for query `\(query)`."),
                "matching_lines": .int(matchCount),
                "detail": .string(body),
                "queried_at": .string(queriedAt)
            ])
        }
        if raw.hasPrefix("unavailable:") {
            let recovery = String(raw.dropFirst("unavailable:".count))
            return .object([
                "connector_id": .string(connectorId),
                "status": .string(PRMonitorLogQueryStatus.connectorUnavailable.rawValue),
                "summary": .string("Log connector `\(connectorId)` is not usable yet."),
                "matching_lines": .int(0),
                "recovery_hint": .string(recovery),
                "queried_at": .string(queriedAt)
            ])
        }
        // Default: treat anything else as healthy with no matches.
        return .object([
            "connector_id": .string(connectorId),
            "status": .string(PRMonitorLogQueryStatus.healthy.rawValue),
            "summary": .string("No new error log lines for query `\(query)`."),
            "matching_lines": .int(0),
            "queried_at": .string(queriedAt)
        ])
    }

    private func handlePRMonitorAppendSupervision(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        guard let reportValue = object["report"] else {
            return .object(["appended": .bool(false)])
        }
        guard let raw = ACPValueJSONBridge.jsonObject(of: reportValue),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let report = try? JSONDecoder().decode(PRMonitorWorkflowReport.self, from: data) else {
            return .object(["appended": .bool(false), "error": .string("decode_failed")])
        }
        do {
            _ = try OncallCaptainSupervisionSink.append(report: report, projectRoot: projectRoot)
            return .object(["appended": .bool(true)])
        } catch {
            return .object([
                "appended": .bool(false),
                "error": .string(error.localizedDescription)
            ])
        }
    }

    private func handlePRMonitorResolveRepository(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        guard let launch = ProjectGit.launch(
            ["remote", "get-url", "origin"], at: projectRoot, trusted: false
        ), let result = try? SubprocessDrain.run(
            executable: launch.executable,
            arguments: launch.arguments,
            currentDirectory: projectRoot,
            environment: launch.environment,
            timeout: nil,
            standardInput: .inherit,
            outputMode: .discardStderr
        ), result.exitCode == 0,
              let remote = String(data: result.stdoutData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return .string("")
        }
        if remote.hasPrefix("git@github.com:") {
            let stripped = String(remote.dropFirst("git@github.com:".count))
                .replacingOccurrences(of: ".git", with: "")
            return .string(stripped)
        }
        guard let url = URL(string: remote), url.host == "github.com" else {
            return .string("")
        }
        let path = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .replacingOccurrences(of: ".git", with: "")
        return .string(path)
    }

    private func handlePRMonitorScheduleISO(params: ACPValue) -> ACPValue {
        let delay = params.objectValue?["delay_seconds"]?.intValue ?? 0
        let target = Date().addingTimeInterval(TimeInterval(delay))
        return .string(PRMonitorWorkflowDates.string(from: target))
    }

    // MARK: - workflow.* host handlers

    func workflowHostHandlers() -> [String: HostInvokeHandler] {
        [
            "list": { params in self.handleWorkflowList(params: params) },
            "inspect_bundle": { params in self.handleWorkflowInspectBundle(params: params) },
            "inspect_candidate": { params in self.handleWorkflowInspectCandidate(params: params) },
            "inspect_proposal": { params in self.handleWorkflowInspectProposal(params: params) },
            "run_bundle": { params in self.handleWorkflowRunBundle(params: params) },
            "shadow": { params in await self.handleWorkflowShadow(params: params) },
            "patch": { params in self.handleWorkflowPatch(params: params) }
        ]
    }

    /// A workflow runs for the folder it names, on behalf of this session's.
    private func requireTrustedFolders(_ projectRoot: String) throws {
        for folder in Set([projectRoot, environment.projectRoot]) {
            try WorkspaceTrustStore.shared.requireProjectPrograms(in: folder)
        }
    }

    private func handleWorkflowList(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        let extras = object["extra_bundle_roots"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        let entries = HarnWorkflowPackageInventory.discover(
            projectRoot: projectRoot,
            extraBundleRoots: extras
        )
        return .array(entries.map { entry in
            .object([
                "kind": .string(entry.kind.rawValue),
                "path": .string(entry.path),
                "display_name": .string(entry.displayName),
                "summary": entry.summary.map { .string($0) } ?? .null,
                "source_root": .string(entry.sourceRoot)
            ])
        })
    }

    private func handleWorkflowInspectBundle(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let path = object["path"]?.stringValue ?? ""
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        do {
            try requireTrustedFolders(projectRoot)
            let preview = try HarnWorkflowPreviewRunner().previewBundle(
                at: path,
                projectRoot: projectRoot
            )
            return .object([
                "text": .string(preview.compactText()),
                "valid": .bool(preview.validation.valid),
                "json": Self.codableACP(preview)
            ])
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
    }

    private func handleWorkflowInspectCandidate(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let directory = object["directory"]?.stringValue ?? ""
        do {
            let record = try CrystallizationBundleImporter.read(directory: directory)
            return .object([
                "text": .string(CrystallizationCandidateReport.render(record)),
                "json": Self.codableACP(record.manifest)
            ])
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
    }

    private func handleWorkflowInspectProposal(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let directory = object["directory"]?.stringValue ?? ""
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        do {
            try requireTrustedFolders(projectRoot)
            let record = try BurinWorkflowProposalImporter.read(
                directory: directory,
                projectRoot: projectRoot
            )
            let report = try BurinWorkflowProposalDriver().inspect(
                record: record,
                projectRoot: projectRoot
            )
            return .object([
                "text": .string(report.compactText()),
                "valid": .bool(report.valid),
                "json": Self.codableACP(report)
            ])
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
    }

    private func handleWorkflowRunBundle(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let path = object["path"]?.stringValue ?? ""
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        let receiptOut = object["receipt_out"]?.stringValue ?? ""
        let triggerID = object["trigger_id"]?.stringValue ?? ""
        let eventID = object["event_id"]?.stringValue ?? ""
        let timeout = object["timeout_seconds"]?.intValue ?? 60
        let savedPath = receiptOut.isEmpty
            ? Self.defaultReceiptPath(projectRoot: projectRoot, bundlePath: path)
            : receiptOut
        do {
            try requireTrustedFolders(projectRoot)
            let result = try HarnWorkflowRunReceiptRunner().runBundle(
                at: path,
                projectRoot: projectRoot,
                options: HarnWorkflowRunReceiptOptions(
                    triggerId: triggerID.isEmpty ? nil : triggerID,
                    eventId: eventID.isEmpty ? nil : eventID,
                    receiptOutPath: savedPath,
                    timeoutSeconds: TimeInterval(timeout)
                )
            )
            let receiptText = result.receipt.compactText()
            let receiptJSON = String(data: result.receiptJSON, encoding: .utf8) ?? ""
            return .object([
                "text": .string(receiptText),
                "exit_code": .int(Int(result.exitCode)),
                "saved_to": (result.savedTo).map { .string($0) } ?? .null,
                "receipt_json": .string(receiptJSON)
            ])
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
    }

    private static func defaultReceiptPath(projectRoot: String, bundlePath: String) -> String {
        let runsDir = (projectRoot as NSString).appendingPathComponent(".burin/workflows/runs")
        let bundleName = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: ".bundle", with: "")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        return (runsDir as NSString).appendingPathComponent("\(bundleName)-\(stamp).json")
    }

    private func handleWorkflowShadow(params: ACPValue) async -> ACPValue {
        let object = params.objectValue ?? [:]
        let candidate = object["candidate"]?.stringValue ?? ""
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        let artifactRoot = object["artifact_root"]?.stringValue ?? ""
        let runner = CrystallizationShadowRunner()
        do {
            try requireTrustedFolders(projectRoot)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            let stamp = formatter.string(from: Date())
                .replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "-", with: "")
            let baseRoot: String
            if artifactRoot.isEmpty {
                baseRoot = try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                    projectRoot: projectRoot,
                    relativePath: "crystallization/shadow-runs"
                )
            } else {
                baseRoot = artifactRoot
            }
            let candidateName = URL(fileURLWithPath: candidate).lastPathComponent
            let runDir = (baseRoot as NSString).appendingPathComponent("\(candidateName)-\(stamp)")
            try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
            let execution = try await runner.runShadow(bundleDirectory: candidate)
            try execution.stdout.write(
                toFile: (runDir as NSString).appendingPathComponent("stdout.txt"),
                atomically: true,
                encoding: .utf8
            )
            try execution.stderr.write(
                toFile: (runDir as NSString).appendingPathComponent("stderr.txt"),
                atomically: true,
                encoding: .utf8
            )
            let summary: [String: Any] = [
                "_type": "burin_workflow_shadow_summary",
                "version": 1,
                "bundle_directory": candidate,
                "passed": execution.passed,
                "compared_traces": execution.comparedTraces,
                "exit_code": Int(execution.exitCode)
            ]
            let summaryData = try JSONSerialization.data(
                withJSONObject: summary,
                options: [.prettyPrinted, .sortedKeys]
            )
            try summaryData.write(
                to: URL(fileURLWithPath: (runDir as NSString).appendingPathComponent("summary.json")),
                options: .atomic
            )
            return .object([
                "bundle_directory": .string(candidate),
                "passed": .bool(execution.passed),
                "compared_traces": .int(execution.comparedTraces),
                "exit_code": .int(Int(execution.exitCode)),
                "artifact_directory": .string(runDir),
                "stderr": .string(execution.stderr)
            ])
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
    }

    private func handleWorkflowPatch(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let action = object["action"]?.stringValue ?? ""
        let directory = object["directory"]?.stringValue ?? ""
        let projectRoot = object["project_root"]?.stringValue ?? environment.projectRoot
        let outPath = object["out_path"]?.stringValue ?? ""
        let reason = object["reason"]?.stringValue ?? ""
        let driver = BurinWorkflowProposalDriver()
        do {
            try requireTrustedFolders(projectRoot)
            let record = try BurinWorkflowProposalImporter.read(
                directory: directory,
                projectRoot: projectRoot
            )
            switch action {
            case "validate", "preview":
                let report = try driver.inspect(record: record, projectRoot: projectRoot)
                return .object([
                    "text": .string(report.compactText()),
                    "valid": .bool(report.valid),
                    "json": Self.codableACP(report)
                ])
            case "apply":
                let resolvedOut = outPath.isEmpty
                    ? Self.defaultPatchOutputPath(record: record, projectRoot: projectRoot)
                    : outPath
                let receipt = try driver.apply(
                    record: record,
                    outputBundlePath: resolvedOut,
                    projectRoot: projectRoot,
                    reason: reason.isEmpty ? nil : reason
                )
                return .object([
                    "text": .string(receipt.report.compactText()),
                    "output_bundle_path": (receipt.outputBundlePath).map { .string($0) } ?? .null,
                    "json": Self.codableACP(receipt)
                ])
            case "reject":
                let report = try? driver.inspect(record: record, projectRoot: projectRoot)
                let receipt = try driver.reject(
                    record: record,
                    report: report,
                    reason: reason.isEmpty ? nil : reason
                )
                return .object([
                    "text": .string(receipt.report.compactText()),
                    "json": Self.codableACP(receipt)
                ])
            default:
                return .object(["error": .string("unknown workflow patch action '\(action)'")])
            }
        } catch {
            return .object(["error": .string(error.localizedDescription)])
        }
    }

    private static func defaultPatchOutputPath(
        record: BurinWorkflowProposalRecord,
        projectRoot: String
    ) -> String {
        let dir = (projectRoot as NSString)
            .appendingPathComponent(".burin/workflows/proposals/\(record.manifest.id)/applied")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        return (dir as NSString).appendingPathComponent("\(stamp).bundle.json")
    }

    private static func codableACP<T: Encodable>(_ value: T) -> ACPValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let acp = ACPValue(jsonObject: raw) else {
            return .null
        }
        return acp
    }
}

// MARK: - JSON bridge for ACPValue

enum ACPValueJSONBridge {
    /// Round-trip an `ACPValue` to a Foundation JSON object so it can be
    /// re-serialized with `JSONSerialization`. Mirrors the private extension
    /// in `AgentHandoffArtifact.swift`; promoted here so the prmonitor +
    /// workflow handlers can decode pipeline-supplied payloads into Swift
    /// Codable types without leaking the recursion logic to every callsite.
    static func jsonObject(of value: ACPValue) -> Any? {
        switch value {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.compactMap { ACPValueJSONBridge.jsonObject(of: $0) }
        case .object(let values):
            return values.compactMapValues { ACPValueJSONBridge.jsonObject(of: $0) }
        }
    }
}

// MARK: - Shared process shell

enum PRMonitorHostShell {
    struct Result: Sendable, Equatable {
        let exitCode: Int32
        let output: String
    }

    static func runShell(_ command: String, currentDirectory: String) async -> Result {
        #if os(Windows)
        return await run(executable: "cmd.exe", arguments: ["/C", command], currentDirectory: currentDirectory)
        #else
        return await run(executable: "/bin/sh", arguments: ["-lc", command], currentDirectory: currentDirectory)
        #endif
    }

    static let needsTrust = Result(exitCode: 126, output: "Trust this folder first.")

    static func git(_ arguments: [String], currentDirectory: String) async -> Result {
        guard ProjectGit.isAvailable else { return Result(exitCode: 127, output: "Git is unavailable.") }
        guard let launch = ProjectGit.launch(
            arguments, at: currentDirectory,
            trusted: WorkspaceTrustStore.shared.allowsProjectPrograms(in: currentDirectory)
        ) else { return needsTrust }
        return await run(
            executable: launch.executable, arguments: launch.arguments,
            currentDirectory: currentDirectory, environment: launch.environment
        )
    }

    static func run(
        executable: String, arguments: [String], currentDirectory: String, environment: [String: String]? = nil
    ) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                #if os(Windows)
                let resolvedExecutable = executable
                let resolvedArguments = arguments
                #else
                let resolvedExecutable = "/usr/bin/env"
                let resolvedArguments = [executable] + arguments
                #endif
                do {
                    let result = try SubprocessDrain.run(
                        executable: resolvedExecutable,
                        arguments: resolvedArguments,
                        currentDirectory: currentDirectory,
                        environment: environment,
                        timeout: nil,
                        standardInput: .inherit
                    )
                    let output = [
                        result.stdout,
                        result.stderr
                    ]
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    continuation.resume(returning: Result(exitCode: result.exitCode, output: output))
                } catch {
                    continuation.resume(returning: Result(exitCode: 127, output: String(describing: error)))
                }
            }
        }
    }
}

// MARK: - gh pr view --json typed contract

/// Typed decode of the `gh pr view --json …` snapshot the PR-monitor pipeline
/// consumes. The `--json` field list in `handlePRMonitorGHSnapshot` IS this
/// schema; every field is optional because `gh` omits nulls. The graceful
/// defaults and the load-bearing polymorphic hedges (`mergeable` bool-or-string,
/// review `author` object-or-string, check `name` vs legacy `context`,
/// `detailsUrl` casing) are resolved ONCE here at the decode boundary, so the
/// host handler no longer sniffs `[String: Any]` casts field by field.
/// Internal (not private) so `@testable` unit tests can exercise the contract
/// without shelling out to `gh`.
struct GHPullRequestSnapshot: Decodable {
    let number: Int?
    let title: String?
    let url: String?
    let headRefName: String?
    let baseRefName: String?
    let headRefOid: String?
    let merged: Bool?
    let mergeable: GHMergeable?
    let updatedAt: String?
    let statusCheckRollup: [GHCheck]?
    let reviews: [GHReview]?

    func acpValue(fallbackNumber: Int) -> HarnACPValue {
        .object([
            "pullRequestNumber": .int(number ?? fallbackNumber),
            "title": .string(title ?? "PR #\(fallbackNumber)"),
            "url": url.map { .string($0) } ?? .null,
            "headRef": .string(headRefName ?? "HEAD"),
            "baseRef": .string(baseRefName ?? "main"),
            "headSHA": headRefOid.map { .string($0) } ?? .null,
            "isMerged": .bool(merged ?? false),
            "mergeable": mergeable?.acpValue ?? .null,
            "checks": .array((statusCheckRollup ?? []).map { $0.acpValue }),
            "reviews": .array((reviews ?? []).map { $0.acpValue }),
            "updatedAt": updatedAt.map { .string($0) } ?? .null
        ])
    }
}

/// One `statusCheckRollup` entry. GitHub mixes CheckRun (`name`) and legacy
/// StatusContext (`context`) rows, so both are kept and coalesced.
struct GHCheck: Decodable {
    let name: String?
    let context: String?
    let workflowName: String?
    let status: String?
    let conclusion: String?
    let startedAt: String?
    let completedAt: String?
    let detailsUrl: String?
    let detailsURL: String?

    var acpValue: HarnACPValue {
        .object([
            "name": .string(name ?? context ?? "check"),
            "workflowName": workflowName.map { .string($0) } ?? .null,
            "status": .string(status ?? "UNKNOWN"),
            "conclusion": conclusion.map { .string($0) } ?? .null,
            "startedAt": startedAt.map { .string($0) } ?? .null,
            "completedAt": completedAt.map { .string($0) } ?? .null,
            "detailsURL": (detailsUrl ?? detailsURL).map { .string($0) } ?? .null
        ])
    }
}

/// One `reviews` entry.
struct GHReview: Decodable {
    let author: GHAuthor?
    let state: String?
    let submittedAt: String?

    var acpValue: HarnACPValue {
        .object([
            "author": .string(author?.login ?? "reviewer"),
            "state": .string(state ?? "COMMENTED"),
            "submittedAt": submittedAt.map { .string($0) } ?? .null
        ])
    }
}

/// `gh` returns review `author` as an object `{login}`; older payloads used a
/// bare string. Decode either into a `login`.
struct GHAuthor: Decodable {
    let login: String?

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let bareLogin = try? single.decode(String.self) {
            login = bareLogin
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        login = try container.decodeIfPresent(String.self, forKey: .login)
    }

    private enum CodingKeys: String, CodingKey { case login }
}

/// `gh` returns `mergeable` as a string enum (MERGEABLE/CONFLICTING/UNKNOWN);
/// older payloads used a bool. Both resolve to a tri-state ACP bool/null.
struct GHMergeable: Decodable {
    let acpValue: HarnACPValue

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let bool = try? single.decode(Bool.self) {
            acpValue = .bool(bool)
        } else if let string = try? single.decode(String.self) {
            switch string.uppercased() {
            case "MERGEABLE":
                acpValue = .bool(true)
            case "CONFLICTING":
                acpValue = .bool(false)
            default:
                acpValue = .null
            }
        } else {
            acpValue = .null
        }
    }
}

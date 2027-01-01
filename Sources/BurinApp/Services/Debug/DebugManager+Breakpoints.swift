//
//  DebugManager+Breakpoints.swift
//  burin
//
//  Breakpoint management, DAP event handling, data fetching, watch expressions.
//

import Foundation
import BurinCore
import LSPClient

extension DebugManager {

    // MARK: - Breakpoint management

    func toggleBreakpoint(filePath: String, line: Int) {
        var bps = breakpoints[filePath] ?? []
        if let idx = bps.firstIndex(where: { $0.line == line }) {
            bps.remove(at: idx)
        } else {
            bps.append(DebugBreakpoint(line: line))
        }
        breakpoints[filePath] = bps.isEmpty ? nil : bps

        NotificationCenter.default.post(name: .debugBreakpointsChanged, object: nil,
                                        userInfo: ["filePath": filePath])

        if isDebugging {
            Task { await syncBreakpoints(filePath: filePath) }
        }
    }

    func setConditionalBreakpoint(filePath: String, line: Int, condition: String) {
        var bps = breakpoints[filePath] ?? []
        if let idx = bps.firstIndex(where: { $0.line == line }) {
            bps[idx].condition = condition.isEmpty ? nil : condition
        } else {
            var bp = DebugBreakpoint(line: line)
            bp.condition = condition.isEmpty ? nil : condition
            bps.append(bp)
        }
        breakpoints[filePath] = bps

        NotificationCenter.default.post(name: .debugBreakpointsChanged, object: nil,
                                        userInfo: ["filePath": filePath])

        if isDebugging {
            Task { await syncBreakpoints(filePath: filePath) }
        }
    }

    func breakpointsForFile(_ filePath: String) -> [DebugBreakpoint] {
        breakpoints[filePath] ?? []
    }

    func syncBreakpoints(filePath: String) async {
        let eligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: filePath,
            languageId: ProjectStateManager.shared.effectiveLanguageId(forPath: filePath),
            displayName: ProjectStateManager.shared.effectiveDisplayName(forPath: filePath)
        )
        guard eligibility.isAllowed else { return }
        guard let client = client else { return }
        let bps = breakpoints[filePath] ?? []
        let enabledBps = bps.filter(\.enabled)
        let lines = enabledBps.map(\.line)
        let conditions = enabledBps.map { $0.condition }

        do {
            let verified = try await client.setBreakpoints(
                source: DAPSource(
                    name: URL(fileURLWithPath: filePath).lastPathComponent,
                    path: filePath
                ),
                lines: lines,
                conditions: conditions
            )
            for (i, bp) in verified.enumerated()
                where i < breakpoints[filePath]?.count ?? 0 {
                breakpoints[filePath]?[i].verified = bp.verified
            }
        } catch {
            appendOutput(category: "console", text: "Failed to sync breakpoints: \(error)")
        }
    }

    // MARK: - Event handlers

    func handleStopped(_ event: DAPStoppedEvent) {
        threadEventDates[event.threadId] = Date()

        let preservesFocus = event.preserveFocusHint == true
        let shouldInspectThread = !preservesFocus
            || event.allThreadsStopped == true
            || selectedThreadId == event.threadId

        if shouldInspectThread {
            isPaused = true
            selectedThreadId = event.threadId
            statusMessage = HarnDebugThreadPresenter.stoppedStatusMessage(for: event)
        }

        if let desc = event.description {
            appendOutput(category: "console", text: desc)
        }

        if shouldInspectThread, let id = activeDebugSessionId {
            HarnSessionRegistry.shared.updateState(id: id, state: .paused)
        }

        Task {
            await refreshThreads()
            if shouldInspectThread {
                await refreshStackTrace(threadId: event.threadId)
                await refreshWatches()
            }
        }
    }

    func handleThreadEvent(_ event: DAPThreadEvent) {
        if let threadId = event.threadId {
            threadEventDates[threadId] = Date()
        }
        Task { await refreshThreads() }
    }

    func handleContinued(_ event: DAPContinuedEvent) {
        if let threadId = event.threadId {
            threadEventDates[threadId] = Date()
        }
        if event.allThreadsContinued == true || (event.threadId != nil && event.threadId == selectedThreadId) {
            isPaused = false
            currentLine = nil
            currentFile = nil
            statusMessage = String(localized: "Running")
            if let id = activeDebugSessionId {
                HarnSessionRegistry.shared.updateState(id: id, state: .running)
            }
        }
        Task { await refreshThreads() }
    }

    func handleOutput(_ event: DAPOutputEvent) {
        let category = event.category ?? "stdout"
        let text = event.output.trimmingCharacters(in: .newlines)
        guard !text.isEmpty else { return }
        appendOutput(category: category, text: text)

        if category == "telemetry",
           let id = activeDebugSessionId,
           let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let metadata = LLMCallMetadata.parse(dapTelemetry: obj, sessionId: id) {
            llmCallMetadata[id, default: []].append(metadata)
        }

        // Track host_call activity for the status bar
        if category == "host_call" {
            if text.hasPrefix("→ ") {
                // Host call started — extract operation name
                let op = String(text.dropFirst(2))
                lastHostCallActivity = op
                lastHostCallStarted = Date()
            } else if text.hasPrefix("←") || text.hasPrefix("✗") {
                // Host call completed or failed
                lastHostCallActivity = ""
                lastHostCallStarted = nil
            }
        }
    }

    func handleTerminated() {
        appendOutput(category: "console", text: "Program terminated.")
        Task { await stopSession() }
    }

    func handleExited(_ code: Int) {
        appendOutput(category: "console", text: "Process exited with code \(code).")
    }

    // MARK: - Data fetching

    func refreshThreads() async {
        guard let client = client else { return }
        do {
            let nextThreads = try await client.threads()
            let now = Date()
            for thread in nextThreads where HarnDebugThreadPresenter.isSuspended(thread) {
                threadEventDates[thread.id] = threadEventDates[thread.id] ?? now
            }
            threads = nextThreads
        } catch {
            // threads may not be available yet
        }
    }

    func selectThread(_ thread: DAPThread) async {
        selectedThreadId = thread.id
        if HarnDebugThreadPresenter.isSuspended(thread) {
            statusMessage = HarnDebugThreadPresenter.suspendedStatusMessage(for: thread)
        }
        await refreshStackTrace(threadId: thread.id)
        await refreshWatches()
    }

    func refreshStackTrace(threadId: Int) async {
        guard let client = client else { return }
        do {
            stackFrames = try await client.stackTrace(threadId: threadId)

            guard let topFrame = stackFrames.first else {
                selectedFrameId = nil
                currentFile = nil
                currentLine = nil
                scopes.removeAll()
                variables.removeAll()
                expandedVariables.removeAll()
                return
            }

            selectedFrameId = topFrame.id
            if let source = topFrame.source, let path = source.path {
                currentFile = path
                currentLine = topFrame.line

                NotificationCenter.default.post(
                    name: .debugNavigateToLine,
                    object: window,
                    userInfo: [
                        "filePath": path,
                        "line": topFrame.line,
                        "column": topFrame.column
                    ]
                )
            }

            await refreshScopes(frameId: topFrame.id)
        } catch {
            appendOutput(category: "console", text: "Failed to get stack trace: \(error)")
        }
    }

    func selectFrame(_ frame: DAPStackFrame) async {
        selectedFrameId = frame.id
        if let source = frame.source, let path = source.path {
            currentFile = path
            currentLine = frame.line

            NotificationCenter.default.post(
                name: .debugNavigateToLine,
                object: window,
                userInfo: [
                    "filePath": path,
                    "line": frame.line,
                    "column": frame.column
                ]
            )
        }
        await refreshScopes(frameId: frame.id)
        await refreshWatches()
    }

    func refreshScopes(frameId: Int) async {
        guard let client = client else { return }
        do {
            scopes = try await client.scopes(frameId: frameId)
            variables.removeAll()
            expandedVariables.removeAll()

            for scope in scopes {
                let vars = try await client.variables(reference: scope.variablesReference)
                variables[scope.name] = vars
            }
        } catch {
            appendOutput(category: "console", text: "Failed to get variables: \(error)")
        }
    }

    func expandVariable(reference: Int) async {
        guard let client = client, reference > 0 else { return }
        do {
            let children = try await client.variables(reference: reference)
            expandedVariables[reference] = children
        } catch {
            appendOutput(category: "console", text: "Failed to expand variable: \(error)")
        }
    }

    // MARK: - Watch expressions

    func addWatch(_ expression: String) {
        watchExpressions.append(WatchExpression(expression: expression))
        if canInspectSelectedThread {
            Task { await refreshWatches() }
        }
    }

    func removeWatch(_ id: UUID) {
        watchExpressions.removeAll { $0.id == id }
    }

    func refreshWatches() async {
        guard let client = client, canInspectSelectedThread else { return }
        for i in watchExpressions.indices {
            do {
                let result = try await client.evaluate(
                    expression: watchExpressions[i].expression,
                    frameId: selectedFrameId,
                    context: "watch"
                )
                watchExpressions[i].value = result
                watchExpressions[i].error = nil
            } catch {
                watchExpressions[i].value = nil
                watchExpressions[i].error = error.localizedDescription
            }
        }
    }

    // MARK: - Helpers

    func appendOutput(category: String, text: String) {
        outputLog.append(DebugOutputEntry(
            timestamp: Date(),
            category: category,
            text: text
        ))
        if outputLog.count > 5000 {
            outputLog.removeFirst(outputLog.count - 5000)
        }
        let level: HarnLogLevel = category == "stderr" ? .error : .info
        HarnLogStream.shared.append(
            sessionId: activeDebugSessionId,
            source: .dapOutput(category),
            level: level,
            message: text
        )
    }

    func clearOutput() {
        outputLog.removeAll()
    }
}

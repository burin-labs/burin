//
//  GhostTextService.swift
//  burin
//
//  LLM-powered inline code suggestions ("ghost text"). Routes through
//  Harn's `oneshot/ghost-text.harn` pipeline so any provider Harn knows
//  about (Anthropic, OpenAI, Ollama, llama.cpp, MLX, ...) can serve
//  completions through the same FIM call. Settings live in
//  `CompletionModelSettings` (provider/model selection) and
//  `InlineCompletionPolicy` (latency budget, cost cap, language gating,
//  replay tape mode, trust-graph emission).
//

import Foundation
import BurinCore

/// Carries an inline-completion suggestion together with the audit
/// handle for the replay tape entry. The editor coordinator hands the
/// handle back via `recordDecision(...)` when the user accepts or
/// dismisses the suggestion so the tape captures the full lifecycle.
struct GhostTextSuggestion {
    let text: String
    let replayHandle: InlineCompletionReplayRecorder.Handle?
}

@MainActor
class GhostTextService {
    private struct CacheKey: Hashable {
        let prefix: String
        let suffix: String
        let symbolContext: String
        let language: String
    }

    private struct CacheEntry {
        let suggestion: String
        let insertedAt: Date
    }

    private enum CompletionRace {
        case result(GhostTextCompletion?)
        case timeout
    }

    private struct PromptParts {
        let prefix: String
        let suffix: String
        let cacheKey: CacheKey
        let filePath: String
        let cursorOffset: Int
        let hasCodebaseContext: Bool
    }

    private struct ResolvedRequest {
        let prompt: PromptParts
        let route: CompletionModelRoute
        let provider: GhostTextProvider
        let isLocal: Bool
        let replayMode: InlineCompletionReplayMode
        let projectRoot: String?
        let language: String
        let governance: InlineCompletionGovernancePolicy
    }

    private static let cacheLimit = 128
    private static let cacheTTL: TimeInterval = 10 * 60

    private var currentTask: Task<Void, Never>?
    private var cache: [CacheKey: CacheEntry] = [:]
    private var cacheOrder: [CacheKey] = []
    private var provider: GhostTextProvider?
    private let telemetry: GhostTextTelemetry
    private let defaults: UserDefaults
    private let recorder: InlineCompletionReplayRecorder

    /// Cancel any pending request.
    func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }

    init(
        telemetry: GhostTextTelemetry? = nil,
        defaults: UserDefaults = .standard,
        recorder: InlineCompletionReplayRecorder? = nil,
        provider: GhostTextProvider? = nil
    ) {
        self.telemetry = telemetry ?? GhostTextTelemetry.shared
        self.defaults = defaults
        self.recorder = recorder ?? .shared
        self.provider = provider
    }

    // MARK: - Context Building

    /// Build rich context for ghost text completion, including imports, enclosing scope, and surrounding code.
    func buildContextForGhostText(
        content: String,
        cursorOffset: Int,
        filePath: String,
        language: String
    ) -> String {
        let lines = content.components(separatedBy: "\n")
        let lineStarts = utf16LineStarts(for: lines)
        let cursorLine = lineIndex(forUTF16Offset: cursorOffset, lineStarts: lineStarts)

        // Get surrounding context (20 lines before, 5 lines after)
        let startLine = max(0, cursorLine - 20)
        let endLine = min(lines.count, cursorLine + 5)
        let contextLines = Array(lines[startLine..<endLine])

        // Find imports (first 30 lines)
        let imports = lines.prefix(30).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("import ") || trimmed.hasPrefix("from ") ||
                   trimmed.hasPrefix("require(") || trimmed.hasPrefix("use ")
        }.joined(separator: "\n")

        // Find enclosing function/class
        var enclosingScope = ""
        for i in stride(from: cursorLine, through: max(0, cursorLine - 50), by: -1) {
            guard i < lines.count else { continue }
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("func ") || line.hasPrefix("class ") || line.hasPrefix("struct ") ||
               line.hasPrefix("def ") || line.hasPrefix("function ") || line.hasPrefix("const ") ||
               line.hasPrefix("export ") {
                enclosingScope = line
                break
            }
        }

        let symbols = nearbySymbolContext(lines: lines, cursorLine: cursorLine)

        return """
Language: \(language)
File: \(URL(fileURLWithPath: filePath).lastPathComponent)
Imports:
\(imports)
Scope: \(enclosingScope)
Nearby symbols:
\(symbols)

Context:
\(contextLines.joined(separator: "\n"))
"""
    }

    func nearbySymbolContext(lines: [String], cursorLine: Int) -> String {
        let startLine = max(0, cursorLine - 80)
        let endLine = min(lines.count, cursorLine + 20)
        let candidates = lines[startLine..<endLine].compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let prefixes = [
                "func ", "class ", "struct ", "enum ", "protocol ", "extension ",
                "def ", "function ", "const ", "let ", "var "
            ]
            guard prefixes.contains(where: { trimmed.hasPrefix($0) }) else { return nil }
            return trimmed
        }
        return candidates.prefix(24).joined(separator: "\n")
    }

    /// Build prefix and suffix strings around the cursor for the completion prompt.
    func buildPrefixSuffix(content: String, cursorPosition: Int) -> (prefix: String, suffix: String) {
        let lines = content.components(separatedBy: "\n")
        let lineStarts = utf16LineStarts(for: lines)
        let safePosition = clampedUTF16Offset(cursorPosition, in: content)
        let cursorLine = lineIndex(forUTF16Offset: safePosition, lineStarts: lineStarts)

        let beforeStart = max(0, cursorLine - 20)
        let afterEnd = min(lines.count, cursorLine + 6)

        let beforeLines = lines[beforeStart..<cursorLine]
        let currentLine = cursorLine < lines.count ? lines[cursorLine] : ""

        let cursorCol = max(0, min(safePosition - lineStarts[cursorLine], (currentLine as NSString).length))
        let currentLineNSString = currentLine as NSString
        let beforeCursor = currentLineNSString.substring(to: cursorCol)
        let afterCursor = currentLineNSString.substring(from: cursorCol)

        let afterLines = lines[(cursorLine + 1)..<afterEnd]

        let prefix = (Array(beforeLines) + [beforeCursor]).joined(separator: "\n")
        let suffix = ([afterCursor] + Array(afterLines)).joined(separator: "\n")

        return (prefix, suffix)
    }

    /// Check whether the cursor is at a position where ghost text makes sense
    /// (end of a word or end of a line, not mid-token).
    func shouldShowGhostText(content: String, cursorPosition: Int) -> Bool {
        let nsContent = content as NSString
        guard cursorPosition >= 0, cursorPosition <= nsContent.length else { return false }

        // Allow at end of file
        if cursorPosition == nsContent.length { return true }

        // Character after cursor
        let characterRange = nsContent.rangeOfComposedCharacterSequence(at: cursorPosition)
        let nextChar = nsContent.substring(with: characterRange)

        // At end of line
        if nextChar == "\n" { return true }

        // At end of word: next char is whitespace or punctuation
        if nextChar.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { return true }
        let tokenCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        if nextChar.rangeOfCharacter(from: tokenCharacters.inverted) != nil { return true }

        // Mid-token: don't show
        return false
    }

    /// Request a ghost text completion. Calls `completion` on the main
    /// actor with a `GhostTextSuggestion` carrying both the rendered
    /// text and a recorder handle the editor must hand back when the
    /// user accepts or dismisses the suggestion (so the replay tape
    /// captures the decision, not just the offer).
    func requestCompletion(
        content: String,
        cursorPosition: Int,
        filePath: String,
        projectRoot: String?,
        completion: @escaping (GhostTextSuggestion?) -> Void
    ) {
        let requestStart = Date()
        telemetry.recordRequest()
        cancel()

        guard let request = resolveRequest(
            content: content,
            cursorPosition: cursorPosition,
            filePath: filePath,
            projectRoot: projectRoot
        ) else {
            completion(nil)
            return
        }

        if let cached = cachedSuggestion(for: request.prompt.cacheKey) {
            let latencyMs = elapsedMs(since: requestStart)
            telemetry.recordCacheHit(latencyMs: latencyMs)
            completion(makeSuggestion(text: cached, request: request, cached: true, latencyMs: latencyMs, usage: .noInference))
            return
        }

        let latencyBudget = min(
            InlineCompletionPolicy.latencyBudgetMs(defaults: defaults),
            request.governance.maxLatencyMs
        )
        currentTask = Task {
            await self.dispatchProviderCall(
                request: request,
                latencyBudget: latencyBudget,
                requestStart: requestStart,
                completion: completion
            )
        }
    }

    private func resolveRequest(
        content: String,
        cursorPosition: Int,
        filePath: String,
        projectRoot: String?
    ) -> ResolvedRequest? {
        guard shouldShowGhostText(content: content, cursorPosition: cursorPosition) else { return nil }
        let governance = InlineCompletionPolicy.effectiveGovernance(
            projectRoot: projectRoot,
            defaults: defaults
        )
        guard !InlineCompletionPolicy.isCostCapBlocking(cap: governance.maxCostPer1kUSD, telemetry: telemetry) else {
            return nil
        }

        let route = CompletionModelSettings.route(defaults: defaults)
        if let provider, provider.modelID != route.modelID || provider.providerName != route.providerName {
            resetProvider()
        }
        if provider == nil {
            provider = selectGhostTextProvider(defaults: defaults, projectRoot: projectRoot)
        }
        guard let provider else { return nil }

        let language = completionLanguage(for: filePath)
        guard InlineCompletionPolicy.isLanguageEnabled(language, defaults: defaults) else { return nil }

        let prompt = makePromptParts(
            content: content,
            cursorPosition: cursorPosition,
            filePath: filePath,
            language: language,
            includeIntelliSenseContext: governance.codebaseContextAllowed
        )
        let promptChars = prompt.prefix.count + prompt.suffix.count
        let decision = InlineCompletionPolicy.decision(
            policy: governance,
            language: language,
            route: route,
            promptChars: promptChars,
            hasCodebaseContext: prompt.hasCodebaseContext
        )
        guard decision.allowed else { return nil }
        return ResolvedRequest(
            prompt: prompt,
            route: route,
            provider: provider,
            isLocal: InlineCompletionPolicy.isLocalProvider(route.provider),
            replayMode: governance.replayMode,
            projectRoot: projectRoot,
            language: language,
            governance: governance
        )
    }

    private func dispatchProviderCall(
        request: ResolvedRequest,
        latencyBudget: Int,
        requestStart: Date,
        completion: @escaping (GhostTextSuggestion?) -> Void
    ) async {
        let outcome = await runProviderWithBudget(
            request.provider,
            prompt: request.prompt,
            language: request.language,
            budgetMs: latencyBudget
        )
        let observedResult: GhostTextCompletion?
        switch outcome {
        case .result(let result): observedResult = result
        case .timeout: observedResult = nil
        }
        recorder.recordModelUsage(
            provider: observedResult?.provider ?? request.route.providerName,
            model: observedResult?.model ?? request.route.modelID,
            usage: observedResult?.usage,
            contextHash: InlineCompletionReplayRecorder.contextHash(
                prefix: request.prompt.cacheKey.prefix, suffix: request.prompt.cacheKey.suffix,
                modelID: observedResult?.model ?? request.route.modelID, language: request.language
            ),
            projectRoot: request.projectRoot
        )
        let timedOut: Bool
        switch outcome {
        case .timeout: timedOut = true
        case .result: timedOut = false
        }
        telemetry.recordModelResult(GhostTextModelTelemetryResult(
            suggestion: Task.isCancelled ? nil : observedResult?.suggestion,
            usage: observedResult?.usage,
            latencyMs: timedOut ? Double(latencyBudget) : elapsedMs(since: requestStart),
            timedOut: timedOut
        ))
        guard !Task.isCancelled else { return }
        switch outcome {
        case .result(let result):
            let latencyMs = elapsedMs(since: requestStart)
            let suggestion = result?.suggestion
            if let suggestion, !suggestion.isEmpty {
                store(suggestion, for: request.prompt.cacheKey)
                if let result {
                    completion(makeSuggestion(
                        text: suggestion, request: request, cached: false, latencyMs: latencyMs,
                        usage: result.usage, provider: result.provider, model: result.model
                    ))
                } else {
                    completion(nil)
                }
            } else {
                completion(nil)
            }
        case .timeout:
            completion(nil)
        }
    }

    private func makeSuggestion(
        text: String,
        request: ResolvedRequest,
        cached: Bool,
        latencyMs: Double,
        usage: InlineCompletionUsage,
        provider: String? = nil,
        model: String? = nil
    ) -> GhostTextSuggestion {
        let event = InlineCompletionReplayRecorder.ShownEvent(
            language: request.language,
            filePath: request.prompt.filePath,
            cursorOffset: request.prompt.cursorOffset,
            provider: provider ?? request.route.providerName,
            modelID: model ?? request.route.modelID,
            local: request.isLocal,
            prefix: request.prompt.cacheKey.prefix,
            suffix: request.prompt.cacheKey.suffix,
            suggestion: text,
            cached: cached,
            timedOut: false,
            latencyMs: latencyMs,
            usage: usage
        )
        let handle = recorder.recordShown(
            event,
            projectRoot: request.projectRoot,
            replayMode: request.replayMode,
            emitToTrustGraph: request.governance.emitTrustEvents
        )
        return GhostTextSuggestion(text: text, replayHandle: handle)
    }

    /// Force a provider refresh (e.g., when settings change).
    func resetProvider() {
        provider = nil
        cache.removeAll()
        cacheOrder.removeAll()
    }

    private func cachedSuggestion(for key: CacheKey) -> String? {
        guard let entry = cache[key] else { return nil }
        guard Date().timeIntervalSince(entry.insertedAt) <= Self.cacheTTL else {
            cache[key] = nil
            cacheOrder.removeAll { $0 == key }
            return nil
        }
        return entry.suggestion
    }

    private func store(_ suggestion: String, for key: CacheKey) {
        cache[key] = CacheEntry(suggestion: suggestion, insertedAt: Date())
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        while cacheOrder.count > Self.cacheLimit, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cache[oldest] = nil
        }
    }

    private func makePromptParts(
        content: String,
        cursorPosition: Int,
        filePath: String,
        language: String,
        includeIntelliSenseContext: Bool
    ) -> PromptParts {
        let richContext = buildContextForGhostText(
            content: content,
            cursorOffset: cursorPosition,
            filePath: filePath,
            language: language
        )
        let lspContext: String
        if includeIntelliSenseContext {
            lspContext = LSPContextProvider.shared
                .cachedContext(for: filePath)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            lspContext = ""
        }
        let hasIntelliSenseContext = !lspContext.isEmpty
        let editorContext = lspContext.isEmpty ? richContext : """
        \(richContext)

        IntelliSense context:
        \(lspContext)
        """
        let (codeBefore, codeAfter) = buildPrefixSuffix(content: content, cursorPosition: cursorPosition)
        return PromptParts(
            prefix: """
            \(editorContext)

            Code before cursor:
            ```
            \(codeBefore)
            ```
            """,
            suffix: """
            Code after cursor:
            ```
            \(codeAfter)
            ```
            """,
            cacheKey: CacheKey(
                prefix: codeBefore,
                suffix: codeAfter,
                symbolContext: symbolContext(from: editorContext),
                language: language
            ),
            filePath: filePath,
            cursorOffset: cursorPosition,
            hasCodebaseContext: hasIntelliSenseContext
        )
    }

    private func runProviderWithBudget(
        _ provider: GhostTextProvider,
        prompt: PromptParts,
        language: String,
        budgetMs: Int
    ) async -> CompletionRace {
        await withTaskGroup(of: CompletionRace.self) { group in
            group.addTask {
                .result(await provider.complete(prefix: prompt.prefix, suffix: prompt.suffix, language: language, path: prompt.filePath))
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budgetMs) * 1_000_000)
                return .timeout
            }
            let first = await group.next() ?? .timeout
            group.cancelAll()
            return first
        }
    }

    private func completionLanguage(for filePath: String) -> String {
        let fileExt = (filePath as NSString).pathExtension
        return LanguageRegistry.shared.language(forExtension: fileExt)?.id ?? fileExt
    }

    private func symbolContext(from richContext: String) -> String {
        guard let range = richContext.range(of: "Nearby symbols:\n") else { return "" }
        let tail = richContext[range.upperBound...]
        guard let contextRange = tail.range(of: "\n\nContext:") else { return String(tail) }
        return String(tail[..<contextRange.lowerBound])
    }

    private func clampedUTF16Offset(_ offset: Int, in content: String) -> Int {
        max(0, min(offset, (content as NSString).length))
    }

    private func utf16LineStarts(for lines: [String]) -> [Int] {
        var starts: [Int] = []
        var offset = 0
        for line in lines {
            starts.append(offset)
            offset += (line as NSString).length + 1
        }
        return starts.isEmpty ? [0] : starts
    }

    private func lineIndex(forUTF16Offset offset: Int, lineStarts: [Int]) -> Int {
        guard !lineStarts.isEmpty else { return 0 }
        var low = 0
        var high = lineStarts.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if lineStarts[mid] <= offset {
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return max(0, min(high, lineStarts.count - 1))
    }
}

private func elapsedMs(since date: Date) -> Double {
    Date().timeIntervalSince(date) * 1_000
}

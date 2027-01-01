//
//  CodebaseOnboarding.swift
//  BurinCore
//
//  Generates product/engineering questions about the codebase based on
//  recently edited and least-recently edited files. Answers from the user
//  are stored as persistent context that enriches future agent runs.
//
//  Design:
//    1. Analyze git history to find recently + stale files
//    2. Cross-reference with scan result for symbols + structure
//    3. Generate 3 focused questions about architecture, intent, or patterns
//    4. Store answers in .burin/onboarding/ as persistent context
//    5. Inject stored answers into planner/executor prompts
//

import Foundation

/// A question generated about the codebase for the user to answer.
public struct OnboardingQuestion: Codable {
    /// The question text
    public let question: String
    /// Why we're asking (shown as hint to user)
    public let reason: String
    /// Which files/directories this question relates to
    public let relatedPaths: [String]
    /// Category: architecture, intent, convention, dependency
    public let category: String
}

/// A stored answer from a previous onboarding session.
public struct OnboardingAnswer: Codable {
    public let question: String
    public let answer: String
    public let relatedPaths: [String]
    public let category: String
    public let timestamp: Date
}

/// Generates and manages codebase onboarding questions.
public class CodebaseOnboarding {

    private let projectRoot: String
    private let scanResult: ScanResult?

    public init(projectRoot: String, scanResult: ScanResult? = nil) {
        self.projectRoot = projectRoot
        self.scanResult = scanResult
    }

    // MARK: - Question Generation

    /// Generate up to 3 onboarding questions based on git history and scan results.
    /// Questions focus on areas the agent is least confident about.
    public func generateQuestions(task: String? = nil) -> [OnboardingQuestion] {
        let recentFiles = gitRecentlyEdited(limit: 15)
        let staleFiles = gitLeastRecentlyEdited(limit: 15)
        let existingAnswers = loadAnswers()
        let answeredPaths = Set(existingAnswers.flatMap(\.relatedPaths))

        var questions: [OnboardingQuestion] = []

        // 1. Architecture question from stale high-importance files
        if let archQ = architectureQuestion(staleFiles: staleFiles, answeredPaths: answeredPaths) {
            questions.append(archQ)
        }

        // 2. Intent question from recently edited files
        if let intentQ = intentQuestion(recentFiles: recentFiles, task: task, answeredPaths: answeredPaths) {
            questions.append(intentQ)
        }

        // 3. Convention question from directory patterns
        if let convQ = conventionQuestion(recentFiles: recentFiles, staleFiles: staleFiles, answeredPaths: answeredPaths) {
            questions.append(convQ)
        }

        return Array(questions.prefix(3))
    }

    // MARK: - Question Strategies

    private func architectureQuestion(staleFiles: [GitFileInfo], answeredPaths: Set<String>) -> OnboardingQuestion? {
        // Find stale files that are high-connectivity (many importers)
        let candidates = staleFiles.filter { file in
            !answeredPaths.contains(file.path) &&
            !file.path.contains(".test.") &&
            !file.path.contains("__tests__")
        }

        // Pick the file with highest symbol count (proxy for importance)
        guard let target = candidates.first(where: { file in
            scanResult?.symbols.contains { $0.filePath.hasSuffix(file.path) } ?? false
        }) ?? candidates.first else { return nil }

        let dirPath = (target.path as NSString).deletingLastPathComponent
        return OnboardingQuestion(
            question: "What is the role of `\(target.path)` in the system? Is it actively used, deprecated, or being replaced?",
            reason: "This file hasn't been edited in \(target.daysSinceEdit) days but is imported by other modules",
            relatedPaths: [target.path, dirPath],
            category: "architecture"
        )
    }

    private func intentQuestion(recentFiles: [GitFileInfo], task: String?, answeredPaths: Set<String>) -> OnboardingQuestion? {
        // Find directories with recent activity that haven't been explained
        let recentDirs = Set(recentFiles.map { ($0.path as NSString).deletingLastPathComponent })
            .filter { !answeredPaths.contains($0) }
            .sorted()

        guard let targetDir = recentDirs.first else { return nil }
        let filesInDir = recentFiles.filter { ($0.path as NSString).deletingLastPathComponent == targetDir }
        let fileNames = filesInDir.prefix(3).map { URL(fileURLWithPath: $0.path).lastPathComponent }

        return OnboardingQuestion(
            question: "What ongoing work is happening in `\(targetDir)/`? Files like \(fileNames.joined(separator: ", ")) were recently changed.",
            reason: "Understanding the intent behind recent changes helps the agent avoid conflicts",
            relatedPaths: [targetDir] + filesInDir.map(\.path),
            category: "intent"
        )
    }

    private func conventionQuestion(recentFiles: [GitFileInfo], staleFiles: [GitFileInfo], answeredPaths: Set<String>) -> OnboardingQuestion? {
        // Look for test directories or config files that establish conventions
        let allFiles = recentFiles + staleFiles
        let testDirs = Set(allFiles.filter { $0.path.contains("test") || $0.path.contains("__tests__") }
            .map { ($0.path as NSString).deletingLastPathComponent })
            .filter { !answeredPaths.contains($0) }

        if let testDir = testDirs.first {
            return OnboardingQuestion(
                question: "Are there any special conventions for tests in `\(testDir)/`? (e.g., required setup, fixtures, naming patterns, or shared helpers)",
                reason: "Following existing test conventions prevents the agent from creating incompatible tests",
                relatedPaths: [testDir],
                category: "convention"
            )
        }

        // Fallback: ask about project-wide conventions
        guard !answeredPaths.contains(projectRoot) else { return nil }
        return OnboardingQuestion(
            question: "Are there any project-wide coding conventions or patterns the agent should follow? (e.g., error handling style, logging, naming)",
            reason: "Knowing project conventions helps the agent write consistent code",
            relatedPaths: [projectRoot],
            category: "convention"
        )
    }

    // MARK: - Git History

    struct GitFileInfo {
        let path: String
        let daysSinceEdit: Int
        let lastAuthor: String
    }

    private func gitRecentlyEdited(limit: Int) -> [GitFileInfo] {
        return gitFilesByRecency(recent: true, limit: limit)
    }

    private func gitLeastRecentlyEdited(limit: Int) -> [GitFileInfo] {
        return gitFilesByRecency(recent: false, limit: limit)
    }

    private func gitFilesByRecency(recent: Bool, limit: Int) -> [GitFileInfo] {
        // Get all tracked files with their last commit date
        guard let launch = ProjectGit.launch(
            ["-C", projectRoot, "log", "--format=%H", "--diff-filter=ACMR", "--name-only", "-n", "200"],
            at: projectRoot, trusted: WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot)
        ), let result = try? SubprocessDrain.run(
            executable: launch.executable,
            arguments: launch.arguments,
            currentDirectory: nil,
            environment: launch.environment,
            timeout: nil,
            standardInput: .inherit,
            outputMode: .discardStderr
        ), let output = String(data: result.stdoutData, encoding: .utf8) else { return [] }

        // Parse git log output: alternating commit hash and file paths
        var fileLastSeen: [String: Int] = [:]  // path -> commit index (0 = most recent)
        var commitIndex = 0
        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.count == 40 && trimmed.allSatisfy({ $0.isHexDigit }) {
                commitIndex += 1
                continue
            }
            // It's a file path
            if fileLastSeen[trimmed] == nil {
                fileLastSeen[trimmed] = commitIndex
            }
        }

        let sorted: [(String, Int)]
        if recent {
            sorted = fileLastSeen.sorted { $0.value < $1.value }
        } else {
            sorted = fileLastSeen.sorted { $0.value > $1.value }
        }

        return sorted.prefix(limit).map { (path, idx) in
            GitFileInfo(path: path, daysSinceEdit: idx, lastAuthor: "")
        }
    }

    // MARK: - Persistence

    private var onboardingDir: String {
        (projectRoot as NSString).appendingPathComponent(".burin/onboarding")
    }

    /// Load previously stored answers.
    public func loadAnswers() -> [OnboardingAnswer] {
        let dir = onboardingDir
        guard FileManager.default.fileExists(atPath: dir) else { return [] }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("answers.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([OnboardingAnswer].self, from: data)) ?? []
    }

    /// Save an answer for a question.
    public func saveAnswer(question: OnboardingQuestion, answer: String) {
        var answers = loadAnswers()
        // Replace existing answer for same question
        answers.removeAll { $0.question == question.question }
        answers.append(OnboardingAnswer(
            question: question.question,
            answer: answer,
            relatedPaths: question.relatedPaths,
            category: question.category,
            timestamp: Date()
        ))

        let dir = onboardingDir
        _ = try? BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: projectRoot,
            relativePath: "onboarding"
        )
        let url = URL(fileURLWithPath: dir).appendingPathComponent("answers.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(answers) {
            try? data.write(to: url)
        }
    }

    /// Format stored answers as context for injection into agent prompts.
    /// Returns nil if no answers exist.
    public func contextForPrompt() -> String? {
        let answers = loadAnswers()
        guard !answers.isEmpty else { return nil }

        // Only include answers less than 30 days old
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        let recent = answers.filter { $0.timestamp > cutoff }
        guard !recent.isEmpty else { return nil }

        var context = "# Codebase context (from developer)\n"
        for answer in recent {
            let paths = answer.relatedPaths.prefix(2).joined(separator: ", ")
            context += "\n**Q: \(answer.question)**\n"
            context += "A: \(answer.answer)\n"
            if !paths.isEmpty {
                context += "_Relates to: \(paths)_\n"
            }
        }
        return context
    }
}

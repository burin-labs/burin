import BurinCore
import SwiftUI
import os
import LSPClient

private let projectSearchLogger = Logger(subsystem: "com.burin.code", category: "ProjectSearch")

struct SearchResult: Identifiable, Sendable {
    let id = UUID()
    let filePath: String
    let relativePath: String
    let lineNumber: Int
    let lineContent: String
    let matchRange: NSRange?
}

struct LanguageFilter: Identifiable, Hashable {
    let id: String
    let displayName: String
    let extensions: Set<String>
    let icon: String
    let iconColor: Color

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: LanguageFilter, rhs: LanguageFilter) -> Bool { lhs.id == rhs.id }

    static func buildFilterList() -> [LanguageFilter] {
        let orderedIds = [
            "swift", "typescript", "javascript", "python", "rust", "go",
            "c", "cpp", "html", "css", "json", "yaml", "markdown", "shell"
        ]
        return orderedIds.compactMap { id in
            LanguageRegistry.shared.languages.first { $0.id == id }.map {
                LanguageFilter(id: $0.id, displayName: $0.displayName, extensions: Set($0.extensions),
                               icon: $0.icon, iconColor: $0.iconColor)
            }
        }
    }
}

private struct ProjectSearchRequest: Sendable, Equatable {
    let query: String
    let root: String
    let caseSensitive: Bool
    let regex: Bool
    let wholeWord: Bool
    let include: String
    let exclude: String
    let extensions: Set<String>?
}

@MainActor
class ProjectSearchModel: ObservableObject {
    @Published var query = ""
    @Published var results: [SearchResult] = [] {
        didSet { groupedResults = Dictionary(grouping: results, by: \.filePath) }
    }
    @Published private(set) var groupedResults: [String: [SearchResult]] = [:]
    @Published private(set) var isSearching = false
    @Published private(set) var isTruncated = false
    @Published var selectedLanguageFilter: String?
    @Published var caseSensitive = false
    @Published var useRegex = false
    @Published var wholeWord = false
    @Published var includePattern = ""
    @Published var excludePattern = ""
    @Published var replaceText = ""
    @Published var showReplace = false
    @Published var collapsedFiles: Set<String> = []
    let languageFilters = LanguageFilter.buildFilterList()
    var projectRoot = ""
    private var searchTask: Task<Void, Never>?
    private var completedRequest: ProjectSearchRequest?

    var resultCount: Int { results.count }
    var fileCount: Int { groupedResults.count }
    var allowedExtensions: Set<String>? {
        languageFilters.first { $0.id == selectedLanguageFilter }?.extensions
    }
    private var request: ProjectSearchRequest {
        ProjectSearchRequest(query: query.trimmingCharacters(in: .whitespaces), root: projectRoot,
                             caseSensitive: caseSensitive, regex: useRegex, wholeWord: wholeWord,
                             include: includePattern.trimmingCharacters(in: .whitespaces),
                             exclude: excludePattern.trimmingCharacters(in: .whitespaces), extensions: allowedExtensions)
    }
    var canReplaceAll: Bool {
        !results.isEmpty && !isSearching && !isTruncated && completedRequest == request
    }

    func search() {
        searchTask?.cancel()
        let request = request
        guard !request.query.isEmpty, !request.root.isEmpty else {
            results = []
            isSearching = false
            isTruncated = false
            completedRequest = nil
            return
        }
        isSearching = true
        let work = Task.detached(priority: .userInitiated) { ProjectFileSearch.find(request) }
        searchTask = Task {
            let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            results = Array(found.prefix(ProjectFileSearch.resultLimit))
            isTruncated = found.count > ProjectFileSearch.resultLimit
            completedRequest = request
            isSearching = false
        }
    }

    func cancel() { searchTask?.cancel(); isSearching = false }

    func replaceAll() {
        guard canReplaceAll,
              let pattern = SearchPattern(query: request.query, caseSensitive: caseSensitive, regex: useRegex, wholeWord: wholeWord)
        else { return }
        var replaced = 0
        var failures: [String: Error] = [:]
        for (filePath, _) in groupedResults {
            do {
                // Every line, not the line numbers found: an open tab's unsaved
                // edits can have moved them.
                var found = 0
                try ProjectFileEditor.change(filePath) { content in
                    var lines = content.components(separatedBy: "\n")
                    for index in lines.indices where pattern.firstRange(in: lines[index]) != nil {
                        lines[index] = pattern.replacing(lines[index], with: replaceText)
                        found += 1
                    }
                    return lines.joined(separator: "\n")
                }
                replaced += found
            } catch {
                failures[filePath] = error
                projectSearchLogger.error("Failed to replace in \(filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
        ProjectFileEditor.warn(about: failures)
        if failures.isEmpty, replaced != resultCount {
            NotificationManager.shared.addNotification(.warning(String(
                localized: "Replaced matches on \(replaced) lines. The results listed \(resultCount), because files have changed since the search."
            )))
        }
        search()
    }
}

/// File eligibility, bounded reads and matching have one owner off the UI executor.
private enum ProjectFileSearch {
    static let resultLimit = 500
    private static let skippedDirectories: Set<String> = [
        ".git", ".build", "node_modules", ".swiftpm", "DerivedData", "__pycache__", ".cache", "Pods", "Carthage"
    ]

    static func find(_ request: ProjectSearchRequest) -> [SearchResult] {
        guard let pattern = SearchPattern(query: request.query, caseSensitive: request.caseSensitive,
                                          regex: request.regex, wholeWord: request.wholeWord) else { return [] }
        let include = request.include.isEmpty ? nil : GlobMatcher(pattern: request.include, options: .matchBasename)
        let exclude = request.exclude.isEmpty ? nil : GlobMatcher(pattern: request.exclude, options: .matchBasename)
        let root = URL(fileURLWithPath: request.root).resolvingSymlinksInPath()
        let paths = gitFiles(root.path) ?? filesystemFiles(root)
        var results: [SearchResult] = []
        for path in paths {
            guard !Task.isCancelled else { return [] }
            if let extensions = request.extensions, !extensions.contains((path as NSString).pathExtension.lowercased()) { continue }
            if let include, !include.matches(path) { continue }
            if let exclude, exclude.matches(path) { continue }
            let fullPath = root.appendingPathComponent(path).path
            guard let content = readText(fullPath) else { continue }
            for (index, line) in content.components(separatedBy: "\n").enumerated() {
                guard !Task.isCancelled else { return [] }
                guard let match = pattern.firstRange(in: line) else { continue }
                let start = line.index(match.lowerBound, offsetBy: -80, limitedBy: line.startIndex) ?? line.startIndex
                let end = line.index(match.lowerBound, offsetBy: 160, limitedBy: line.endIndex) ?? line.endIndex
                results.append(SearchResult(filePath: fullPath, relativePath: path, lineNumber: index + 1,
                                            lineContent: String(line[start..<end]),
                                            matchRange: NSRange(location: line[start..<match.lowerBound].utf16.count,
                                                                length: line[match].utf16.count)))
                if results.count > resultLimit { return results }
            }
        }
        return results
    }

    static func readText(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1_000_000) ?? Data(),
              data.count < 1_000_000, !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func gitFiles(_ root: String) -> [String]? {
        guard let launch = ProjectGit.launch(
            ["-C", root, "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            at: root, trusted: false
        ) else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.environment = launch.environment
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try ChildProcessLaunch.launch(process)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let output = String(data: data, encoding: .utf8) else { return nil }
            return output.split(separator: "\0").map(String.init)
        } catch { return nil }
    }

    private static func filesystemFiles(_ root: URL) -> [String] {
        guard let entries = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var paths: [String] = []
        for case let path as String in entries {
            guard !Task.isCancelled else { return [] }
            let name = (path as NSString).lastPathComponent
            if name.hasPrefix(".") || skippedDirectories.contains(name) { entries.skipDescendants(); continue }
            if entries.fileAttributes?[.type] as? FileAttributeType != .typeDirectory { paths.append(path) }
        }
        return paths.sorted()
    }
}

//
//  AgentOutputStyleStore.swift
//  BurinCore
//
//  Markdown output-style personas loaded from `.burin/output-styles/*.md`.
//

import Foundation

public enum AgentOutputStyleScope: String, CaseIterable, Codable, Sendable {
    case project
    case user
}

public struct AgentOutputStyleRecord: Equatable, Identifiable, Sendable {
    public let id: String
    public let scope: AgentOutputStyleScope
    public let path: String
    public var name: String
    public var body: String

    public init(id: String, scope: AgentOutputStyleScope, path: String, name: String, body: String) {
        self.id = id
        self.scope = scope
        self.path = path
        self.name = name
        self.body = body
    }
}

public enum AgentOutputStyleStoreError: LocalizedError, Equatable {
    case emptyWorkspaceRoot
    case emptyStyle
    case invalidID(String)
    case pathOutsideRoot(path: String, root: String)

    public var errorDescription: String? {
        switch self {
        case .emptyWorkspaceRoot:
            return "Workspace root was empty."
        case .emptyStyle:
            return "Output style was empty."
        case .invalidID(let id):
            return "Output style id contains unsupported characters: '\(id)'."
        case .pathOutsideRoot(let path, let root):
            return "Output style path '\(path)' is outside root '\(root)'."
        }
    }
}

public final class AgentOutputStyleStore {
    private let fileManager: FileManager
    private let homeDirectory: URL
    private let activeFileName = ".active"

    public init(
        fileManager: FileManager = .default,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
    }

    public func listStyles(workspaceRoot: String) throws -> [AgentOutputStyleRecord] {
        let roots = try styleRoots(workspaceRoot: workspaceRoot)
        var records: [AgentOutputStyleRecord] = []
        let scopes: [AgentOutputStyleScope] =
            WorkspaceTrustStore.shared.allowsProjectPrograms(in: workspaceRoot) ? [.project, .user] : [.user]
        for scope in scopes {
            guard let root = roots[scope] else { continue }
            records.append(contentsOf: readStyles(scope: scope, directory: root))
        }
        return records.sorted {
            if $0.scope != $1.scope { return $0.scope == .project }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public func saveStyle(
        id rawID: String,
        scope: AgentOutputStyleScope,
        name: String,
        body: String,
        workspaceRoot: String
    ) throws -> AgentOutputStyleRecord {
        let id = normalizedID(rawID.isEmpty ? name : rawID)
        guard id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw AgentOutputStyleStoreError.invalidID(rawID)
        }
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else { throw AgentOutputStyleStoreError.emptyStyle }
        let path = try pathForID(id, scope: scope, workspaceRoot: workspaceRoot)
        switch scope {
        case .project:
            try ProjectHousekeeping.write(
                Data(trimmedBody.utf8), to: "\(Self.folder)/\(id).md", in: normalizedURL(for: workspaceRoot).path
            )
        case .user: try ProjectHousekeeping.writeOwn(Data(trimmedBody.utf8), to: path.path)
        }
        return AgentOutputStyleRecord(
            id: id,
            scope: scope,
            path: path.path,
            name: normalizedDisplayName(name.isEmpty ? id : name),
            body: trimmedBody
        )
    }

    public func delete(id: String, scope: AgentOutputStyleScope, workspaceRoot: String) throws {
        let path = try pathForID(id, scope: scope, workspaceRoot: workspaceRoot)
        switch scope {
        case .project:
            try ProjectHousekeeping.removeFile("\(Self.folder)/\(id).md", in: normalizedURL(for: workspaceRoot).path)
        case .user:
            try ProjectHousekeeping.removeFile(path.lastPathComponent, in: path.deletingLastPathComponent().path)
        }
    }

    public func activeStyle(workspaceRoot: String) throws -> AgentOutputStyleRecord? {
        let active = try activeSelection(workspaceRoot: workspaceRoot)
        let styles = try listStyles(workspaceRoot: workspaceRoot)
        if let active,
           let record = styles.first(where: { $0.scope == active.scope && $0.id == active.id }) {
            return record
        }
        return styles.first
    }

    public func setActiveStyle(id: String, scope: AgentOutputStyleScope, workspaceRoot: String) throws {
        _ = try pathForID(id, scope: scope, workspaceRoot: workspaceRoot)
        try ProjectHousekeeping.write(
            Data("\(scope.rawValue):\(id)\n".utf8),
            to: "\(Self.folder)/\(activeFileName)",
            in: normalizedURL(for: workspaceRoot).path
        )
    }

    public func cycleActiveStyle(workspaceRoot: String) throws -> AgentOutputStyleRecord? {
        let styles = try listStyles(workspaceRoot: workspaceRoot)
        guard !styles.isEmpty else { return nil }
        let active = try activeSelection(workspaceRoot: workspaceRoot)
        let nextIndex: Int
        if let active, let current = styles.firstIndex(where: { $0.scope == active.scope && $0.id == active.id }) {
            nextIndex = styles.index(after: current) == styles.endIndex ? styles.startIndex : styles.index(after: current)
        } else {
            nextIndex = styles.startIndex
        }
        let next = styles[nextIndex]
        try setActiveStyle(id: next.id, scope: next.scope, workspaceRoot: workspaceRoot)
        return next
    }

    public func renderActiveStyleBlock(workspaceRoot: String) throws -> String {
        guard let style = try activeStyle(workspaceRoot: workspaceRoot) else { return "" }
        return """
        <output_style name="\(escapeXMLAttribute(style.name))" scope="\(style.scope.rawValue)" path="\(escapeXMLAttribute(style.path))">
        \(style.body)
        </output_style>
        """
    }

    public func styleRoots(workspaceRoot: String) throws -> [AgentOutputStyleScope: URL] {
        let workspaceURL = normalizedURL(for: workspaceRoot)
        guard !workspaceURL.path.isEmpty && workspaceURL.path != "." else {
            throw AgentOutputStyleStoreError.emptyWorkspaceRoot
        }
        let homeURL = normalizedURL(for: homeDirectory.path)
        let projectURL = workspaceURL.appendingPathComponent(".burin/output-styles", isDirectory: true)
        let userURL = homeURL.appendingPathComponent(".burin/output-styles", isDirectory: true)
        guard PathScope.contains(path: projectURL.path, in: workspaceURL.path) else {
            throw AgentOutputStyleStoreError.pathOutsideRoot(path: projectURL.path, root: workspaceURL.path)
        }
        guard PathScope.contains(path: userURL.path, in: homeURL.path) else {
            throw AgentOutputStyleStoreError.pathOutsideRoot(path: userURL.path, root: homeURL.path)
        }
        return [.project: projectURL, .user: userURL]
    }

    private func readStyles(scope: AgentOutputStyleScope, directory: URL) -> [AgentOutputStyleRecord] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { $0.pathExtension == "md" }
            .compactMap { url in
                guard let body = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                let id = url.deletingPathExtension().lastPathComponent
                return AgentOutputStyleRecord(
                    id: id,
                    scope: scope,
                    path: url.path,
                    name: displayName(from: body, fallback: id),
                    body: body.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
    }

    private func activeSelection(workspaceRoot: String) throws -> (scope: AgentOutputStyleScope, id: String)? {
        let roots = try styleRoots(workspaceRoot: workspaceRoot)
        guard let projectRoot = roots[.project],
              WorkspaceTrustStore.shared.allowsProjectPrograms(in: workspaceRoot) else { return nil }
        let path = projectRoot.appendingPathComponent(activeFileName)
        guard let raw = try? String(contentsOf: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let scope = AgentOutputStyleScope(rawValue: parts[0]) else {
            return nil
        }
        return (scope, parts[1])
    }

    private func pathForID(_ id: String, scope: AgentOutputStyleScope, workspaceRoot: String) throws -> URL {
        guard id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw AgentOutputStyleStoreError.invalidID(id)
        }
        let roots = try styleRoots(workspaceRoot: workspaceRoot)
        guard let root = roots[scope] else { throw AgentOutputStyleStoreError.emptyWorkspaceRoot }
        let path = root.appendingPathComponent("\(id).md")
        guard PathScope.contains(path: path.path, in: root.path) else {
            throw AgentOutputStyleStoreError.pathOutsideRoot(path: path.path, root: root.path)
        }
        return path
    }

    private static let folder = ".burin/output-styles"

    private func displayName(from body: String, fallback: String) -> String {
        for line in body.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("# ") {
                return normalizedDisplayName(String(trimmed.dropFirst(2)))
            }
        }
        return normalizedDisplayName(fallback)
    }

    private func normalizedDisplayName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9_-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    }

    private func normalizedURL(for path: String) -> URL {
        URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL
    }

    private func escapeXMLAttribute(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

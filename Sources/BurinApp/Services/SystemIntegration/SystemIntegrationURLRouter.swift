//
//  SystemIntegrationURLRouter.swift
//  BurinApp
//

import Foundation

enum SystemIntegrationDeepLink {
    static func openProject(path: String) -> URL? {
        makeURL(host: "open", queryItems: [URLQueryItem(name: "path", value: path)])
    }

    static func openFile(path: String, projectPath: String? = nil) -> URL? {
        var items = [URLQueryItem(name: "path", value: path)]
        if let projectPath, !projectPath.isEmpty {
            items.append(URLQueryItem(name: "project", value: projectPath))
        }
        return makeURL(host: "file", queryItems: items)
    }

    static func openConversation(id: UUID, projectPath: String?) -> URL? {
        var items: [URLQueryItem] = []
        if let projectPath, !projectPath.isEmpty {
            items.append(URLQueryItem(name: "project", value: projectPath))
        }
        return makeURL(host: "conversation", path: "/\(id.uuidString)", queryItems: items)
    }

    private static func makeURL(
        host: String,
        path: String = "",
        queryItems: [URLQueryItem] = []
    ) -> URL? {
        var components = URLComponents()
        components.scheme = "burin"
        components.host = host
        components.path = path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.url
    }
}

/// Every kind of `burin://` link. A link may open and show things. It never
/// sends a message, and never replaces what is typed in the message box.
enum BurinLink: String, CaseIterable {
    case open, file, openFile = "open-file"
    case task, run, agent, conversation
    case handoff
    case assistive, accessibility, command
    case session, attach
    case mcp
}

enum SystemIntegrationURLRouter {
    static func action(for url: URL) -> SystemIntegrationAction? {
        guard url.scheme == "burin" else { return nil }

        switch url.host {
        case "open":
            guard let path = queryValue(named: ["path", "project", "projectPath"], in: url),
                  !path.isEmpty else {
                return nil
            }
            return .openProject(path: path)

        case "file", "open-file":
            guard let path = queryValue(named: ["path", "file", "filePath"], in: url),
                  !path.isEmpty else {
                return nil
            }
            let fileURL = URL(fileURLWithPath: path)
            let filePath = (fileURL.path as NSString).standardizingPath
            let projectPath = queryValue(named: ["project", "projectPath"], in: url)
                ?? BurinFileOpenResolver.projectRoot(containingFile: fileURL)
                ?? (filePath as NSString).deletingLastPathComponent
            return .openFile(path: filePath, projectPath: projectPath)

        case "task", "run", "agent":
            guard let prompt = queryValue(named: ["prompt", "text", "q"], in: url),
                  !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return .fillMessageBox(
                text: prompt,
                projectPath: queryValue(named: ["project", "projectPath", "path"], in: url)
            )

        case "conversation":
            guard let id = conversationID(from: url) else { return nil }
            return .openConversation(
                id: id,
                projectPath: queryValue(named: ["project", "projectPath", "path"], in: url)
            )

        default:
            return nil
        }
    }

    private static func queryValue(named names: Set<String>, in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { names.contains($0.name) }?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func conversationID(from url: URL) -> UUID? {
        if let explicit = queryValue(named: ["id", "conversation", "conversationId"], in: url) {
            return UUID(uuidString: explicit)
        }
        guard let candidate = url.pathComponents.dropFirst().first else { return nil }
        return UUID(uuidString: candidate)
    }
}

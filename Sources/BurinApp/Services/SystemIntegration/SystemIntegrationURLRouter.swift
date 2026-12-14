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

    static func runAgentTask(prompt: String, projectPath: String?) -> URL? {
        var items = [URLQueryItem(name: "prompt", value: prompt)]
        if let projectPath, !projectPath.isEmpty {
            items.append(URLQueryItem(name: "project", value: projectPath))
        }
        return makeURL(host: "task", queryItems: items)
    }

    static func openConversation(id: UUID, projectPath: String?) -> URL? {
        var items: [URLQueryItem] = []
        if let projectPath, !projectPath.isEmpty {
            items.append(URLQueryItem(name: "project", value: projectPath))
        }
        return makeURL(host: "conversation", path: "/\(id.uuidString)", queryItems: items)
    }

    static func startDemo() -> URL? {
        makeURL(host: "demo")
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
            return .runAgentTask(
                prompt: prompt,
                projectPath: queryValue(named: ["project", "projectPath", "path"], in: url)
            )

        case "conversation":
            guard let id = conversationID(from: url) else { return nil }
            return .openConversation(
                id: id,
                projectPath: queryValue(named: ["project", "projectPath", "path"], in: url)
            )

        case "demo", "start-demo":
            return .startDemo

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

import Foundation

/// Opens only a file of an open project.
@MainActor
enum FileLink {
    static func open(_ url: URL) {
        guard let path = SystemIntegrationURLRouter.queryValue(named: ["path", "file", "filePath"], in: url),
              !path.isEmpty else { return }
        guard let file = find(path, in: ProjectWindows.shared.open.compactMap { $0.fileSystem?.rootPath }) else {
            return sayNotOpened(path)
        }
        SystemIntegrationActionDispatcher.dispatch(.openFile(path: file.path, projectPath: file.project))
    }

    /// The file, and the innermost of these projects that holds it. Symbolic
    /// links are followed first, and the path returned leads through none of
    /// the project's.
    static func find(_ path: String, in projects: [String]) -> (path: String, project: String)? {
        let path = (path as NSString).expandingTildeInPath
        let found = projects.compactMap { project -> (path: String, project: String)? in
            let folder = URL(fileURLWithPath: project, isDirectory: true)
            let file = URL(fileURLWithPath: path, relativeTo: folder).absoluteURL.resolvingSymlinksInPath()
            let (inside, outside) = (file.pathComponents, folder.resolvingSymlinksInPath().pathComponents)
            guard inside.starts(with: outside),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
            let rest = inside.dropFirst(outside.count).joined(separator: "/")
            return (folder.appendingPathComponent(rest).path, project)
        }
        // Seen from the innermost one, the way to the file is the shortest.
        return found.min { $0.path.count - $0.project.count < $1.path.count - $1.project.count }
    }

    static func sayNotOpened(_ path: String) {
        NotificationManager.shared.addNotification(.warning(
            L10n.FileLink.notOpened((path as NSString).lastPathComponent), detail: L10n.FileLink.needsItsProject
        ))
    }
}

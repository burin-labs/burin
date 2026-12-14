//
//  BurinFileOpenResolver.swift
//  BurinApp
//

import Foundation

enum BurinFileOpenResolver {
    static func action(for url: URL, fileManager: FileManager = .default) -> SystemIntegrationAction? {
        guard url.isFileURL else { return nil }

        let standardizedPath = (url.path as NSString).standardizingPath
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: standardizedPath, isDirectory: &isDirectory) else {
            return nil
        }

        if isDirectory.boolValue {
            return .openProject(path: standardizedPath)
        }

        let projectPath = projectRoot(containingFile: URL(fileURLWithPath: standardizedPath), fileManager: fileManager)
            ?? (standardizedPath as NSString).deletingLastPathComponent
        return .openFile(path: standardizedPath, projectPath: projectPath)
    }

    static func projectRoot(
        containingFile fileURL: URL,
        fileManager: FileManager = .default,
        boundaryDirectory: URL? = nil
    ) -> String? {
        let standardizedPath = (fileURL.path as NSString).standardizingPath
        let startDirectoryPath = fileURL.hasDirectoryPath
            ? standardizedPath
            : (standardizedPath as NSString).deletingLastPathComponent
        // The OS temporary directory is Burin's own IPC/scratch home: host
        // capability calls stage `<root>/.burin/ipc` there when a run has no real
        // project root, which can leave an empty `.burin` marker sitting at the
        // temp root. That marker is never a user project, so the ancestor walk
        // must stop at the temp directory rather than treat scratch as a project.
        let boundary = boundaryDirectory ?? fileManager.temporaryDirectory
        return nearestAncestor(
            containingDirectoryNamed: ".burin",
            fromPath: startDirectoryPath,
            stopAtDirectory: boundary.path,
            fileManager: fileManager
        )
    }

    private static func nearestAncestor(
        containingDirectoryNamed markerName: String,
        fromPath startDirectoryPath: String,
        stopAtDirectory: String,
        fileManager: FileManager
    ) -> String? {
        var currentPath = (startDirectoryPath as NSString).standardizingPath
        let stopPath = canonicalPath(stopAtDirectory)

        while true {
            // Compare canonically so the macOS `/var` -> `/private/var` symlink
            // divergence cannot let the walk step past the boundary undetected.
            if canonicalPath(currentPath) == stopPath {
                return nil
            }

            let markerPath = (currentPath as NSString).appendingPathComponent(markerName)
            var isDirectory = ObjCBool(false)
            if fileManager.fileExists(atPath: markerPath, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return currentPath
            }

            let parentPath = (currentPath as NSString).deletingLastPathComponent
            if parentPath.isEmpty || parentPath == currentPath {
                return nil
            }
            currentPath = parentPath
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}

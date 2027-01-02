//
//  BurinFileOpenResolver.swift
//  BurinApp
//

import BurinCore
import Foundation

enum BurinFileOpenResolver {
    static func action(
        for url: URL,
        fileManager: FileManager = .default,
        home: String = BurinPlatformPaths.homeDirectory,
        burinHome: String = BurinPlatformPaths.burinDirectory
    ) -> SystemIntegrationAction? {
        guard url.isFileURL else { return nil }

        let standardizedPath = (url.path as NSString).standardizingPath
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: standardizedPath, isDirectory: &isDirectory) else {
            return nil
        }

        if isDirectory.boolValue {
            return .openProject(path: standardizedPath)
        }

        let boundaries = BurinPlatformPaths.projectSearchBoundaries(home: home, burinHome: burinHome)
        let folder = (standardizedPath as NSString).deletingLastPathComponent
        // Without a project around it, the file's own folder is the project, or
        // none where the search ends.
        let isTooWide = boundaries.map(canonicalPath).contains(canonicalPath(folder))
            || URL(fileURLWithPath: canonicalPath(home)).pathComponents
                .starts(with: URL(fileURLWithPath: canonicalPath(folder)).pathComponents)
        let projectPath = projectRoot(
            containingFile: URL(fileURLWithPath: standardizedPath), fileManager: fileManager, boundaries: boundaries
        ) ?? (isTooWide ? nil : folder)
        return .openFile(path: standardizedPath, projectPath: projectPath)
    }

    static func projectRoot(
        containingFile fileURL: URL,
        fileManager: FileManager = .default,
        boundaries: [String] = BurinPlatformPaths.projectSearchBoundaries()
    ) -> String? {
        let standardizedPath = (fileURL.path as NSString).standardizingPath
        let startDirectoryPath = fileURL.hasDirectoryPath
            ? standardizedPath
            : (standardizedPath as NSString).deletingLastPathComponent
        return nearestAncestor(
            containingDirectoryNamed: ".burin",
            fromPath: startDirectoryPath,
            stopAtDirectories: boundaries,
            fileManager: fileManager
        )
    }

    private static func nearestAncestor(
        containingDirectoryNamed markerName: String,
        fromPath startDirectoryPath: String,
        stopAtDirectories: [String],
        fileManager: FileManager
    ) -> String? {
        var currentPath = (startDirectoryPath as NSString).standardizingPath
        let stopPaths = Set(stopAtDirectories.map(canonicalPath))

        while true {
            // Compare canonically so the macOS `/var` -> `/private/var` symlink
            // divergence cannot let the walk step past the boundary undetected.
            if stopPaths.contains(canonicalPath(currentPath)) {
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

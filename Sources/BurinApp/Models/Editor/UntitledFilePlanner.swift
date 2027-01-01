//
//  UntitledFilePlanner.swift
//  burin
//
//  Chooses the default location and unique path for new untitled files.
//

import Foundation

enum UntitledFilePlanner {
    static func defaultBaseDirectory(selectedFilePath: String?, projectRoot: String?) -> String {
        if let selectedFilePath {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: selectedFilePath, isDirectory: &isDir), isDir.boolValue {
                return selectedFilePath
            }
            let parent = (selectedFilePath as NSString).deletingLastPathComponent
            if !parent.isEmpty {
                return parent
            }
        }
        return projectRoot ?? NSTemporaryDirectory()
    }

    static func nextUntitledPath(
        selectedFilePath: String?,
        projectRoot: String?,
        openDocumentPaths: Set<String>,
        preferredExtension: String = "",
        fileManager: FileManager = .default
    ) -> String {
        let baseDir = defaultBaseDirectory(selectedFilePath: selectedFilePath, projectRoot: projectRoot)
        let normalizedExtension = normalizedExtension(preferredExtension)
        var counter = 1
        var path = (baseDir as NSString).appendingPathComponent("Untitled\(normalizedExtension)")
        while fileManager.fileExists(atPath: path) || openDocumentPaths.contains(path) {
            path = (baseDir as NSString).appendingPathComponent("Untitled-\(counter)\(normalizedExtension)")
            counter += 1
        }
        return path
    }

    private static func normalizedExtension(_ ext: String) -> String {
        guard !ext.isEmpty else { return "" }
        return ext.hasPrefix(".") ? ext : ".\(ext)"
    }
}

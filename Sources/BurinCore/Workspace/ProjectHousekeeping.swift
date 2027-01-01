//
//  ProjectHousekeeping.swift
//  BurinCore
//
//  What Burin tidies up in a project by itself stays inside that project. A
//  folder in it can be a link, and what it leads to belongs to somebody else.
//

import Foundation

public enum ProjectHousekeeping {
    public struct LinkedFolder: LocalizedError, Equatable {
        public let path: String
        public var errorDescription: String? { "\(path) is a link; replace it with a real folder" }
    }

    /// The first link on the way to `relativePath`, itself included. The project
    /// may be opened through a link, so its own path is not looked at.
    public static func link(on relativePath: String, in projectRoot: String) -> LinkedFolder? {
        var path = projectRoot
        for name in names(relativePath) {
            path = (path as NSString).appendingPathComponent(name)
            if type(of: path) == .typeSymbolicLink { return LinkedFolder(path: path) }
        }
        return nil
    }

    /// Deletes one file Burin made. A folder by that name is left.
    public static func removeFile(_ relativePath: String, in projectRoot: String) throws {
        let path = try pathInProject(relativePath, in: projectRoot)
        guard let type = type(of: path), type != .typeDirectory else { return }
        try FileManager.default.removeItem(atPath: path)
    }

    /// Deletes a file or a whole folder. Of a link, only the link goes.
    public static func removeTree(_ relativePath: String, in projectRoot: String) throws {
        try FileManager.default.removeItem(atPath: pathInProject(relativePath, in: projectRoot))
    }

    private static func pathInProject(_ relativePath: String, in projectRoot: String) throws -> String {
        let names = names(relativePath)
        guard !names.isEmpty, !names.contains("..") else { throw CocoaError(.fileWriteInvalidFileName) }
        if let link = link(on: names.dropLast().joined(separator: "/"), in: projectRoot) { throw link }
        return ([projectRoot] + names).joined(separator: "/")
    }

    /// Without a slash at the end, which would be followed through a link.
    private static func names(_ relativePath: String) -> [String] {
        relativePath.split(separator: "/").map(String.init).filter { $0 != "." }
    }

    private static func type(of path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }
}

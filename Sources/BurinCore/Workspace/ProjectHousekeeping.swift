//
//  ProjectHousekeeping.swift
//  BurinCore
//
//  What Burin tidies up in a project by itself stays inside that project. A
//  folder in it can be a link, and what it leads to belongs to somebody else.
//

import Foundation

public enum ProjectHousekeeping {
    public struct LinkedFolder: LocalizedError, Equatable, CustomStringConvertible {
        public let path: String
        public var errorDescription: String? { description }
        public var description: String { "\(path) is a link; replace it with a real folder" }
    }

    /// The first link on the way to `relativePath`, itself included. The project
    /// may be opened through a link, so its own path is not looked at.
    public static func link(on relativePath: String, in projectRoot: String) -> LinkedFolder? {
        let start = start(names(relativePath), in: projectRoot)
        var path = start.path
        for name in start.names {
            path = (path as NSString).appendingPathComponent(name)
            if type(of: path) == .typeSymbolicLink { return LinkedFolder(path: path) }
        }
        return nil
    }

    /// Creates the folder if it is missing, and returns its path.
    ///
    /// Everything under `.burin` is private to the owner (#5747). It holds a
    /// session's whole working record, including file contents and the output of
    /// commands. The folder's mode protects it, so no writer has to remember. The
    /// Rust TUI owns the same rule in `crates/burin-tui/util/src/private_state.rs`.
    ///
    /// - Parameter isBrief: the caller removes the folders again, so Burin leaves
    ///   no ignore file that would keep them.
    @discardableResult
    public static func makeFolder(_ relativePath: String, in projectRoot: String, isBrief: Bool = false) throws -> String {
        let names = names(relativePath)
        _ = try open(names, in: projectRoot, creating: true, isBrief: isBrief)
        return ([projectRoot] + names).joined(separator: "/")
    }

    /// Writes a whole file, and the folders it needs.
    public static func write(_ data: Data, to relativePath: String, in projectRoot: String) throws {
        let (folders, name) = try split(relativePath)
        try refuseLinks(on: relativePath, in: projectRoot)
        _ = try open(folders, in: projectRoot, creating: true).write(
            data, name: name, path: relativePath, replacingReadOnly: true, keepingOtherNames: false
        )
    }

    /// Writes a file in the person's own home. Links there, such as into their
    /// dotfiles, are their choice and are followed.
    public static func writeOwn(_ data: Data, to path: String) throws {
        try makeFolder("", in: (path as NSString).deletingLastPathComponent)
        try ProjectFile.write(data, to: path, by: .person())
    }

    /// Adds to the end of a file, which is created with its folders if missing.
    public static func append(_ data: Data, to relativePath: String, in projectRoot: String) throws {
        let (folders, name) = try split(relativePath)
        try refuseLinks(on: relativePath, in: projectRoot)
        try open(folders, in: projectRoot, creating: true).append(data, name: name, path: relativePath)
    }

    /// Deletes one file Burin made. A folder by that name is left.
    public static func removeFile(_ relativePath: String, in projectRoot: String) throws {
        let (folders, name) = try split(relativePath)
        guard let folder = try openIfPresent(folders, in: projectRoot),
              let kind = try folder.entry(name)?.kind, kind != .folder else { return }
        try folder.remove(name)
    }

    /// Deletes a file or a whole folder. Of a link, only the link goes.
    public static func removeTree(_ relativePath: String, in projectRoot: String) throws {
        let (folders, name) = try split(relativePath)
        try open(folders, in: projectRoot, creating: false).remove(name)
    }

    /// Posted once for each link that keeps Burin from its own folder, with the
    /// `LinkedFolder` as the object.
    public static let isRefused = Notification.Name("burin.projectHousekeeping.isRefused")
    private static let refused = MutexBox<Set<String>>(initialState: [])

    private static func refuseLinks(on relativePath: String, in projectRoot: String) throws {
        guard let link = link(on: relativePath, in: projectRoot) else { return }
        if refused.withLock({ $0.insert(link.path).inserted }) {
            NotificationCenter.default.post(name: isRefused, object: link)
        }
        throw link
    }

    private static func split(_ relativePath: String) throws -> (folders: [String], name: String) {
        let names = names(relativePath)
        guard let name = names.last, !names.contains("..") else { throw CocoaError(.fileWriteInvalidFileName) }
        return (Array(names.dropLast()), name)
    }

    private static func openIfPresent(_ names: [String], in projectRoot: String) throws -> ProjectFolder? {
        do {
            return try open(names, in: projectRoot, creating: false)
        } catch ProjectFile.Failure.system(_, code: ENOENT) {
            return nil
        }
    }

    /// Each folder is opened in the one above it, so a link that is put there
    /// after the check is refused as well.
    private static func open(
        _ names: [String], in projectRoot: String, creating: Bool, isBrief: Bool = false
    ) throws -> ProjectFolder {
        guard !names.contains("..") else { throw CocoaError(.fileWriteInvalidFileName) }
        try refuseLinks(on: names.joined(separator: "/"), in: projectRoot)
        let (path, rest) = start(names, in: projectRoot)
        if creating { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        var folder = try ProjectFolder(path: path)
        let isOwn = isSame(projectRoot, BurinPlatformPaths.burinDirectory)
        /// For `.burin` itself and every folder in it, also in Burin's own.
        func protect(_ folder: ProjectFolder, isBurin: Bool) {
            guard creating, isOwn || names.first == ".burin" else { return }
            folder.restrictToOwner()
            if isBurin, !isBrief { BurinGitignoreManager.writeMarkerIfOwned(in: folder) }
        }
        let startsInBurin = rest.count < names.count
        if startsInBurin { protect(folder, isBurin: true) }
        for (depth, name) in rest.enumerated() {
            folder = try folder.open(name, creating: creating)
            protect(folder, isBurin: depth == 0 && !startsInBurin && !isOwn)
        }
        return folder
    }

    /// Where the check for links begins. Without a project, the home folder takes
    /// its place. The person may keep their own Burin folder behind a link, which
    /// no project brought along.
    private static func start(_ names: [String], in projectRoot: String) -> (path: String, names: [String]) {
        let own = BurinPlatformPaths.burinDirectory
        guard names.first == ".burin",
              isSame((projectRoot as NSString).appendingPathComponent(".burin"), own) else { return (projectRoot, names) }
        return (own, Array(names.dropFirst()))
    }

    private static func isSame(_ one: String, _ other: String) -> Bool {
        URL(fileURLWithPath: one).standardizedFileURL.path == URL(fileURLWithPath: other).standardizedFileURL.path
    }

    /// Without a slash at the end, which would be followed through a link.
    private static func names(_ relativePath: String) -> [String] {
        relativePath.split(separator: "/").map(String.init).filter { $0 != "." }
    }

    private static func type(of path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }
}

//
//  ProjectFile.swift
//  BurinCore
//
//  The one place that writes the files of a project. The lint rule
//  `project_file_writes` keeps other code from doing it by itself.
//

import Foundation

public enum ProjectFile {
    public enum Writer: Equatable, Sendable {
        /// Someone saving their own file. Links are followed, wherever they lead.
        case person(replacingReadOnly: Bool = false)
        /// A tool call, which was judged by the path it named. It may not reach
        /// another file through a link: it is told the real path, and using that
        /// one is judged like any other call. See `ToolPath`.
        case assistant(roots: [String])
    }

    public enum Failure: LocalizedError, Equatable, Sendable {
        case readOnly(String)
        case locked(String)
        case link(String, target: String)
        case outside(String)
        case projectFolder
        case notAFile(String)
        case changed(String)
        case keptCopy(String, copy: String)
        case trashedOther(String, other: String)
        case partlyRemoved(String, rest: String, reason: String)
        case setAside(String, now: String, reason: String)
        case system(String, code: Int32)

        public var errorDescription: String? {
            switch self {
            case .readOnly(let path): "\(path) is read-only. Nothing was written."
            case .locked(let path): "\(path) is locked. Nothing was written."
            case .link(let path, let target):
                "Nothing was changed: \(path) goes through a link, and the real path is \(target). "
                    + "Repeat the call with the path \(target)."
            case .outside(let message): message
            case .projectFolder: "This is the project folder itself. Nothing was changed."
            case .notAFile(let path): "\(path) is not a file. Nothing was written."
            case .changed(let path): "\(path) was replaced while it was being saved. Nothing was written. Try again."
            case .keptCopy(let path, let copy): "\(path) could not be written. Its earlier text is in \(copy)."
            case .trashedOther(let path, let other):
                "\(path) was not deleted. \(other) went to the Trash in its place and could not be put back."
            case .partlyRemoved(let path, let rest, let reason):
                "Only part of \(path) was deleted (\(reason)). What is left is in \(rest)."
            case .setAside(let path, let now, let reason):
                "Nothing in \(path) was deleted (\(reason)), but the folder is now called \(now), "
                    + "because something else has taken its name."
            case .system(let path, let code): "\(path): \(String(cString: strerror(code)))"
            }
        }
    }

    public struct Outcome: Equatable, Sendable {
        /// The old file had another name as well, which still has the old text.
        public var leftOtherName = false
        /// Ends the tool's result, so that the old text elsewhere is no surprise.
        var note: String {
            leftOtherName ? ". This file also had another name (a hard link), which still has the old text" : ""
        }
    }

    /// Lets a test act, or fail, between two steps of a write.
    enum Step: Sendable { case willOpenFolder, willReplace, isHalfWritten, willRemove, isSetAside }
    @TaskLocal static var onStep: (@Sendable (Step) throws -> Void)?

    @discardableResult
    public static func write(_ text: String, to path: String, by writer: Writer) throws -> Outcome {
        try write(Data(text.utf8), to: path, by: writer)
    }

    /// Afterwards the file is whole: the new text, or after an error the old.
    @discardableResult
    public static func write(_ data: Data, to path: String, by writer: Writer) throws -> Outcome {
        try checkName(path)
        let replacingReadOnly: Bool
        switch writer {
        case .assistant(let roots): return try ToolPath(path, roots: roots).write(data)
        case .person(let replacing): replacingReadOnly = replacing
        }
        guard let target = realPath(path) else { throw Failure.system(path, code: ELOOP) }
        let parent = (target as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try onStep?(.willOpenFolder)
        return try ProjectFolder(path: parent).write(
            data, name: (target as NSString).lastPathComponent, path: path,
            replacingReadOnly: replacingReadOnly, keepingOtherNames: true
        )
    }

    /// The system stops reading at a NUL, and would act on another file.
    static func checkName(_ path: String) throws {
        guard !path.utf8.contains(0) else { throw Failure.system(path, code: EINVAL) }
    }

    /// Where a path leads once every link in it is followed, as the system does
    /// it. What does not exist yet is kept as written. Nil for a loop.
    public static func realPath(_ path: String) -> String? {
        #if os(Windows)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        var pending = Array(path.split(separator: "/").map(String.init).reversed())
        var current = "/"
        var links = 0
        while let name = pending.popLast() {
            if name == "." { continue }
            if name == ".." {
                current = (current as NSString).deletingLastPathComponent
                continue
            }
            let next = (current as NSString).appendingPathComponent(name)
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else {
                current = next
                continue
            }
            links += 1
            guard links <= 40 else { return nil }
            if target.hasPrefix("/") { current = "/" }
            pending.append(contentsOf: target.split(separator: "/").map(String.init).reversed())
        }
        return current
        #endif
    }

    static func isLink(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }
}

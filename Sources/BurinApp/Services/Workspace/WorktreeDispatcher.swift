//
//  WorktreeDispatcher.swift
//  burin
//
//  Platform-aware sync engine for seeding linked git worktrees.
//

import Foundation
import Combine
#if os(macOS)
import Darwin
#endif
import BurinCore
import LSPClient

enum WorktreeSyncPlatform: String, Equatable, Sendable {
    case macOS
    case linux
    case windows

    static var current: WorktreeSyncPlatform {
        #if os(macOS)
        return .macOS
        #elseif os(Windows)
        return .windows
        #else
        return .linux
        #endif
    }
}

enum WorktreeSyncPhase: String, Equatable, Sendable {
    case pending
    case running
    case completed
    case skipped
    case failed

    var isTerminal: Bool {
        self == .completed || self == .skipped || self == .failed
    }
}

struct WorktreeSyncProgress: Equatable, Sendable {
    var worktreePath: String
    var relativePath: String
    var label: String
    var phase: WorktreeSyncPhase
    var method: WorktreeSyncStrategy
    var completedItems: Int
    var totalItems: Int
    var message: String

    var fractionComplete: Double {
        guard totalItems > 0 else { return 1 }
        return min(1, max(0, Double(completedItems) / Double(totalItems)))
    }

    var isBlocking: Bool {
        phase == .pending || phase == .running
    }
}

struct WorktreeDispatchResult: Equatable, Sendable {
    var worktreePath: String
    var synced: [String]
    var skipped: [String]
    var failed: [String]

    var isSuccessful: Bool { failed.isEmpty }
}

@MainActor
final class WorktreeSyncStatusStore: ObservableObject {
    static let shared = WorktreeSyncStatusStore()

    @Published private var statuses: [String: WorktreeSyncProgress] = [:]

    func status(for worktreePath: String?) -> WorktreeSyncProgress? {
        guard let key = key(for: worktreePath) else { return nil }
        return statuses[key]
    }

    func isBlocking(worktreePath: String?) -> Bool {
        status(for: worktreePath)?.isBlocking == true
    }

    func update(_ progress: WorktreeSyncProgress) {
        guard let key = key(for: progress.worktreePath) else { return }
        statuses[key] = progress
    }

    private func key(for worktreePath: String?) -> String? {
        guard let worktreePath, !worktreePath.isEmpty else { return nil }
        return (worktreePath as NSString).standardizingPath
    }
}

private struct WorktreeDispatchItemContext {
    var item: WorktreeSyncPath
    var index: Int
    var total: Int
    var worktreePath: String
    var method: WorktreeSyncStrategy

    var label: String {
        item.label ?? item.path
    }

    func progress(phase: WorktreeSyncPhase, completed: Int, message: String) -> WorktreeSyncProgress {
        WorktreeSyncProgress(
            worktreePath: worktreePath,
            relativePath: item.path,
            label: label,
            phase: phase,
            method: method,
            completedItems: completed,
            totalItems: total,
            message: message
        )
    }
}

private struct WorktreeResolvedSyncPaths {
    var source: String
    var destination: String
}

private enum WorktreeDispatchOutcome {
    case synced(String)
    case skipped(String)
    case failed(String)
}

enum WorktreeDispatcher {
    typealias ProgressHandler = @Sendable (WorktreeSyncProgress) -> Void
    private static let inFlightWorktrees = MutexBox<Set<String>>(initialState: [])

    static func dispatch(
        worktreePath: String,
        from parentProjectRoot: String,
        platform: WorktreeSyncPlatform = .current,
        progress: ProgressHandler? = nil
    ) async -> WorktreeDispatchResult {
        await Task.detached(priority: .utility) {
            dispatchSync(
                worktreePath: worktreePath,
                from: parentProjectRoot,
                platform: platform,
                progress: progress
            )
        }.value
    }

    static func dispatchSync(
        worktreePath: String,
        from parentProjectRoot: String,
        platform: WorktreeSyncPlatform = .current,
        progress: ProgressHandler? = nil,
        fileManager: FileManager = .default
    ) -> WorktreeDispatchResult {
        guard beginDispatch(worktreePath) else {
            return WorktreeDispatchResult(
                worktreePath: worktreePath,
                synced: [],
                skipped: ["in-flight"],
                failed: []
            )
        }
        defer { finishDispatch(worktreePath) }

        do {
            let manifest = try WorktreeSyncManifestStore.loadOrCreateDefault(
                projectRoot: parentProjectRoot,
                fileManager: fileManager
            )
            guard manifest.enabled else {
                return WorktreeDispatchResult(
                    worktreePath: worktreePath,
                    synced: [],
                    skipped: ["manifest"],
                    failed: []
                )
            }
            return dispatch(
                manifest: manifest,
                worktreePath: worktreePath,
                from: parentProjectRoot,
                platform: platform,
                progress: progress,
                fileManager: fileManager
            )
        } catch {
            AppLogger.shared.warn("worktree_dispatch_manifest_failed", data: [
                "parent": parentProjectRoot,
                "worktree": worktreePath,
                "error": error.localizedDescription
            ])
            return WorktreeDispatchResult(
                worktreePath: worktreePath,
                synced: [],
                skipped: [],
                failed: ["manifest"]
            )
        }
    }

    private static func beginDispatch(_ worktreePath: String) -> Bool {
        inFlightWorktrees.withLock { inFlight in
            guard !inFlight.contains(worktreePath) else { return false }
            inFlight.insert(worktreePath)
            return true
        }
    }

    private static func finishDispatch(_ worktreePath: String) {
        inFlightWorktrees.withLock { inFlight in
            inFlight.remove(worktreePath)
        }
    }

    static func dispatch(
        manifest: WorktreeSyncManifest,
        worktreePath: String,
        from parentProjectRoot: String,
        platform: WorktreeSyncPlatform = .current,
        progress: ProgressHandler? = nil,
        fileManager: FileManager = .default
    ) -> WorktreeDispatchResult {
        let enabledPaths = manifest.paths.filter(\.enabled)
        var synced: [String] = []
        var skipped: [String] = []
        var failed: [String] = []
        let total = enabledPaths.count

        for (index, item) in enabledPaths.enumerated() {
            let context = WorktreeDispatchItemContext(
                item: item,
                index: index,
                total: total,
                worktreePath: worktreePath,
                method: resolvedStrategy(item, platform: platform, sourceRoot: parentProjectRoot)
            )
            switch dispatchItem(
                context,
                from: parentProjectRoot,
                platform: platform,
                progress: progress,
                fileManager: fileManager
            ) {
            case .synced(let path):
                synced.append(path)
            case .skipped(let path):
                skipped.append(path)
            case .failed(let path):
                failed.append(path)
            }
        }

        return WorktreeDispatchResult(worktreePath: worktreePath, synced: synced, skipped: skipped, failed: failed)
    }

    private static func dispatchItem(
        _ context: WorktreeDispatchItemContext,
        from parentProjectRoot: String,
        platform: WorktreeSyncPlatform,
        progress: ProgressHandler?,
        fileManager: FileManager
    ) -> WorktreeDispatchOutcome {
        progress?(context.progress(phase: .running, completed: context.index, message: "Syncing \(context.label)"))

        guard WorktreeSyncManifestStore.isSafeRelativePath(context.item.path) else {
            progress?(context.progress(
                phase: .skipped,
                completed: context.index + 1,
                message: "Skipped unsafe path \(context.label)"
            ))
            return .skipped(context.item.path)
        }

        let paths = WorktreeResolvedSyncPaths(
            source: (parentProjectRoot as NSString).appendingPathComponent(context.item.path),
            destination: (context.worktreePath as NSString).appendingPathComponent(context.item.path)
        )
        guard fileManager.fileExists(atPath: paths.source) else {
            progress?(context.progress(
                phase: .skipped,
                completed: context.index + 1,
                message: "No source for \(context.label)"
            ))
            return .skipped(context.item.path)
        }

        do {
            if let link = ProjectHousekeeping.link(on: context.item.path, in: context.worktreePath) { throw link }
            guard try syncItem(context, paths: paths, platform: platform, fileManager: fileManager) else {
                progress?(context.progress(
                    phase: .skipped,
                    completed: context.index + 1,
                    message: "Skipped \(context.label)"
                ))
                return .skipped(context.item.path)
            }
            progress?(context.progress(
                phase: .completed,
                completed: context.index + 1,
                message: "Synced \(context.label)"
            ))
            return .synced(context.item.path)
        } catch {
            AppLogger.shared.warn("worktree_dispatch_item_failed", data: [
                "item": context.item.path,
                "source": paths.source,
                "destination": paths.destination,
                "method": context.method.rawValue,
                "error": error.localizedDescription
            ])
            progress?(context.progress(
                phase: .failed,
                completed: context.index + 1,
                message: "Failed \(context.label): \(error.localizedDescription)"
            ))
            return .failed(context.item.path)
        }
    }

    private static func syncItem(
        _ context: WorktreeDispatchItemContext,
        paths: WorktreeResolvedSyncPaths,
        platform: WorktreeSyncPlatform,
        fileManager: FileManager
    ) throws -> Bool {
        switch context.method {
        case .skip, .installFromLockfile, .isolatePerWorktree:
            return false
        case .rsync:
            try rsync(from: paths.source, to: paths.destination, deleteExtraneous: context.item.deleteExtraneous)
        case .clone:
            try cloneOrCopy(
                from: paths.source,
                to: paths.destination,
                deleteExtraneous: context.item.deleteExtraneous,
                fileManager: fileManager
            )
        case .auto:
            try autoSync(
                from: paths.source,
                to: paths.destination,
                platform: platform,
                deleteExtraneous: context.item.deleteExtraneous,
                fileManager: fileManager
            )
        case .copy:
            if context.item.deleteExtraneous {
                try replaceByCopy(from: paths.source, to: paths.destination, fileManager: fileManager)
            } else {
                try mergeByCopy(from: paths.source, to: paths.destination, fileManager: fileManager)
            }
        }
        return true
    }

    private static func resolvedStrategy(
        _ item: WorktreeSyncPath,
        platform: WorktreeSyncPlatform,
        sourceRoot: String
    ) -> WorktreeSyncStrategy {
        let override: WorktreeSyncStrategy?
        switch platform {
        case .macOS:
            override = item.macos
        case .linux:
            override = item.linux
        case .windows:
            override = item.windows
        }

        let requested = override ?? item.strategy
        switch requested {
        case .auto:
            switch platform {
            case .macOS:
                return isAPFS(path: sourceRoot) ? .clone : .copy
            case .linux, .windows:
                return .rsync
            }
        case .clone:
            return platform == .macOS && isAPFS(path: sourceRoot) ? .clone : .copy
        case .installFromLockfile, .isolatePerWorktree:
            return .skip
        case .copy, .rsync, .skip:
            return requested
        }
    }

    private static func autoSync(
        from sourcePath: String,
        to destinationPath: String,
        platform: WorktreeSyncPlatform,
        deleteExtraneous: Bool,
        fileManager: FileManager
    ) throws {
        switch platform {
        case .macOS:
            try cloneOrCopy(
                from: sourcePath,
                to: destinationPath,
                deleteExtraneous: deleteExtraneous,
                fileManager: fileManager
            )
        case .linux, .windows:
            try rsync(from: sourcePath, to: destinationPath, deleteExtraneous: deleteExtraneous)
        }
    }

    private static func cloneOrCopy(
        from sourcePath: String,
        to destinationPath: String,
        deleteExtraneous: Bool,
        fileManager: FileManager
    ) throws {
        #if os(macOS)
        do {
            if deleteExtraneous {
                try replaceByClone(from: sourcePath, to: destinationPath, fileManager: fileManager)
            } else {
                try mergeByClone(from: sourcePath, to: destinationPath, fileManager: fileManager)
            }
        } catch {
            if deleteExtraneous {
                try replaceByCopy(from: sourcePath, to: destinationPath, fileManager: fileManager)
            } else {
                try mergeByCopy(from: sourcePath, to: destinationPath, fileManager: fileManager)
            }
        }
        #else
        if deleteExtraneous {
            try replaceByCopy(from: sourcePath, to: destinationPath, fileManager: fileManager)
        } else {
            try mergeByCopy(from: sourcePath, to: destinationPath, fileManager: fileManager)
        }
        #endif
    }

    #if os(macOS)
    private static func replaceByClone(
        from sourcePath: String,
        to destinationPath: String,
        fileManager: FileManager
    ) throws {
        if fileManager.fileExists(atPath: destinationPath) {
            try fileManager.removeItem(atPath: destinationPath)
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourcePath, isDirectory: &isDirectory) else { return }
        if isDirectory.boolValue {
            try cloneDirectory(from: sourcePath, to: destinationPath, fileManager: fileManager)
        } else {
            try ensureParentDirectory(destinationPath, fileManager: fileManager)
            if clonefile(sourcePath, destinationPath, 0) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func cloneDirectory(
        from sourceDirectory: String,
        to destinationDirectory: String,
        fileManager: FileManager
    ) throws {
        try ensureDirectory(destinationDirectory, fileManager: fileManager)
        guard let enumerator = fileManager.enumerator(atPath: sourceDirectory) else { return }
        for case let relativePath as String in enumerator {
            if relativePath.hasSuffix(".DS_Store") { continue }
            let sourcePath = (sourceDirectory as NSString).appendingPathComponent(relativePath)
            let destinationPath = (destinationDirectory as NSString).appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: sourcePath, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                try ensureDirectory(destinationPath, fileManager: fileManager)
            } else {
                try ensureParentDirectory(destinationPath, fileManager: fileManager)
                if clonefile(sourcePath, destinationPath, 0) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    private static func mergeByClone(
        from sourcePath: String,
        to destinationPath: String,
        fileManager: FileManager
    ) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourcePath, isDirectory: &isDirectory) else { return }
        if isDirectory.boolValue {
            try mergeDirectory(
                from: sourcePath,
                to: destinationPath,
                fileManager: fileManager,
                syncFile: { source, destination in
                    if try shouldRefresh(sourcePath: source, destinationPath: destination, fileManager: fileManager) {
                        try replaceByClone(from: source, to: destination, fileManager: fileManager)
                    }
                }
            )
        } else if try shouldRefresh(sourcePath: sourcePath, destinationPath: destinationPath, fileManager: fileManager) {
            try replaceByClone(from: sourcePath, to: destinationPath, fileManager: fileManager)
        }
    }
    #endif

    private static func replaceByCopy(from sourcePath: String, to destinationPath: String, fileManager: FileManager) throws {
        if fileManager.fileExists(atPath: destinationPath) {
            try fileManager.removeItem(atPath: destinationPath)
        }
        try ensureParentDirectory(destinationPath, fileManager: fileManager)
        try fileManager.copyItem(atPath: sourcePath, toPath: destinationPath)
    }

    private static func mergeByCopy(from sourcePath: String, to destinationPath: String, fileManager: FileManager) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourcePath, isDirectory: &isDirectory) else { return }
        if isDirectory.boolValue {
            try mergeDirectory(
                from: sourcePath,
                to: destinationPath,
                fileManager: fileManager,
                syncFile: { source, destination in
                    if try shouldRefresh(sourcePath: source, destinationPath: destination, fileManager: fileManager) {
                        try replaceByCopy(from: source, to: destination, fileManager: fileManager)
                    }
                }
            )
        } else if try shouldRefresh(sourcePath: sourcePath, destinationPath: destinationPath, fileManager: fileManager) {
            try replaceByCopy(from: sourcePath, to: destinationPath, fileManager: fileManager)
        }
    }

    private static func mergeDirectory(
        from sourceDirectory: String,
        to destinationDirectory: String,
        fileManager: FileManager,
        syncFile: (String, String) throws -> Void
    ) throws {
        try ensureDirectory(destinationDirectory, fileManager: fileManager)
        guard let enumerator = fileManager.enumerator(atPath: sourceDirectory) else { return }
        for case let relativePath as String in enumerator {
            if relativePath.hasSuffix(".DS_Store") { continue }
            let sourcePath = (sourceDirectory as NSString).appendingPathComponent(relativePath)
            let destinationPath = (destinationDirectory as NSString).appendingPathComponent(relativePath)
            let parent = (relativePath as NSString).deletingLastPathComponent
            guard ProjectHousekeeping.link(on: parent, in: destinationDirectory) == nil else { continue }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: sourcePath, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                try ensureDirectory(destinationPath, fileManager: fileManager)
            } else {
                try syncFile(sourcePath, destinationPath)
            }
        }
    }

    private static func shouldRefresh(
        sourcePath: String,
        destinationPath: String,
        fileManager: FileManager
    ) throws -> Bool {
        var sourceIsDirectory: ObjCBool = false
        var destinationIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourcePath, isDirectory: &sourceIsDirectory) else { return false }
        guard fileManager.fileExists(atPath: destinationPath, isDirectory: &destinationIsDirectory) else { return true }
        if sourceIsDirectory.boolValue != destinationIsDirectory.boolValue {
            return true
        }

        let sourceAttributes = try fileManager.attributesOfItem(atPath: sourcePath)
        let destinationAttributes = try fileManager.attributesOfItem(atPath: destinationPath)
        let sourceModifiedAt = sourceAttributes[.modificationDate] as? Date ?? .distantPast
        let destinationModifiedAt = destinationAttributes[.modificationDate] as? Date ?? .distantPast
        if sourceModifiedAt != destinationModifiedAt {
            return sourceModifiedAt > destinationModifiedAt
        }
        let sourceSize = sourceAttributes[.size] as? NSNumber
        let destinationSize = destinationAttributes[.size] as? NSNumber
        return sourceSize != destinationSize
    }

    private static func rsync(from sourcePath: String, to destinationPath: String, deleteExtraneous: Bool) throws {
        try ensureParentDirectory(destinationPath, fileManager: .default)
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: sourcePath, isDirectory: &isDirectory)
        let source = isDirectory.boolValue && !sourcePath.hasSuffix("/") ? "\(sourcePath)/" : sourcePath
        var arguments = ["rsync", "-a"]
        if deleteExtraneous {
            arguments.append("--delete")
        } else {
            arguments.append("--update")
        }
        arguments += [source, destinationPath]
        let result = runProcess("/usr/bin/env", arguments: arguments)
        if result.exitCode != 0 {
            throw NSError(
                domain: "WorktreeDispatcher.rsync",
                code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: result.stderr.nilIfEmpty ?? "rsync failed"]
            )
        }
    }

    private static func ensureDirectory(_ path: String, fileManager: FileManager) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue {
            try fileManager.removeItem(atPath: path)
        }
        if !fileManager.fileExists(atPath: path) {
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
    }

    private static func ensureParentDirectory(_ path: String, fileManager: FileManager) throws {
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { return }
        try ensureDirectory(parent, fileManager: fileManager)
    }

    private static func isAPFS(path: String) -> Bool {
        #if os(macOS)
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        let mirror = Mirror(reflecting: fs.f_fstypename)
        let name = mirror.children.compactMap { child -> UInt8? in
            guard let value = child.value as? Int8, value != 0 else { return nil }
            return UInt8(bitPattern: value)
        }
        return String(bytes: name, encoding: .utf8)?.lowercased() == "apfs"
        #else
        return false
        #endif
    }

    private static func runProcess(_ executable: String, arguments: [String]) -> (exitCode: Int32, stderr: String) {
        do {
            let result = try SubprocessDrain.run(
                executable: executable,
                arguments: arguments,
                currentDirectory: nil,
                environment: nil,
                timeout: nil
            )
            return (result.exitCode, result.stderr)
        } catch {
            return (127, error.localizedDescription)
        }
    }
}

//
//  HarnBundledRuntimePackage.swift
//  BurinCore
//
//  The one staged Harn package boundary a host process launches bundled
//  pipelines from.
//

import Foundation

/// One staged copy of the bundled Harn package per host process.
///
/// Every bridge launch of a bundled pipeline runs inside this package, so a
/// burst of one-shot pipelines (file captions, digests, reviews) costs one
/// copy of the pipeline tree instead of one per run. Harn guards the shared
/// `.harn` package state with its own install and generation locks.
///
/// The package lives as long as its process. Its directory name carries the
/// owner's PID, and the first staging in a process permanently removes every
/// package whose owner has exited, so a crash or force quit leaks at most one
/// directory until the next launch.
final class HarnBundledRuntimePackage: @unchecked Sendable {
    static let shared = HarnBundledRuntimePackage()

    static let directoryPrefix = "burin-harn-runtime-"
    /// Packages from builds that predate the owner PID carry no owner to ask,
    /// so they are removed once they are this old.
    static let unownedPackageRetention: TimeInterval = 24 * 60 * 60

    private let lock = NSLock()
    private var packageRoot: URL?
    private var sweptStalePackages = false

    static func directoryName(ownerPID: Int32) -> String {
        "\(directoryPrefix)\(ownerPID)-\(UUID().uuidString)"
    }

    /// The staged pipeline for `pipelinePath`, or the path unchanged when it is
    /// not a bundled pipeline.
    func stage(
        pipelineAt pipelinePath: String,
        fileManager: FileManager = .default
    ) throws -> HarnBundledPipelineStage {
        guard let location = try HarnVMBridge.bundledPipelineLocation(
            pipelinePath,
            fileManager: fileManager
        ) else {
            return HarnBundledPipelineStage(pipelinePath: pipelinePath, packageRoot: nil)
        }
        let root = try lock.withLock {
            if let packageRoot,
               fileManager.fileExists(atPath: packageRoot.appendingPathComponent("harn.toml").path) {
                return packageRoot
            }
            let root = try HarnVMBridge.materializeBundledPackage(
                resourceRoot: location.resourceRoot,
                fileManager: fileManager
            )
            packageRoot = root
            if !sweptStalePackages {
                sweptStalePackages = true
                let temporaryDirectory = fileManager.temporaryDirectory
                DispatchQueue.global(qos: .utility).async {
                    Self.removeStalePackages(in: temporaryDirectory)
                }
            }
            return root
        }
        return HarnVMBridge.bundledStage(packageRoot: root, relativePath: location.relativePath)
    }

    /// Permanently remove staged packages whose owner is gone: a PID-named
    /// package whose process has exited, or an unowned package older than
    /// `unownedPackageRetention`. Only real directories directly inside
    /// `directory` whose names match the staging pattern exactly are touched.
    @discardableResult
    static func removeStalePackages(
        in directory: URL,
        now: Date = Date(),
        isProcessAlive: (Int32) -> Bool = PeerPresenceStore.pidAlive,
        fileManager: FileManager = .default
    ) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return []
        }
        var removed: [URL] = []
        for entry in entries {
            guard let owner = owner(ofDirectoryNamed: entry.lastPathComponent),
                  let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                continue
            }
            let stale: Bool
            switch owner {
            case .process(let pid):
                stale = pid != ProcessInfo.processInfo.processIdentifier && !isProcessAlive(pid)
            case .unowned:
                let modified = values.contentModificationDate ?? now
                stale = now.timeIntervalSince(modified) > unownedPackageRetention
            }
            guard stale else { continue }
            if (try? fileManager.removeItem(at: entry)) != nil {
                removed.append(entry)
            }
        }
        return removed
    }

    enum Owner: Equatable {
        case process(Int32)
        case unowned
    }

    /// `burin-harn-runtime-<pid>-<UUID>` names its owner;
    /// `burin-harn-runtime-<UUID>` is an unowned package from an older build.
    /// Any other name is not a staged package.
    static func owner(ofDirectoryNamed name: String) -> Owner? {
        guard name.hasPrefix(directoryPrefix) else { return nil }
        let suffix = name.dropFirst(directoryPrefix.count)
        if UUID(uuidString: String(suffix)) != nil {
            return .unowned
        }
        guard let separator = suffix.firstIndex(of: "-"),
              let pid = Int32(suffix[..<separator]), pid > 0,
              UUID(uuidString: String(suffix[suffix.index(after: separator)...])) != nil else {
            return nil
        }
        return .process(pid)
    }
}

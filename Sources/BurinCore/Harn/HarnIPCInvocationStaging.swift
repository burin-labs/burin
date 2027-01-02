//
//  HarnIPCInvocationStaging.swift
//  BurinCore
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct HarnIPCInvocationFiles {
    let directory: String
    let pipelinePath: String
    let inputPath: String
    let parentDirectoriesToRemoveIfEmpty: [String]

    /// The `harn run` argv for this staged invocation. Harn confines the run to
    /// the folder that holds the nearest `harn.toml`: the project, or the
    /// invocation's own folder when it was staged outside one.
    func runArguments() -> [String] {
        ["run", pipelinePath, "--", inputPath]
    }

    func cleanup() {
        HarnIPCInvocationStaging.cleanup(files: self)
    }
}

enum HarnIPCInvocationStaging {
    private struct BaseDirectory {
        let url: URL
        /// The invocation carries its own `harn.toml`, so nothing above it counts.
        let needsOwnManifest: Bool
        let parentDirectoriesToRemoveIfEmpty: [String]
    }

    static func writeInvocation(
        projectRoot: String,
        directoryPrefix: String,
        pipelineSource: String,
        inputData: Data
    ) -> HarnIPCInvocationFiles? {
        guard let base = prepareBaseDirectory(projectRoot: projectRoot) else {
            return nil
        }

        let directory = base.url.appendingPathComponent(
            "\(directoryPrefix)-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false
            )
            try writeManifestIfNeeded(base, in: directory)
            let pipelinePath = directory.appendingPathComponent("invoke.harn")
            let inputPath = directory.appendingPathComponent("input.json")
            try pipelineSource.write(to: pipelinePath, atomically: true, encoding: .utf8)
            try inputData.write(to: inputPath, options: [.atomic])
            return HarnIPCInvocationFiles(
                directory: directory.path,
                pipelinePath: pipelinePath.path,
                inputPath: inputPath.path,
                parentDirectoriesToRemoveIfEmpty: base.parentDirectoriesToRemoveIfEmpty
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            removeDirectoriesIfEmpty(base.parentDirectoriesToRemoveIfEmpty)
            return nil
        }
    }

    static func writeBundledInvocation(
        projectRoot: String,
        directoryPrefix: String,
        pipelineURL: URL,
        inputData: Data
    ) -> HarnIPCInvocationFiles? {
        guard let base = prepareBaseDirectory(projectRoot: projectRoot) else {
            return nil
        }
        let directory = base.url.appendingPathComponent(
            "\(directoryPrefix)-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false
            )
            try writeManifestIfNeeded(base, in: directory)
            let pipelinePath = directory.appendingPathComponent("invoke.harn")
            let inputPath = directory.appendingPathComponent("input.json")
            try FileManager.default.copyItem(at: pipelineURL, to: pipelinePath)
            try inputData.write(to: inputPath, options: [.atomic])
            return HarnIPCInvocationFiles(
                directory: directory.path,
                pipelinePath: pipelinePath.path,
                inputPath: inputPath.path,
                parentDirectoriesToRemoveIfEmpty: base.parentDirectoriesToRemoveIfEmpty
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            removeDirectoriesIfEmpty(base.parentDirectoriesToRemoveIfEmpty)
            return nil
        }
    }

    private static func writeManifestIfNeeded(_ base: BaseDirectory, in directory: URL) throws {
        guard base.needsOwnManifest else { return }
        try "[package]\nname = \"burin-helper\"\n".write(
            to: directory.appendingPathComponent("harn.toml"), atomically: true, encoding: .utf8
        )
    }

    /// A helper for a trusted project is staged in it and uses its Harn
    /// settings. Any other is staged in Burin's own folder.
    private static func prepareBaseDirectory(projectRoot: String) -> BaseDirectory? {
        let inProject = !projectRoot.isEmpty
            && WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot)
        let root = inProject
            ? URL(fileURLWithPath: projectRoot, isDirectory: true).standardizedFileURL.path
            : BurinPlatformPaths.burinDirectory
        let folders = inProject ? [".burin/ipc", ".burin"] : ["ipc"]
        // Removed again after the call, if they were not there before.
        let missing = folders.map { (root as NSString).appendingPathComponent($0) }
            .filter { !FileManager.default.fileExists(atPath: $0) }
        guard let folder = try? ProjectHousekeeping.makeFolder(folders[0], in: root, isBrief: true) else {
            return nil
        }
        return BaseDirectory(
            url: URL(fileURLWithPath: folder, isDirectory: true),
            needsOwnManifest: !inProject,
            parentDirectoriesToRemoveIfEmpty: missing
        )
    }

    fileprivate static func cleanup(files: HarnIPCInvocationFiles) {
        try? FileManager.default.removeItem(atPath: files.directory)
        removeDirectoriesIfEmpty(files.parentDirectoriesToRemoveIfEmpty)
    }

    private static func removeDirectoriesIfEmpty(_ directories: [String]) {
        for directory in directories {
            removeDirectoryIfEmpty(URL(fileURLWithPath: directory, isDirectory: true))
        }
    }

    private static func removeDirectoryIfEmpty(_ url: URL) {
        #if canImport(Darwin) || canImport(Glibc)
        _ = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                return -1
            }
            return rmdir(path)
        }
        #else
        // Only remove parent directories when the platform exposes atomic empty-directory removal.
        #endif
    }
}

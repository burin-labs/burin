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
    let requiresSandboxBypass: Bool
    let parentDirectoriesToRemoveIfEmpty: [String]

    /// The `harn run` argv for this staged invocation.
    ///
    /// This is the only place a staged invocation spells `--no-sandbox`.
    /// Four callers each carried their own copy of the same ternary on
    /// `requiresSandboxBypass`, which made one confinement decision look like
    /// four independent ones and gave a reader four sites to audit instead of
    /// one (bc#8381). The decision belongs to whoever chose the staging
    /// directory, which is this type.
    ///
    /// The bypass is reached only when staging fell back to the OS temporary
    /// directory because the caller had no project root, or one that is not
    /// trusted. Harn's workspace sandbox cannot read that directory, so a
    /// confined run cannot load its own invocation input. Every caller that
    /// passes a trusted project root stages under `<projectRoot>/.burin/ipc`
    /// and runs confined.
    func runArguments() -> [String] {
        var arguments = ["run"]
        if requiresSandboxBypass {
            arguments.append("--no-sandbox")
        }
        arguments.append(contentsOf: [pipelinePath, "--", inputPath])
        return arguments
    }

    func cleanup() {
        HarnIPCInvocationStaging.cleanup(files: self)
    }
}

enum HarnIPCInvocationStaging {
    private struct BaseDirectory {
        let url: URL
        let requiresSandboxBypass: Bool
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
            let pipelinePath = directory.appendingPathComponent("invoke.harn")
            let inputPath = directory.appendingPathComponent("input.json")
            try pipelineSource.write(to: pipelinePath, atomically: true, encoding: .utf8)
            try inputData.write(to: inputPath, options: [.atomic])
            return HarnIPCInvocationFiles(
                directory: directory.path,
                pipelinePath: pipelinePath.path,
                inputPath: inputPath.path,
                requiresSandboxBypass: base.requiresSandboxBypass,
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
            let pipelinePath = directory.appendingPathComponent("invoke.harn")
            let inputPath = directory.appendingPathComponent("input.json")
            try FileManager.default.copyItem(at: pipelineURL, to: pipelinePath)
            try inputData.write(to: inputPath, options: [.atomic])
            return HarnIPCInvocationFiles(
                directory: directory.path,
                pipelinePath: pipelinePath.path,
                inputPath: inputPath.path,
                requiresSandboxBypass: base.requiresSandboxBypass,
                parentDirectoriesToRemoveIfEmpty: base.parentDirectoriesToRemoveIfEmpty
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            removeDirectoriesIfEmpty(base.parentDirectoriesToRemoveIfEmpty)
            return nil
        }
    }

    private static func prepareBaseDirectory(projectRoot: String) -> BaseDirectory? {
        // Harn takes its settings from the nearest `harn.toml` above the script,
        // so a helper for a folder that is not trusted is staged outside it.
        if projectRoot.isEmpty || !WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) {
            return BaseDirectory(
                url: FileManager.default.temporaryDirectory,
                requiresSandboxBypass: true,
                parentDirectoriesToRemoveIfEmpty: []
            )
        }
        let projectDirectory = URL(fileURLWithPath: projectRoot, isDirectory: true)
            .standardizedFileURL
        guard ensureProjectDirectoryExists(projectDirectory) else {
            return nil
        }
        let burinDirectory = projectDirectory.appendingPathComponent(".burin", isDirectory: true)
        let ipcDirectory = burinDirectory.appendingPathComponent("ipc", isDirectory: true)
        var createdDirectories: [URL] = []
        guard ensureDirectoryExists(burinDirectory, createdDirectories: &createdDirectories),
              ensureDirectoryExists(ipcDirectory, createdDirectories: &createdDirectories) else {
            removeDirectoriesIfEmpty(createdDirectories.reversed().map(\.path))
            return nil
        }
        return BaseDirectory(
            url: ipcDirectory,
            requiresSandboxBypass: false,
            parentDirectoriesToRemoveIfEmpty: createdDirectories.reversed().map(\.path)
        )
    }

    private static func ensureDirectoryExists(
        _ url: URL,
        createdDirectories: inout [URL]
    ) -> Bool {
        let fileManager = FileManager.default
        var isDirectory = ObjCBool(false)
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            return isDirectory.boolValue
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
            createdDirectories.append(url)
            return true
        } catch {
            var existsAfterCreateRace = ObjCBool(false)
            if fileManager.fileExists(atPath: url.path, isDirectory: &existsAfterCreateRace) {
                return existsAfterCreateRace.boolValue
            }
            return false
        }
    }

    private static func ensureProjectDirectoryExists(_ url: URL) -> Bool {
        let fileManager = FileManager.default
        var isDirectory = ObjCBool(false)
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            return isDirectory.boolValue
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            var existsAfterCreateRace = ObjCBool(false)
            if fileManager.fileExists(atPath: url.path, isDirectory: &existsAfterCreateRace) {
                return existsAfterCreateRace.boolValue
            }
            return false
        }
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

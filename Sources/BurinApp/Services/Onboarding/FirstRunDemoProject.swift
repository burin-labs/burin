//
//  FirstRunDemoProject.swift
//  BurinApp
//
//  Copies the bundled first-run demo into a writable Application Support repo.
//

import Foundation
import BurinCore
import LSPClient

struct FirstRunDemoLaunchRequest: Equatable {
    let projectPath: String
    let prompt: String
    let mockFixturePath: String
    let usesOfflineMock: Bool
}

enum FirstRunDemoProject {
    static let suggestedPrompt = "Please fix this sample so it keeps every number, including the last one. Check that it works, and show me what changed before keeping the edit."

    static func defaultDestinationURL(
        fileManager: FileManager = .default
    ) throws -> URL {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base
            .appendingPathComponent("Burin", isDirectory: true)
            .appendingPathComponent("demo-project", isDirectory: true)
    }

    static func bundledSourceURL(bundle: Bundle = BurinAppResources.bundle) throws -> URL {
        if let url = bundle.url(forResource: "DemoProject", withExtension: nil) {
            return url
        }
        throw FirstRunProblem.demoProjectMissingFromBuild(
            diagnostic: "no DemoProject resource in \(bundle.bundlePath)"
        )
    }

    static func prepare(
        bundle: Bundle = BurinAppResources.bundle,
        destinationURL: URL? = nil,
        fileManager: FileManager = .default,
        initializeGit: Bool = true,
        gitExecutable: URL? = WorkspaceGit.executable()
    ) throws -> URL {
        let resolvedDestinationURL = try destinationURL ?? defaultDestinationURL(fileManager: fileManager)
        return try prepare(
            sourceURL: bundledSourceURL(bundle: bundle),
            destinationURL: resolvedDestinationURL,
            fileManager: fileManager,
            initializeGit: initializeGit,
            gitExecutable: gitExecutable
        )
    }

    static func prepare(
        sourceURL: URL,
        destinationURL: URL? = nil,
        fileManager: FileManager = .default,
        initializeGit: Bool = true,
        gitExecutable: URL? = WorkspaceGit.executable()
    ) throws -> URL {
        let resolvedDestinationURL = try destinationURL ?? defaultDestinationURL(fileManager: fileManager)
        let readmeURL = resolvedDestinationURL.appendingPathComponent("README.md", isDirectory: false)
        if !fileManager.fileExists(atPath: readmeURL.path) {
            if fileManager.fileExists(atPath: resolvedDestinationURL.path) {
                try fileManager.removeItem(at: resolvedDestinationURL)
            }
            try fileManager.createDirectory(
                at: resolvedDestinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: sourceURL, to: resolvedDestinationURL)
        }

        try ensureHiddenDemoFixture(at: resolvedDestinationURL, fileManager: fileManager)
        if initializeGit, let gitExecutable {
            try initializeGitRepoIfNeeded(at: resolvedDestinationURL, gitExecutable: gitExecutable, fileManager: fileManager)
        }
        return resolvedDestinationURL
    }

    static func launchRequest(
        projectURL: URL,
        useOfflineMock: Bool
    ) -> FirstRunDemoLaunchRequest {
        let fixture = projectURL
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("demo-fixture.jsonl", isDirectory: false)
        return FirstRunDemoLaunchRequest(
            projectPath: projectURL.path,
            prompt: suggestedPrompt,
            mockFixturePath: fixture.path,
            usesOfflineMock: useOfflineMock
        )
    }

    @MainActor
    static func configureRunMode(for request: FirstRunDemoLaunchRequest) {
        TestbenchRunSettingsStore.shared.configure(projectRoot: request.projectPath)
        if request.usesOfflineMock {
            TestbenchRunSettingsStore.shared.setMode(.mock)
            TestbenchRunSettingsStore.shared.setMockFixturePath(request.mockFixturePath)
        } else {
            TestbenchRunSettingsStore.shared.setMode(.live)
        }
    }

    private static func initializeGitRepoIfNeeded(
        at url: URL,
        gitExecutable: URL,
        fileManager: FileManager
    ) throws {
        let gitURL = url.appendingPathComponent(".git", isDirectory: true)
        guard !fileManager.fileExists(atPath: gitURL.path) else { return }
        try runGit(["init"], at: url, executable: gitExecutable)
        try runGit(["add", "."], at: url, executable: gitExecutable)
        try runGit([
            "-c", "user.name=Burin Demo",
            "-c", "user.email=demo@burin.local",
            "commit", "-m", "Initial demo project"
        ], at: url, executable: gitExecutable)
    }

    private static func ensureHiddenDemoFixture(
        at url: URL,
        fileManager: FileManager
    ) throws {
        let hiddenDirectory = url.appendingPathComponent(".burin", isDirectory: true)
        let hiddenFixture = hiddenDirectory.appendingPathComponent("demo-fixture.jsonl", isDirectory: false)
        guard !fileManager.fileExists(atPath: hiddenFixture.path) else { return }

        let bundledFixture = url
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent("demo-fixture.jsonl", isDirectory: false)
        guard fileManager.fileExists(atPath: bundledFixture.path) else {
            throw FirstRunProblem.demoProjectMissingFromBuild(
                diagnostic: "no bundled fixture at \(bundledFixture.path)"
            )
        }

        try fileManager.createDirectory(at: hiddenDirectory, withIntermediateDirectories: true)
        try fileManager.copyItem(at: bundledFixture, to: hiddenFixture)
    }

    private static func runGit(_ arguments: [String], at url: URL, executable: URL) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = url
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try ChildProcessLaunch.launch(process)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            throw FirstRunProblem.demoProjectSetupFailed(
                diagnostic: "git \(arguments.joined(separator: " ")) "
                    + "exited \(process.terminationStatus): \(output)"
            )
        }
    }
}

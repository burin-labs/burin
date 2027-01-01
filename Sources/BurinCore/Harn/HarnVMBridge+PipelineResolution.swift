//
//  HarnVMBridge+PipelineResolution.swift
//  BurinCore
//
//  Pipeline lookup and compile helpers for the Harn bridge.
//

import Foundation

struct HarnBundledPipelineStage: Sendable {
    let pipelinePath: String
    let packageRoot: URL?

    func cleanup(fileManager: FileManager = .default) {
        guard let packageRoot else { return }
        try? fileManager.removeItem(at: packageRoot)
    }
}

struct HarnStagedPipelineArguments {
    let arguments: [String]
    let readOnlyPipelinesRoot: String?

    /// A confined run also gets the toolchain registry `burin acp-serve` grants itself.
    func readOnlyRoots(workspaceRoot: String?) -> [String] {
        var roots = readOnlyPipelinesRoot.map { [$0] } ?? []
        if let workspaceRoot {
            roots += ToolchainReadRoot.resolved(workspaceRoot: workspaceRoot).filter { !roots.contains($0) }
        }
        return roots
    }
}

struct HarnPipelineLaunchEnvironment: Sendable {
    let environment: [String: String]
    let sessionPolicy: HarnSessionEnvironmentPolicy
}

final class HarnBundledPipelineStageOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var packageRoot: URL?

    func install(_ stage: HarnBundledPipelineStage) {
        lock.withLock { packageRoot = stage.packageRoot }
    }

    func launchEnvironment(
        in environment: [String: String],
        sessionPolicy: HarnSessionEnvironmentPolicy
    ) -> HarnPipelineLaunchEnvironment {
        guard let root = lock.withLock({ packageRoot }) else {
            return HarnPipelineLaunchEnvironment(environment: environment, sessionPolicy: sessionPolicy)
        }
        var selected = environment
        // The CLI argument selects the entrypoint. BURIN_PIPELINE can override
        // BURIN_PIPELINE_DIR during root resolution, so remove a stale selector.
        selected.removeValue(forKey: "BURIN_PIPELINE")
        selected["BURIN_PIPELINE_DIR"] = root.appendingPathComponent("pipelines", isDirectory: true).path
        // The staged asset root must reach Harn's own session snapshot without
        // admitting ambient keys or exposing the host package selector to children.
        guard sessionPolicy.kind == .granted else {
            return HarnPipelineLaunchEnvironment(environment: selected, sessionPolicy: sessionPolicy)
        }
        let selectors: Set<String> = ["BURIN_PIPELINE", "BURIN_PIPELINE_DIR"]
        let rootGrant = HarnSessionEnvironmentPolicy.Grant(
            name: "burin-runtime:pipelines",
            sourceEnvironmentVariable: "BURIN_PIPELINE_DIR",
            exposedEnvironmentVariable: "BURIN_PIPELINE_DIR",
            audience: .inProcess
        )
        var grants = sessionPolicy.grants
        grants.removeAll {
            if $0.name == rootGrant.name || selectors.contains($0.exposedEnvironmentVariable) { return true }
            if case .environment(let variable) = $0.source { return selectors.contains(variable) }
            return false
        }
        grants.append(rootGrant)
        return HarnPipelineLaunchEnvironment(
            environment: selected,
            sessionPolicy: sessionPolicy.replacingGrants(grants.sorted { $0.name < $1.name })
        )
    }
}

extension HarnPipelineLaunchEnvironment {
    /// The pipeline's own Git calls only read until the folder is trusted.
    func readingOnlyUntilTrusted(_ workspaceRoot: String?, isTrusted: Bool? = nil) -> ([String: String], HarnSessionEnvironmentPolicy) {
        let git = Self.gitLimits(at: workspaceRoot, over: environment, isTrusted: isTrusted)
        guard !git.isEmpty else { return (environment, sessionPolicy) }
        return (
            environment.merging(git) { _, new in new },
            sessionPolicy.alsoGranting(environmentVariables: git.keys)
        )
    }

    /// Empty for a trusted folder.
    static func gitLimits(
        at workspaceRoot: String?, over environment: [String: String], isTrusted: Bool? = nil
    ) -> [String: String] {
        guard let workspaceRoot,
              !(isTrusted ?? WorkspaceTrustStore.shared.allowsProjectPrograms(in: workspaceRoot)) else { return [:] }
        return ProjectGit.pipelineEnvironment(at: workspaceRoot, over: environment)
    }
}

// MARK: - Pipeline Resolution

extension HarnVMBridge {
    private static func stageReadOnlyTree(
        at sourceRoot: URL,
        to destinationRoot: URL,
        fileManager: FileManager
    ) throws {
        try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: false)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        var enumerationError: Error?
        guard let enumerator = fileManager.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw HarnVMError.runtimePackagePreparationFailed(
                "bundled pipeline tree cannot be enumerated"
            )
        }
        for case let source as URL in enumerator {
            let relativePath = source.pathComponents
                .suffix(enumerator.level)
                .joined(separator: "/")
            let destination = destinationRoot.appendingPathComponent(relativePath)
            let values = try source.resourceValues(forKeys: Set(keys))
            if values.isDirectory == true, values.isSymbolicLink != true {
                try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            } else if values.isSymbolicLink == true {
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let target = try fileManager.destinationOfSymbolicLink(atPath: source.path)
                try fileManager.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
            } else {
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                do {
                    try fileManager.linkItem(at: source, to: destination)
                } catch {
                    try fileManager.copyItem(at: source, to: destination)
                }
            }
        }
        if let enumerationError {
            throw enumerationError
        }
    }

    static func stageBundledPipelineArguments(
        _ arguments: [String],
        owner: HarnBundledPipelineStageOwner
    ) throws -> HarnStagedPipelineArguments {
        guard let pipelinePath = arguments.last, pipelinePath.hasSuffix(".harn") else {
            return HarnStagedPipelineArguments(arguments: arguments, readOnlyPipelinesRoot: nil)
        }
        var stagedArguments = arguments
        let stage = try HarnBundledRuntimePackage.shared.stage(pipelineAt: pipelinePath)
        stagedArguments[stagedArguments.count - 1] = stage.pipelinePath
        owner.install(stage)
        // A project-local pipeline runs in place but still imports the bundled
        // library by absolute path, which a confined runtime can read only if granted.
        let readOnlyPipelinesRoot = stage.packageRoot?
            .appendingPathComponent("pipelines", isDirectory: true).path
            ?? installedBundledPipelinesRoot()
        return HarnStagedPipelineArguments(
            arguments: stagedArguments,
            readOnlyPipelinesRoot: readOnlyPipelinesRoot
        )
    }

    /// The canonical bundled pipelines directory, when this build ships one.
    static func installedBundledPipelinesRoot(fileManager: FileManager = .default) -> String? {
        guard let resourceRoot = BurinCoreResources.bundle.resourceURL else { return nil }
        let root = String(bundledPipelinesRoot(resourceRoot: resourceRoot).dropLast())
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return root
    }

    /// Whether running `pipelinePath` needs the bundled Harn runtime package
    /// and that package is absent — the from-source case where the fetch step
    /// never ran. Answering this without staging anything lets callers refuse
    /// early with a setup remedy instead of building a VM per doomed attempt.
    public static func bundledRuntimeIsMissing(
        forPipelineAt pipelinePath: String,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let resourceRoot = BurinCoreResources.bundle.resourceURL,
              isBundledPipeline(at: pipelinePath, resourceRoot: resourceRoot) else {
            return false
        }
        return !bundledRuntimeIsInstalled(resourceRoot: resourceRoot, fileManager: fileManager)
    }

    private static func bundledPipelinesRoot(resourceRoot: URL) -> String {
        let root = resourceRoot
            .appendingPathComponent("pipelines", isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        return root.hasSuffix("/") ? root : root + "/"
    }

    private static func isBundledPipeline(at pipelinePath: String, resourceRoot: URL) -> Bool {
        URL(fileURLWithPath: pipelinePath).standardizedFileURL.path
            .hasPrefix(bundledPipelinesRoot(resourceRoot: resourceRoot))
    }

    private static func bundledRuntimeIsInstalled(
        resourceRoot: URL,
        fileManager: FileManager
    ) -> Bool {
        let packageProjection = resourceRoot.appendingPathComponent(
            "harn-package-state",
            isDirectory: true
        )
        // A caller's own file manager sees its own disk, so it shares no answer.
        let complete = fileManager === FileManager.default ? CompleteBundles.shared : CompleteBundles()
        return BurinCoreResources.bundle.url(forResource: "harn-runtime", withExtension: "toml") != nil
            && fileManager.fileExists(
                atPath: packageProjection.appendingPathComponent("project/harn.lock").path
            )
            && fileManager.fileExists(
                atPath: packageProjection
                    .appendingPathComponent("state", isDirectory: true)
                    .appendingPathComponent("package-current.toml").path
            )
            && complete.contains(resourceRoot: resourceRoot, fileManager: fileManager)
    }

    /// Give a bundled pipeline a real Harn package boundary without placing a
    /// nested `harn.toml` in Burin's source tree. The staged pipeline tree must
    /// remain inside that boundary: Harn canonicalizes imports before walking
    /// ancestors for an immutable package generation, so a symlink back to the
    /// resource bundle would escape the staged `.harn` snapshot.
    ///
    /// Each call materializes a private package the caller must clean up.
    /// Bridge launches use `HarnBundledRuntimePackage.shared` instead, which
    /// materializes one package per host process.
    static func stageBundledPipeline(
        at pipelinePath: String,
        fileManager: FileManager = .default
    ) throws -> HarnBundledPipelineStage {
        guard let location = try bundledPipelineLocation(pipelinePath, fileManager: fileManager) else {
            return HarnBundledPipelineStage(pipelinePath: pipelinePath, packageRoot: nil)
        }
        let packageRoot = try materializeBundledPackage(
            resourceRoot: location.resourceRoot,
            fileManager: fileManager
        )
        return bundledStage(packageRoot: packageRoot, relativePath: location.relativePath)
    }

    static func bundledStage(packageRoot: URL, relativePath: String) -> HarnBundledPipelineStage {
        HarnBundledPipelineStage(
            pipelinePath: packageRoot
                .appendingPathComponent("pipelines", isDirectory: true)
                .appendingPathComponent(relativePath)
                .path,
            packageRoot: packageRoot
        )
    }

    /// Where a bundled pipeline sits in the resource bundle, or nil when it is
    /// not a bundled pipeline and runs in place.
    static func bundledPipelineLocation(
        _ pipelinePath: String,
        fileManager: FileManager
    ) throws -> (resourceRoot: URL, relativePath: String)? {
        guard let resourceRoot = BurinCoreResources.bundle.resourceURL else { return nil }
        let pipelineURL = URL(fileURLWithPath: pipelinePath).standardizedFileURL
        let rootPrefix = bundledPipelinesRoot(resourceRoot: resourceRoot)
        guard pipelineURL.path.hasPrefix(rootPrefix) else { return nil }
        guard bundledRuntimeIsInstalled(resourceRoot: resourceRoot, fileManager: fileManager) else {
            throw HarnVMError.bundledRuntimeMissing
        }
        return (resourceRoot, String(pipelineURL.path.dropFirst(rootPrefix.count)))
    }

    /// Copy the bundled package boundary into a new temporary directory named
    /// for this process, so `HarnBundledRuntimePackage.removeStalePackages`
    /// can tell a dead owner's package from a live one.
    static func materializeBundledPackage(resourceRoot: URL, fileManager: FileManager) throws -> URL {
        guard let manifestTemplate = BurinCoreResources.bundle.url(
                  forResource: "harn-runtime",
                  withExtension: "toml"
              ) else {
            throw HarnVMError.bundledRuntimeMissing
        }
        let pipelinesRoot = URL(
            fileURLWithPath: bundledPipelinesRoot(resourceRoot: resourceRoot),
            isDirectory: true
        )
        let packageProjection = resourceRoot.appendingPathComponent(
            "harn-package-state",
            isDirectory: true
        )
        let lockfile = packageProjection.appendingPathComponent("project/harn.lock")
        let packageState = packageProjection.appendingPathComponent("state", isDirectory: true)
        let packageRoot = fileManager.temporaryDirectory.appendingPathComponent(
            HarnBundledRuntimePackage.directoryName(ownerPID: ProcessInfo.processInfo.processIdentifier),
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(at: packageRoot, withIntermediateDirectories: false)
            try fileManager.copyItem(
                at: manifestTemplate,
                to: packageRoot.appendingPathComponent("harn.toml")
            )
            let capabilities = resourceRoot.appendingPathComponent("harn-static-check-capabilities.json")
            try fileManager.copyItem(at: capabilities, to: packageRoot.appendingPathComponent(capabilities.lastPathComponent))
            try fileManager.copyItem(
                at: lockfile,
                to: packageRoot.appendingPathComponent("harn.lock")
            )
            try fileManager.copyItem(
                at: packageState,
                to: packageRoot.appendingPathComponent(".harn", isDirectory: true)
            )
            try stageReadOnlyTree(
                at: pipelinesRoot,
                to: packageRoot.appendingPathComponent("pipelines", isDirectory: true),
                fileManager: fileManager
            )
            return packageRoot
        } catch {
            try? fileManager.removeItem(at: packageRoot)
            throw HarnVMError.runtimePackagePreparationFailed(error.localizedDescription)
        }
    }

    /// Resolve a pipeline name to its full path.
    /// Checks trusted project-local `.burin/pipelines/`, then bundled `Resources/pipelines/`.
    public static func resolvePipeline(
        named name: String,
        projectRoot: String,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> String? {
        let fileName = name.hasSuffix(".harn") ? name : "\(name).harn"
        let fm = FileManager.default
        let trustLevel = WorkspaceTrustStore.effectiveTrustLevel(
            projectRoot: projectRoot,
            explicitTrust: workspaceTrust
        )

        if trustLevel.allowsProjectCapabilities {
            for localName in localPipelineCandidates(for: fileName) {
                let local = (projectRoot as NSString).appendingPathComponent(".burin/pipelines/\(localName)")
                if fm.fileExists(atPath: local) { return local }
            }
        }

        if let pipelinesDir = BurinCoreResources.bundle.resourceURL?
            .appendingPathComponent("pipelines", isDirectory: true) {
            let bundled = pipelinesDir.appendingPathComponent(fileName).path
            if fm.fileExists(atPath: bundled) { return bundled }
        }

        return nil
    }

    private static func localPipelineCandidates(for fileName: String) -> [String] {
        var candidates = [fileName]
        if let slashIndex = fileName.lastIndex(of: "/") {
            let basename = String(fileName[fileName.index(after: slashIndex)...])
            if basename != fileName {
                candidates.append(basename)
            }
        }
        return candidates
    }

    /// Resolve a pipeline name with automatic fallback to `mode/auto`.
    public static func resolvePipelineWithFallback(
        named name: String,
        projectRoot: String,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> String? {
        let fallbacks = ["mode/auto"]
        let candidates = [name] + fallbacks.filter { $0 != name }
        for candidate in candidates {
            if let path = resolvePipeline(
                named: candidate,
                projectRoot: projectRoot,
                workspaceTrust: workspaceTrust
            ) {
                return path
            }
        }
        return nil
    }
}

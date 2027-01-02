import BurinHostCoreBindings
import Foundation

/// Burin owns mode and profile defaults; bare Harn needs explicit workspace
/// and asset roots from their host owners.
public struct HarnRuntimeLauncher: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case burin
        case harn
    }

    public let kind: Kind
    public let binaryPath: String

    public init(kind: Kind, binaryPath: String) {
        self.kind = kind
        self.binaryPath = binaryPath
    }

    /// Agent launches supply their actual workspace; catalog-only probes
    /// create no session and may omit it. `extraWriteRoots` are further
    /// directories a host-owned store's run may write; bare Harn confines its
    /// server to each one as another workspace root. Burin's runtime does not
    /// confine its own server process, so it needs no grant.
    public func acpArguments(
        pipelinePath: String, mode: String? = nil, workspaceRoot: String? = nil,
        extraWriteRoots: [String] = [], gitHubLoginLanguage: String? = nil
    ) -> [String] {
        switch kind {
        case .burin:
            var arguments = ["acp-serve", "--app-version", burinVersion()]
            if let mode, !mode.trimmingCharacters(in: .whitespaces).isEmpty {
                arguments.append(contentsOf: ["--mode", mode])
            }
            if let gitHubLoginLanguage {
                arguments.append(contentsOf: ["--github-login", gitHubLoginLanguage])
            }
            arguments.append(pipelinePath)
            return arguments
        case .harn:
            var arguments = ["serve", "acp"]
            if let workspaceRoot {
                arguments.append(contentsOf: ["--confine-workspace", workspaceRoot])
                for root in extraWriteRoots where root != workspaceRoot {
                    arguments.append(contentsOf: ["--confine-workspace", root])
                }
            }
            arguments.append(pipelinePath)
            return arguments
        }
    }

    /// The stage that copied the pipeline assets owns their read-only root.
    func admittingBundledAssets(
        in arguments: [String],
        readOnlyPipelinesRoot: String?
    ) -> [String] {
        admittingReadOnlyRoots(in: arguments, roots: readOnlyPipelinesRoot.map { [$0] } ?? [])
    }

    /// Bare Harn's only read grant is `--read-only-root`, which reaches both the
    /// confined server and the commands it runs; Burin's runtime grants its own.
    func admittingReadOnlyRoots(in arguments: [String], roots: [String]) -> [String] {
        guard kind == .harn, arguments.starts(with: ["serve", "acp"]), !roots.isEmpty else {
            return arguments
        }
        var result = arguments
        result.insert(contentsOf: roots.flatMap { ["--read-only-root", $0] }, at: result.count - 1)
        return result
    }
}

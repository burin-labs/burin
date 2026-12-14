import Foundation

struct PRMonitorPolicyReceipt: Codable, Equatable {
    let schemaVersion: Int
    let headRef: String
    let projectRoot: String

    enum CodingKeys: String, SnakeCaseCodingKey { case schemaVersion, headRef, projectRoot }
}

enum PRMonitorHostPolicy {
    enum PolicyError: LocalizedError, Equatable {
        case denied(String)

        var errorDescription: String? {
            switch self {
            case let .denied(message):
                return message
            }
        }
    }

    static func defaultWorktreePath(projectRoot: String, prNumber: Int) -> String {
        (managedWorktreeRoot(projectRoot: projectRoot) as NSString)
            .appendingPathComponent("pr-\(prNumber)")
    }

    static func prepareWorktreePath(projectRoot: String, prNumber: Int, overridePath: String) throws -> String {
        let rawPath = overridePath.isEmpty
            ? defaultWorktreePath(projectRoot: projectRoot, prNumber: prNumber)
            : overridePath
        let path = standardizedAbsolutePath(rawPath, relativeTo: projectRoot)
        guard isManagedWorktreePath(path, projectRoot: projectRoot) else {
            throw PolicyError.denied(
                "worktree_path must stay under \(managedWorktreeRoot(projectRoot: projectRoot))"
            )
        }
        return path
    }

    static func preparedWorktreePath(_ rawPath: String, projectRoot: String) throws -> String {
        guard !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PolicyError.denied("worktree_path is required; run prepare_worktree first")
        }
        let path = standardizedAbsolutePath(rawPath, relativeTo: projectRoot)
        guard FileManager.default.fileExists(atPath: path) else {
            throw PolicyError.denied("worktree_path does not exist: \(path)")
        }
        guard isManagedWorktreePath(path, projectRoot: projectRoot) else {
            throw PolicyError.denied(
                "worktree_path must stay under \(managedWorktreeRoot(projectRoot: projectRoot))"
            )
        }
        let receipt = try readReceipt(worktreePath: path)
        guard comparablePath(receipt.projectRoot, relativeTo: projectRoot) == comparablePath(projectRoot, relativeTo: projectRoot) else {
            throw PolicyError.denied("prepared worktree policy belongs to a different project root")
        }
        return path
    }

    static func validateHeadRef(_ headRef: String) throws {
        let trimmed = headRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "HEAD" else {
            throw PolicyError.denied("head_ref must name a PR branch, not HEAD")
        }
        guard trimmed == headRef,
              !trimmed.hasPrefix("-"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/"),
              trimmed != "@"
        else {
            throw PolicyError.denied("head_ref has an invalid boundary character")
        }
        let forbiddenCharacters = CharacterSet(charactersIn: ":~^?*[\\")
        guard !trimmed.contains("//"),
              !trimmed.contains(".."),
              !trimmed.contains("@{"),
              !trimmed.hasSuffix("."),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              trimmed.rangeOfCharacter(from: forbiddenCharacters) == nil
        else {
            throw PolicyError.denied("head_ref is not a safe branch name")
        }
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: false) {
            let text = String(component)
            guard !text.isEmpty,
                  !text.hasPrefix("."),
                  !text.hasSuffix(".lock")
            else {
                throw PolicyError.denied("head_ref is not a safe branch name")
            }
        }
    }

    static func writeReceipt(worktreePath: String, projectRoot: String, headRef: String) throws {
        // The managed worktree is itself a checkout, so its `.burin/` is
        // project-local to that worktree and gets its own marker.
        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: worktreePath)
        let receipt = PRMonitorPolicyReceipt(
            schemaVersion: 1,
            headRef: headRef,
            projectRoot: standardizedAbsolutePath(projectRoot, relativeTo: projectRoot)
        )
        let data = try JSONEncoder().encode(receipt)
        try data.write(to: URL(fileURLWithPath: receiptPath(worktreePath: worktreePath)), options: .atomic)
    }

    static func readReceipt(worktreePath: String) throws -> PRMonitorPolicyReceipt {
        let path = receiptPath(worktreePath: worktreePath)
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let receipt = try JSONDecoder().decode(PRMonitorPolicyReceipt.self, from: data)
            guard receipt.schemaVersion == 1 else {
                throw PolicyError.denied("unsupported prepared worktree policy schema \(receipt.schemaVersion)")
            }
            return receipt
        } catch let error as PolicyError {
            throw error
        } catch {
            throw PolicyError.denied("prepared worktree policy missing or invalid at \(path): \(error.localizedDescription)")
        }
    }

    private static func managedWorktreeRoot(projectRoot: String) -> String {
        (projectRoot as NSString)
            .appendingPathComponent(".burin/worktrees/pr-monitor")
    }

    private static func isManagedWorktreePath(_ path: String, projectRoot: String) -> Bool {
        let root = comparablePath(managedWorktreeRoot(projectRoot: projectRoot), relativeTo: projectRoot)
        let candidate = comparablePath(path, relativeTo: projectRoot)
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        return candidate != root && candidate.hasPrefix(rootPrefix)
    }

    private static func comparablePath(_ path: String, relativeTo base: String) -> String {
        let absolute = standardizedAbsolutePath(path, relativeTo: base)
        if FileManager.default.fileExists(atPath: absolute) {
            return URL(fileURLWithPath: absolute)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
        }
        return absolute
    }

    private static func standardizedAbsolutePath(_ path: String, relativeTo base: String) -> String {
        let url: URL
        if (path as NSString).isAbsolutePath {
            url = URL(fileURLWithPath: path)
        } else {
            url = URL(fileURLWithPath: base).appendingPathComponent(path)
        }
        return url.standardizedFileURL.path
    }

    private static func receiptDirectory(worktreePath: String) -> String {
        (worktreePath as NSString).appendingPathComponent(".burin")
    }

    private static func receiptPath(worktreePath: String) -> String {
        (receiptDirectory(worktreePath: worktreePath) as NSString)
            .appendingPathComponent("pr-monitor-policy.json")
    }
}

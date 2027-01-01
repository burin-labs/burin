//
//  PermissionPolicyStore+PathRules.swift
//  BurinCore
//
//  Path rules for text that Burin picks by itself, outside a conversation.
//

import Foundation

extension PermissionPolicyStore {
    /// Input for a pipeline that runs beside a conversation. It gets the
    /// person's path rules, because it may put files it chose into a prompt.
    /// Input that isn't a map, or that carries its own rules, stays as it is.
    public func addingPathRules(to input: HarnValue?) -> HarnValue {
        guard var fields = input.map(\.asDict) ?? [:] else { return input ?? .dict([:]) }
        if fields["approval_policy"] == nil { fields["approval_policy"] = harnApprovalPolicy(mode: .auto) }
        return .dict(fields)
    }

    /// The files whose text an authored path rule keeps from a model that
    /// didn't ask for them, as if each were opened with `look`. Harn judges, as
    /// it does in `lib/host/file-access.harn`. Without an authored path rule
    /// nothing is asked, so a scan of a large project costs nothing extra.
    func filesKeptBack(among paths: Set<String>) -> Set<String> {
        let policy = harnApprovalPolicy(mode: .auto).asDict ?? [:]
        let hasPathRule = (policy["rules"]?.asList ?? []).contains { $0.asDict?["match"]?.asDict?["path"] != nil }
        guard hasPathRule else { return [] }
        guard let policyJSON = try? Self.json(of: policy) else {
            writeToStandardError("[PathRules] the path rules couldn't be checked, \(paths.count) files held back\n")
            return paths
        }
        func action(_ arguments: [String: ACPValue]) -> PermissionPolicyAction {
            let request = PermissionApprovalRequest(
                toolName: "look", rawArguments: arguments,
                policyDecision: ["context": .object(["side_effect": .string("read_only")])]
            )
            return evaluation(for: request, policyJSON: policyJSON).action
        }
        // A setting that asks about every read says nothing about one file.
        let asksForEveryRead = action([:]) == .ask
        return paths.filter { path in
            let action = action(["file": .string(path)])
            return action == .deny || (action == .ask && !asksForEveryRead)
        }
    }
}

extension ScanResult {
    /// Drops what a scan quotes from files that a path rule keeps back.
    mutating func leaveOutKeptBackText(rules: PermissionPolicyStore? = nil) {
        let keptBack = (rules ?? PermissionPolicyStore(projectRoot: project.rootPath))
            .filesKeptBack(among: Set(files.map(\.relativePath) + symbols.map(\.filePath)))
        guard !keptBack.isEmpty else { return }
        symbols.removeAll { keptBack.contains($0.filePath) }
        // The map quotes signatures, and nothing says from which file.
        repoMap = ""
        // A folder quotes lines of its files without naming them.
        let quoted = Set(keptBack.map { ($0 as NSString).deletingLastPathComponent })
        for index in folders.indices {
            let path = folders[index].relativePath
            guard quoted.contains(path == "." ? "" : path) else { continue }
            folders[index].context.importExamples = []
            folders[index].context.assertionExamples = []
            folders[index].context.setupPatterns = []
            folders[index].context.exports = []
        }
    }
}

//
//  ProjectGit.swift
//  BurinCore
//
//  How Burin's own Git calls run inside a folder. A repository's configuration
//  can name programs for Git to run, so until the folder is trusted Burin only
//  reads, and tells Git to run none of them. Every Git call in a folder comes
//  through here; the `project_git_only` lint rule rejects one that does not.
//

import Foundation

public struct ProjectGit: Sendable, Equatable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]

    /// Whether this Mac has a usable Git. Asking runs nothing in a folder.
    public static var isAvailable: Bool { GitExecutableResolver.resolve() != nil }

    /// What to launch for `arguments`. Nil when the call waits for trust, or
    /// when there is no Git to run.
    public static func launch(
        _ arguments: [String],
        at directory: String,
        executable: String? = nil,
        trusted: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ProjectGit? {
        guard let executable = executable ?? GitExecutableResolver.resolve() else { return nil }
        if trusted { return ProjectGit(executable: executable, arguments: arguments, environment: environment) }
        guard let verbIndex = verbIndex(in: arguments) else { return nil }
        let verb = arguments[verbIndex]
        guard readsOnly(verb, Array(arguments[(verbIndex + 1)...])) else { return nil }

        let contained = environment.merging(readOnlyEnvironment) { _, new in new }
        var overrides = programSettings
        var arguments = arguments
        if fileContentVerbs.contains(verb) {
            guard let named = namedPrograms(at: directory, executable: executable, environment: contained) else {
                return nil
            }
            overrides += named
            // A submodule has its own configuration, which these overrides do not reach.
            if verb != "blame" { arguments.insert("--ignore-submodules=all", at: verbIndex + 1) }
            if verb != "status" { arguments.insert(contentsOf: ["--no-ext-diff", "--no-textconv"], at: verbIndex + 1) }
        }
        return ProjectGit(
            executable: executable, arguments: arguments,
            environment: contained.merging(configuration(overrides, over: environment)) { _, new in new }
        )
    }

    /// The same limits as environment variables, for a bundled pipeline that
    /// runs Git itself in a folder that is not trusted yet.
    static func pipelineEnvironment(at directory: String, over environment: [String: String]) -> [String: String] {
        guard let executable = GitExecutableResolver.resolve() else { return [:] }
        let named = namedPrograms(
            at: directory, executable: executable,
            environment: environment.merging(readOnlyEnvironment) { _, new in new }
        ) ?? []
        let overrides = programSettings + named
            + [Setting(key: "diff.ignoreSubmodules", value: "all")]
            + submoduleNames(at: directory, executable: executable, environment: environment)
                .map { Setting(key: "submodule.\($0).ignore", value: "all") }
        return readOnlyEnvironment.merging(configuration(overrides, over: environment)) { _, new in new }
    }

    private static let readOnlyEnvironment = [
        "GIT_OPTIONAL_LOCKS": "0",
        // Reading a missing object must not contact a remote.
        "GIT_NO_LAZY_FETCH": "1",
        "GIT_ALLOW_PROTOCOL": "none"
    ]

    /// Settings given this way win over every configuration file.
    private static func configuration(
        _ settings: [Setting], over environment: [String: String]
    ) -> [String: String] {
        let inherited = Int(environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
        var variables = ["GIT_CONFIG_COUNT": String(inherited + settings.count)]
        for (offset, setting) in settings.enumerated() {
            variables["GIT_CONFIG_KEY_\(inherited + offset)"] = setting.key
            variables["GIT_CONFIG_VALUE_\(inherited + offset)"] = setting.value
        }
        return variables
    }

    private struct Setting: Sendable { let key: String; let value: String }

    private static let programSettings: [Setting] = [
        Setting(key: "core.fsmonitor", value: "false"),
        Setting(key: "core.hooksPath", value: "/dev/null"),
        Setting(key: "core.pager", value: "cat"),
        Setting(key: "diff.external", value: ""),
        Setting(key: "log.showSignature", value: "false"),
        Setting(key: "gpg.program", value: "false"),
        Setting(key: "gpg.openpgp.program", value: "false"),
        Setting(key: "gpg.x509.program", value: "false"),
        Setting(key: "gpg.ssh.program", value: "false")
    ]

    /// These read file contents, so they can also run filters and diff programs.
    private static let fileContentVerbs: Set<String> = ["status", "diff", "show", "log", "blame"]
    private static let otherReadVerbs: Set<String> = [
        "rev-parse", "rev-list", "merge-base", "name-rev", "symbolic-ref", "ls-files", "check-ignore"
    ]

    private static func readsOnly(_ verb: String, _ rest: [String]) -> Bool {
        switch verb {
        case "worktree": return rest.first == "list"
        case "remote": return rest.first == "get-url"
        case "branch": return rest.allSatisfy { $0.hasPrefix("--format=") }
        case "symbolic-ref": return rest.count == 1
        default: return fileContentVerbs.contains(verb) || otherReadVerbs.contains(verb)
        }
    }

    private static func verbIndex(in arguments: [String]) -> Int? {
        var index = 0
        while index < arguments.count {
            guard arguments[index].hasPrefix("-") else { return index }
            index += ["-C", "-c"].contains(arguments[index]) ? 2 : 1
        }
        return nil
    }

    /// Filters and diff programs the repository itself names, each switched off.
    /// Nil when they cannot be listed.
    private static func namedPrograms(
        at directory: String, executable: String, environment: [String: String]
    ) -> [Setting]? {
        guard let fields = listConfiguration(
            ["--show-scope", "--includes"], at: directory, executable: executable, environment: environment
        ) else { return nil }
        var settings: [String: String] = [:]
        for index in stride(from: 0, to: fields.count - 1, by: 2) where ["local", "worktree"].contains(fields[index]) {
            guard let key = fields[index + 1].components(separatedBy: "\n").first,
                  let dot = key.lastIndex(of: ".") else { continue }
            let name = key[..<dot]
            if name.hasPrefix("filter.") {
                for setting in ["clean", "smudge", "process"] { settings["\(name).\(setting)"] = "" }
                settings["\(name).required"] = "false"
            } else if name.hasPrefix("diff.") {
                // Git has no "none" for these two. An empty command makes a diff that
                // asks for it fail, and `cat` returns the text unchanged.
                settings["\(name).command"] = ""
                settings["\(name).textconv"] = "cat"
            }
        }
        return settings.map { Setting(key: $0.key, value: $0.value) }
    }

    private static func submoduleNames(
        at directory: String, executable: String, environment: [String: String]
    ) -> Set<String> {
        let fields = (listConfiguration([], at: directory, executable: executable, environment: environment) ?? [])
            + (listConfiguration(["--file", ".gitmodules"], at: directory, executable: executable, environment: environment) ?? [])
        return Set(fields.compactMap { field in
            guard let key = field.components(separatedBy: "\n").first, key.hasPrefix("submodule."),
                  let dot = key.lastIndex(of: "."), key.index(key.startIndex, offsetBy: 10) < dot else { return nil }
            return String(key[key.index(key.startIndex, offsetBy: 10)..<dot])
        })
    }

    private static func listConfiguration(
        _ options: [String], at directory: String, executable: String, environment: [String: String]
    ) -> [String]? {
        guard let result = try? SubprocessDrain.run(
            executable: executable, arguments: ["config", "--list", "-z"] + options,
            currentDirectory: directory, environment: environment, timeout: 10, outputMode: .discardStderr
        ), result.exitCode == 0 else { return nil }
        return result.stdout.components(separatedBy: "\0")
    }
}

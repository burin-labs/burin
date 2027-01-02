//
//  BreakpointSupportPolicy.swift
//  burin
//
//  Centralizes whether a file should advertise editor breakpoints.
//  Breakpoint suppression is intentionally narrow: docs / config / markup /
//  data files should not show breakpoint affordances, but real source files
//  remain eligible even when the repo does not yet ship a runnable adapter.
//

import Foundation
import BurinCore

enum BreakpointSupportPolicy {
    static let allowAnyFileDefaultsKey = "burin.debug.allowBreakpointsInAnyFile"

    enum Eligibility: Equatable {
        case allowed
        case blocked(reason: String)

        var isAllowed: Bool {
            if case .allowed = self { return true }
            return false
        }

        var reason: String? {
            if case .blocked(let reason) = self { return reason }
            return nil
        }
    }

    private static let nonExecutableLanguageIDs: Set<String> = [
        "css",
        "dockerfile",
        "graphql",
        "html",
        "json",
        "markdown",
        "plaintext",
        "protobuf",
        "sql",
        "terraform",
        "toml",
        "xml",
        "yaml"
    ]

    private static let nonExecutableExtensions: Set<String> = [
        "css",
        "dockerfile",
        "gql",
        "graphql",
        "hcl",
        "htm",
        "html",
        "json",
        "jsonc",
        "less",
        "log",
        "markdown",
        "md",
        "plist",
        "proto",
        "scss",
        "sql",
        "svg",
        "tf",
        "tfvars",
        "toml",
        "txt",
        "xml",
        "yaml",
        "yml"
    ]

    private static let executableExtensions: Set<String> = {
        loadBundledSourceExtensions().union(["harn"])
    }()

    static func eligibility(
        forFilePath filePath: String,
        languageId: String,
        displayName: String,
        defaults: UserDefaults = .standard
    ) -> Eligibility {
        if defaults.bool(forKey: allowAnyFileDefaultsKey) {
            return .allowed
        }

        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        let normalizedLanguage = languageId.lowercased()
        if executableExtensions.contains(ext) || normalizedLanguage == "harn" {
            return .allowed
        }

        if nonExecutableLanguageIDs.contains(normalizedLanguage) || nonExecutableExtensions.contains(ext) {
            return .blocked(reason: suppressionReason(displayName: displayName))
        }

        return .allowed
    }

    private static func suppressionReason(displayName: String) -> String {
        String(localized: "Breakpoints aren't available in \(displayName) files because this file type is not executable.")
    }

    private static func loadBundledSourceExtensions() -> Set<String> {
        guard let url = BurinCoreResources.bundle.url(
            forResource: "language-catalog",
            withExtension: "json",
            subdirectory: "pipelines/data"
        ),
        let data = try? Data(contentsOf: url),
        let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return []
        }

        var result: Set<String> = []
        for entry in parsed {
            guard let extensions = entry["extensions"] as? [String] else { continue }
            for raw in extensions {
                let normalized = raw.lowercased().replacingOccurrences(of: ".", with: "")
                guard !normalized.isEmpty else { continue }
                result.insert(normalized)
            }
        }
        return result
    }
}

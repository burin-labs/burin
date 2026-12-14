//
//  CredentialPrecedence.swift
//  BurinCore
//
//  Ordered discovery of provider credentials outside the Harn sandbox.
//  Process environment wins, then the first readable dotenv among the
//  candidate list, then an injected durable-store reader. Candidate
//  construction and file parsing live here so every Swift host executes
//  the same search; Keychain/client access stays with the caller.
//

import Foundation

/// The credential-source ladder `AGENTS.md` declares, as a pure function of
/// injected readers. Hosts supply process environment, file contents, and
/// optionally a durable-store lookup; they do not re-state the order.
public enum CredentialPrecedence {
    /// Environment variables that name the canonical `.env` pointer shared
    /// with eval tooling. When set, the pointed-at file is the single source
    /// of truth for file-tier credentials, so the thin user-scope fallback
    /// cannot shadow it. `BURIN_EVAL_ENV_FILE` is primary;
    /// `BURIN_EVAL_DOTENV_PATH` is the long-standing alias.
    public static let canonicalEnvFileKeys = ["BURIN_EVAL_ENV_FILE", "BURIN_EVAL_DOTENV_PATH"]

    public enum Tier: String, Sendable, Equatable {
        case processEnvironment
        case dotenvFile
        case durableStore
    }

    public struct Hit: Sendable, Equatable {
        public let value: String
        public let envKey: String
        public let tier: Tier
    }

    public struct LoadedDotEnv: Sendable, Equatable {
        public let path: String
        public let values: [String: String]
    }

    /// Default file-tier search paths: the canonical pointer, then the
    /// project `.env` of each root in `projectRoots`, then any host-supplied
    /// extras, then the user-scope `~/.burin/.env` fallback.
    ///
    /// This is the order `AGENTS.md` documents and `provider_env.rs` runs on
    /// the Rust side. The project tier was missing here, so a Swift host with
    /// a key only in `<project>/.env` read nothing from the file tiers while
    /// the TUI beside it read the key (bc#7623). Hosts pass the roots they
    /// know (see [`projectRoots(explicit:environment:currentDirectory:)`]) and
    /// any layout-specific extra (the IDE's `.build/debug` relative path); they
    /// do not re-implement the ranking.
    public static func defaultDotEnvCandidates(
        environment: [String: String],
        projectRoots: [String] = [],
        extraCandidates: [String] = []
    ) -> [String] {
        var candidates: [String] = []
        for key in canonicalEnvFileKeys {
            if let value = environment[key]?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
                candidates.append(value)
                break
            }
        }
        for root in projectRoots {
            candidates.append((root as NSString).appendingPathComponent(".env"))
        }
        candidates.append(contentsOf: extraCandidates)
        candidates.append(BurinPlatformPaths.burinFile(".env"))
        return candidates
    }

    /// The roots whose `.env` serves the project tier, in precedence order and
    /// deduplicated: the caller's explicit root, then `HARN_PROJECT_ROOT`, then
    /// the process working directory.
    ///
    /// The same list `provider_env::project_roots` builds. The launch
    /// directory stays in the list because swapping an agent's workspace does
    /// not move the user's installation: a host whose working root is a
    /// private scratch directory (assistant mode, the gauntlet's fixture copy)
    /// must still read the `.env` of the project it was started from.
    public static func projectRoots(
        explicit: String?,
        environment: [String: String],
        currentDirectory: String? = FileManager.default.currentDirectoryPath
    ) -> [String] {
        var roots: [String] = []
        for candidate in [explicit, environment["HARN_PROJECT_ROOT"], currentDirectory] {
            guard let root = nonEmpty(candidate) else { continue }
            let standardized = (root as NSString).standardizingPath
            if !roots.contains(standardized) {
                roots.append(standardized)
            }
        }
        return roots
    }

    /// Why a named credential source could not be used. Distinct from "the
    /// file has no matching key": a source the operator pointed at and that
    /// cannot be read is a broken configuration, and reading past it to a
    /// lower tier would resolve a different provider's key in silence.
    public enum SourceError: Error, Equatable, Sendable {
        case unreadable(path: String)

        public var typedReason: String {
            switch self {
            case .unreadable(let path):
                return "credential source \(path) exists but could not be read as UTF-8 text"
            }
        }
    }

    /// Read one dotenv source the caller named, failing typed when it cannot
    /// be read. A missing file is also an error here: the caller asked for
    /// this path specifically, so its absence is a fact to report, not a tier
    /// to skip. The lenient [`loadDotEnv(at:)`] remains for candidate walks.
    public static func readDotEnv(at path: String) throws -> [String: String] {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw SourceError.unreadable(path: path)
        }
        return parseDotEnv(contents)
    }

    /// First non-empty value across `envKeys`, trying process environment,
    /// then the loaded dotenv, then the durable reader, per key. Preferred
    /// spellings therefore win even when they exist only in a lower file
    /// and an alias is exported in the process environment.
    public static func resolve(
        envKeys: [String],
        processEnvironment: [String: String],
        dotenv: [String: String],
        durableValue: ((String) -> String?)? = nil
    ) -> Hit? {
        for envKey in envKeys {
            if let value = nonEmpty(processEnvironment[envKey]) {
                return Hit(value: value, envKey: envKey, tier: .processEnvironment)
            }
            if let value = nonEmpty(dotenv[envKey]) {
                return Hit(value: value, envKey: envKey, tier: .dotenvFile)
            }
            if let durableValue, let value = nonEmpty(durableValue(envKey)) {
                return Hit(value: value, envKey: envKey, tier: .durableStore)
            }
        }
        return nil
    }

    /// Resolve every independent input, rather than choosing one alternative.
    /// SDK profile, token and region inputs keep their own process/file tier;
    /// the SDK's remaining default chain belongs to its runtime, not Keychain.
    public static func resolveIndependent(
        envKeys: some Sequence<String>,
        processEnvironment: [String: String],
        dotenv: [String: String]
    ) -> [String: Hit] {
        var hits: [String: Hit] = [:]
        for envKey in Set(envKeys) {
            if let hit = resolve(
                envKeys: [envKey], processEnvironment: processEnvironment, dotenv: dotenv
            ) {
                hits[envKey] = hit
            }
        }
        return hits
    }

    /// First candidate that exists on disk and parses to at least an empty
    /// map. Missing files are skipped; an unreadable file is treated as
    /// empty and still wins, matching the IDE's historical "first path
    /// that exists" rule.
    public static func loadFirstDotEnv(candidates: [String]) -> LoadedDotEnv? {
        for path in candidates {
            let resolved = (path as NSString).standardizingPath
            guard FileManager.default.fileExists(atPath: resolved) else { continue }
            return LoadedDotEnv(path: resolved, values: loadDotEnv(at: resolved))
        }
        return nil
    }

    public static func loadDotEnv(at path: String) -> [String: String] {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            return [:]
        }
        return parseDotEnv(contents)
    }

    public static func parseDotEnv(_ contents: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in contents.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
            var rawValue = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if rawValue.unicodeScalars.contains(where: { $0.value == 0 }) {
                logger.info("Skipping .env line with NUL byte for key \(key)")
                continue
            }
            if (rawValue.hasPrefix("\"") && rawValue.hasSuffix("\"") && rawValue.count >= 2)
                || (rawValue.hasPrefix("'") && rawValue.hasSuffix("'") && rawValue.count >= 2) {
                rawValue.removeFirst()
                rawValue.removeLast()
            }
            let decoded = decodeDotEnvEscapes(rawValue)
            if decoded.unicodeScalars.contains(where: { scalar in
                scalar.value == 0 || scalar.value == 0x0A || scalar.value == 0x0D
            }) {
                logger.info("Skipping .env line with embedded newline/NUL for key \(key)")
                continue
            }
            result[key] = decoded
        }
        return result
    }

    /// Decode the small set of backslash escapes a dotenv consumer is
    /// expected to handle. Deliberately not full shell-style expansion.
    public static func decodeDotEnvEscapes(_ input: String) -> String {
        guard input.contains("\\") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        var iterator = input.makeIterator()
        while let ch = iterator.next() {
            if ch == "\\" {
                if let next = iterator.next() {
                    switch next {
                    case "n": output.append("\n")
                    case "t": output.append("\t")
                    case "r": output.append("\r")
                    case "\"": output.append("\"")
                    case "'": output.append("'")
                    case "\\": output.append("\\")
                    default:
                        output.append(ch)
                        output.append(next)
                    }
                } else {
                    output.append(ch)
                }
            } else {
                output.append(ch)
            }
        }
        return output
    }

    public static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static let logger = BurinLogger(subsystem: "com.burin.code", category: "CredentialPrecedence")
}

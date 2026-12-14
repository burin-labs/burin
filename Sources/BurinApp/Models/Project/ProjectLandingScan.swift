//
//  ProjectLandingScan.swift
//  burin
//
//  Picks what to show when a project opens with nothing else on screen.
//

import Foundation
import os

private let landingScanLogger = Logger(subsystem: "com.burin.code", category: "ProjectLandingScan")

/// The filesystem walks behind the project landing screen.
///
/// Both enumerate directories and stat files, which on a large repo is
/// thousands of calls — so neither may run on the main actor, and neither is
/// isolated to it (bc#6610). `FileSystemModel` owns the project state and runs
/// these off-actor; this type owns only the traversal.
enum ProjectLandingScan {

    /// The README-ish file to land on, or `nil` when the project has none.
    /// Falls back to the alphabetically first root-level prose file.
    static func preferredLandingFile(rootPath: String, fm: FileManager) -> String? {
        let preferredNames = [
            "README.md", "README.markdown", "README.txt", "README.rst", "README",
            "readme.md", "readme.markdown", "readme.txt", "readme.rst", "readme"
        ]
        let proseExtensions = ["md", "markdown", "txt", "rst", "adoc"]

        do {
            let entries = try fm.contentsOfDirectory(atPath: rootPath)
            for name in preferredNames {
                let fullPath = (rootPath as NSString).appendingPathComponent(name)
                var isDirectory: ObjCBool = false
                if entries.contains(name),
                   fm.fileExists(atPath: fullPath, isDirectory: &isDirectory),
                   !isDirectory.boolValue {
                    return fullPath
                }
            }

            return entries
                .filter { !$0.hasPrefix(".") }
                .map { (name: $0, path: (rootPath as NSString).appendingPathComponent($0)) }
                .filter { candidate in
                    var isDirectory: ObjCBool = false
                    guard fm.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                          !isDirectory.boolValue else {
                        return false
                    }
                    let ext = (candidate.name as NSString).pathExtension.lowercased()
                    return proseExtensions.contains(ext)
                }
                .min { lhs, rhs in
                    lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }?
                .path
        } catch {
            landingScanLogger.error(
                "Failed to determine preferred landing file in \(rootPath, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private struct Candidate {
        let path: String
        let depth: Int
        let size: Int
    }

    /// Up to `limit` shallow, small, readable files — the ones whose first
    /// glance is actually useful. Bounded at depth 4 and 120 candidates so the
    /// walk stays proportionate on a large repo.
    static func suggestions(
        rootPath: String,
        fm: FileManager,
        hiddenNames: Set<String>,
        allowedExtensions: Set<String>,
        limit: Int
    ) -> [String] {
        let candidates = collectCandidates(
            rootPath: rootPath,
            fm: fm,
            hiddenNames: hiddenNames,
            allowedExtensions: allowedExtensions
        )
        guard !candidates.isEmpty else { return [] }

        let sortedSizes = candidates.map(\.size).sorted()
        let median = sortedSizes[sortedSizes.count / 2]
        let byShallowestThenSmallest: (Candidate, Candidate) -> Bool = {
            if $0.depth != $1.depth { return $0.depth < $1.depth }
            if $0.size != $1.size { return $0.size < $1.size }
            return $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending
        }
        let preferredPool = candidates
            .filter { $0.size <= median }
            .sorted(by: byShallowestThenSmallest)
        let fallbackPool = candidates.sorted(by: byShallowestThenSmallest)

        let picked = Array((preferredPool.isEmpty ? fallbackPool : preferredPool).prefix(limit))
        if picked.count == limit {
            return picked.map(\.path)
        }

        var combined = picked
        for candidate in fallbackPool where combined.count < limit {
            guard !combined.contains(where: { $0.path == candidate.path }) else { continue }
            combined.append(candidate)
        }
        return combined.prefix(limit).map(\.path)
    }

    private static func collectCandidates(
        rootPath: String,
        fm: FileManager,
        hiddenNames: Set<String>,
        allowedExtensions: Set<String>
    ) -> [Candidate] {
        var candidates: [Candidate] = []

        func scan(_ dirPath: String, depth: Int) {
            guard depth < 4, candidates.count < 120 else { return }
            let entries: [String]
            do {
                entries = try fm.contentsOfDirectory(atPath: dirPath)
            } catch CocoaError.fileReadNoSuchFile {
                return
            } catch {
                landingScanLogger.error(
                    "Failed to enumerate landing suggestions in \(dirPath, privacy: .private(mask: .hash)): \(error.localizedDescription)"
                )
                return
            }

            for entry in entries.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
                guard !hiddenNames.contains(entry) else { continue }
                guard !entry.hasPrefix(".") || entry == ".env.example" else { continue }

                let fullPath = (dirPath as NSString).appendingPathComponent(entry)
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: fullPath, isDirectory: &isDirectory) else { continue }

                if isDirectory.boolValue {
                    scan(fullPath, depth: depth + 1)
                    continue
                }

                let ext = (entry as NSString).pathExtension.lowercased()
                let lowerName = entry.lowercased()
                let isLikelyText = allowedExtensions.contains(ext) ||
                    lowerName == "readme" || lowerName.hasPrefix("readme.")
                guard isLikelyText else { continue }

                let attributes: [FileAttributeKey: Any]?
                do {
                    attributes = try fm.attributesOfItem(atPath: fullPath)
                } catch CocoaError.fileReadNoSuchFile {
                    continue
                } catch {
                    landingScanLogger.error(
                        "Failed to read file attributes for landing suggestion \(fullPath, privacy: .private(mask: .hash)): \(error.localizedDescription)"
                    )
                    continue
                }
                let size = (attributes?[.size] as? NSNumber)?.intValue ?? Int.max
                guard size > 0, size < 40_000 else { continue }
                candidates.append(Candidate(path: fullPath, depth: depth, size: size))
                if candidates.count >= 120 { break }
            }
        }

        scan(rootPath, depth: 0)
        return candidates
    }
}

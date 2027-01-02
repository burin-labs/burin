//
//  WorktreeMergeService.swift
//  burin
//
//  Merges AI learnings (experience bank + lessons) from a worktree's .burin/
//  back to the main project's .burin/ when a worktree is removed.
//

import BurinCore
import Foundation

enum WorktreeMergeService {

    /// Merge experience bank trajectories and lessons from a worktree to the main project
    static func merge(from worktreePath: String, to mainProjectRoot: String) {
        let ebCount = mergeExperienceBank(from: worktreePath, to: mainProjectRoot)
        let lessonsCount = mergeLessons(from: worktreePath, to: mainProjectRoot)

        AppLogger.shared.info("worktree_merge", data: [
            "from": worktreePath,
            "to": mainProjectRoot,
            "experience_bank_copied": String(ebCount),
            "lessons_added": String(lessonsCount)
        ])
    }

    // MARK: - Experience bank

    /// Copy trajectory JSON files from worktree to main, skipping duplicates (same filename = same trajectory ID).
    /// Returns the number of trajectories copied.
    @discardableResult
    private static func mergeExperienceBank(from worktreePath: String, to mainProjectRoot: String) -> Int {
        let fm = FileManager.default
        let sourceDir = (burinDir(worktreePath) as NSString).appendingPathComponent("experience-bank")
        let destDir = (burinDir(mainProjectRoot) as NSString).appendingPathComponent("experience-bank")

        guard fm.fileExists(atPath: sourceDir) else { return 0 }

        do {
            try ProjectHousekeeping.makeFolder(".burin/experience-bank", in: mainProjectRoot)
        } catch {
            AppLogger.shared.warn("worktree_merge_eb_create_dir_failed", data: [
                "dir": destDir,
                "error": error.localizedDescription
            ])
            return 0
        }

        let files: [String]
        do {
            files = try fm.contentsOfDirectory(atPath: sourceDir)
        } catch {
            AppLogger.shared.warn("worktree_merge_eb_list_failed", data: [
                "dir": sourceDir,
                "error": error.localizedDescription
            ])
            return 0
        }

        var copied = 0
        for file in files where file.hasSuffix(".json") {
            let sourcePath = (sourceDir as NSString).appendingPathComponent(file)
            let destPath = (destDir as NSString).appendingPathComponent(file)

            guard !fm.fileExists(atPath: destPath) else { continue }

            do {
                let trajectory = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
                try ProjectHousekeeping.write(trajectory, to: ".burin/experience-bank/\(file)", in: mainProjectRoot)
                copied += 1
            } catch {
                AppLogger.shared.warn("worktree_merge_eb_failed", data: [
                    "file": file,
                    "error": error.localizedDescription
                ])
            }
        }
        return copied
    }

    // MARK: - Lessons

    /// Parse both lessons.md files and append unique bullet entries from worktree to main.
    /// Caps total lessons at 20 entries to keep the file concise for prompt injection.
    /// Returns the number of new lessons added.
    @discardableResult
    private static func mergeLessons(from worktreePath: String, to mainProjectRoot: String) -> Int {
        let sourcePath = (burinDir(worktreePath) as NSString).appendingPathComponent("lessons.md")
        let destPath = (burinDir(mainProjectRoot) as NSString).appendingPathComponent("lessons.md")

        let sourceContent: String
        do {
            sourceContent = try String(contentsOfFile: sourcePath, encoding: .utf8)
        } catch {
            let nsError = error as NSError
            if nsError.code != NSFileReadNoSuchFileError {
                AppLogger.shared.warn("worktree_merge_lessons_read_source_failed", data: [
                    "path": sourcePath,
                    "error": error.localizedDescription
                ])
            }
            return 0
        }

        let sourceBullets = sourceContent
            .components(separatedBy: "\n")
            .filter { $0.hasPrefix("- ") }

        guard !sourceBullets.isEmpty else { return 0 }

        let destContent: String
        do {
            destContent = try String(contentsOfFile: destPath, encoding: .utf8)
        } catch {
            let nsError = error as NSError
            if nsError.code == NSFileReadNoSuchFileError {
                destContent = "# Lessons learned\n\n"
            } else {
                AppLogger.shared.warn("worktree_merge_lessons_read_dest_failed", data: [
                    "path": destPath,
                    "error": error.localizedDescription
                ])
                destContent = "# Lessons learned\n\n"
            }
        }
        let destBullets = Set(
            destContent
                .components(separatedBy: "\n")
                .filter { $0.hasPrefix("- ") }
                .map { $0.trimmingCharacters(in: .whitespaces) }
        )

        let newBullets = sourceBullets.filter { bullet in
            !destBullets.contains(bullet.trimmingCharacters(in: .whitespaces))
        }

        guard !newBullets.isEmpty else { return 0 }

        // Cap at 20 total entries to keep the file concise for prompt injection
        let maxNew = max(0, 20 - destBullets.count)
        let bulletsToAdd = Array(newBullets.prefix(maxNew))

        guard !bulletsToAdd.isEmpty else { return 0 }

        var updated = destContent
        if !updated.hasSuffix("\n") {
            updated += "\n"
        }
        updated += bulletsToAdd.joined(separator: "\n") + "\n"

        do {
            try ProjectFile.write(updated, to: destPath, by: .assistant(roots: [mainProjectRoot]))
        } catch {
            AppLogger.shared.warn("worktree_merge_lessons_failed", data: [
                "error": error.localizedDescription
            ])
        }
        return bulletsToAdd.count
    }
}

import Foundation

public enum OutputManager {
    public static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.components(separatedBy: "\n").count
    }

    /// Delete a temp output file. Validates the path is in the system temp directory.
    /// Returns true if the file was deleted or didn't exist.
    public static func cleanupTempFile(_ path: String) -> Bool {
        let tempRoot = FileManager.default.temporaryDirectory.path
        guard CoreToolExecutor.pathIsContained(path, inRoot: tempRoot) else {
            logger.warning("Refusing to delete non-temp file: \(path)")
            return false
        }
        do {
            if FileManager.default.fileExists(atPath: path) {
                try FileManager.default.removeItem(atPath: path)
            }
            return true
        } catch {
            logger.warning("Failed to clean up temp file \(path): \(error.localizedDescription)")
            return false
        }
    }

    private static let logger = BurinLogger(subsystem: "tools", category: "output")
}

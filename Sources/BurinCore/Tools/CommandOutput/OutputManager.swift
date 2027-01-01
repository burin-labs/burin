import Foundation

public enum OutputManager {
    public static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.components(separatedBy: "\n").count
    }
}

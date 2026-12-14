import Foundation

class GitConflictHighlighter {
    /// Count the number of conflict regions in a file
    static func conflictCount(_ text: String) -> Int {
        text.components(separatedBy: "<<<<<<<").count - 1
    }
}

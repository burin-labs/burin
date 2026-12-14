import Foundation

/// Compact elapsed-time text for live timers: `42s`, `1m 4s`, `1h 2m`.
enum ElapsedTime {
    static func compact(seconds: Int) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }
}

import Foundation

extension Date {
    /// "now", "5 min. ago", "yesterday", in the person's language. The last
    /// minute, and a time in the future from a clock that is off, read "now".
    func timeAgo(locale: Locale = .autoupdatingCurrent) -> String {
        let shown = timeIntervalSinceNow > -60 ? Date.now : self
        return shown.formatted(Date.RelativeFormatStyle(presentation: .named, unitsStyle: .abbreviated, locale: locale))
    }
}

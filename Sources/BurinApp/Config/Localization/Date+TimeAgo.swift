import Foundation

extension Date {
    /// "now", "5 min. ago", "1 day ago", in the person's language. The last
    /// minute, and a time in the future from a clock that is off, read "now".
    func timeAgo(locale: Locale = .autoupdatingCurrent) -> String {
        let isNow = timeIntervalSinceNow > -60
        let style = Date.RelativeFormatStyle(
            presentation: isNow ? .named : .numeric, unitsStyle: .abbreviated, locale: locale
        )
        return (isNow ? Date.now : self).formatted(style)
    }
}

import Foundation
import LanguageServerProtocol

extension String {
    /// Whether two texts are the same bytes. `==` also calls an accented letter
    /// equal to the letter followed by its accent, which a file, a server and an
    /// undo step do not.
    public func isSameText(as other: String) -> Bool {
        var one = self
        var other = other
        return one.withUTF8 { one in
            other.withUTF8 { other in
                guard one.count == other.count, let start = one.baseAddress, let otherStart = other.baseAddress
                else { return one.count == other.count }
                return start == otherStart || memcmp(start, otherStart, one.count) == 0
            }
        }
    }
}

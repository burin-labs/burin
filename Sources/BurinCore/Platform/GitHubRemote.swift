import Foundation

public enum GitHubRemote {
    /// The `owner/name` a git remote's address stands for, or nil when it isn't
    /// on github.com: the same name on another host is somebody else's repository.
    public static func repository(ofAddress address: String) -> String? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortForm = "git@github.com:"
        let path: String
        if address.lowercased().hasPrefix(shortForm) {
            path = String(address.dropFirst(shortForm.count))
        } else if let url = URLComponents(string: address), ["https", "ssh"].contains(url.scheme?.lowercased()),
                  url.host?.lowercased() == "github.com" {
            path = url.path
        } else {
            return nil
        }
        var parts = path.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        if parts[1].hasSuffix(".git") { parts[1].removeLast(".git".count) }
        let isName = { (part: String) in part.range(of: #"^(?!\.{1,2}$)[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil }
        return parts.allSatisfy(isName) ? parts.joined(separator: "/") : nil
    }
}

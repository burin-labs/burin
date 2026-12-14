import Foundation

enum LSPProtocolFraming {
    static func contentLength(from headerString: String) -> Int? {
        for line in headerString.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                  let length = Int(parts[1].trimmingCharacters(in: .whitespaces)),
                  length >= 0 else { continue }
            return length
        }
        return nil
    }
}

public enum LSPFileURI {
    public static func uri(forPath path: String) -> String {
        URL(fileURLWithPath: path).absoluteString
    }

    public static func filePath(from uri: String) -> String {
        guard uri.hasPrefix("file://") else { return uri }
        if let url = URL(string: uri), url.isFileURL {
            return url.path
        }
        let rawPath = String(uri.dropFirst("file://".count))
        let path = rawPath.hasPrefix("localhost/") ? String(rawPath.dropFirst("localhost".count)) : rawPath
        return path.removingPercentEncoding ?? path
    }
}

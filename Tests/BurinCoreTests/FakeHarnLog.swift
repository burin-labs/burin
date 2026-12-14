import Foundation

private enum FakeHarnLogError: Error {
    case nonObjectRecord
}

/// The fake runtime appends JSONL while tests inspect it. Only a newline
/// publishes a record; an unfinished UTF-8 suffix must not hide earlier ones.
func readFakeHarnLog(in log: URL) throws -> [[String: Any]] {
    guard let data = try? Data(contentsOf: log),
          let lastNewline = data.lastIndex(of: 0x0A) else { return [] }
    return try data[...lastNewline].split(separator: 0x0A).map { line in
        guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
            throw FakeHarnLogError.nonObjectRecord
        }
        return object
    }
}

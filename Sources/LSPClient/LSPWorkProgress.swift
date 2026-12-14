import LanguageServerProtocol

struct LSPWorkProgress {
    private(set) var starts = 0
    private(set) var completions = 0
    private(set) var active: Set<ProgressToken> = []

    mutating func record(token: ProgressToken, completed: Bool) {
        if completed {
            if active.remove(token) != nil { completions += 1 }
        } else if active.insert(token).inserted {
            starts += 1
        }
    }

    func satisfies(forCompletion: Bool, after count: Int) -> Bool {
        if forCompletion { return completions > count && active.isEmpty }
        return starts > count
    }
}

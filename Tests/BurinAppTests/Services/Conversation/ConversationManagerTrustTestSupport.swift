import BurinCore

enum ConversationManagerTrustTestSupport {
    static func resolver(trustedRoots: [String]) -> (String) -> WorkspaceTrustLevel {
        let normalized = Set(trustedRoots.map(WorkspaceTrustStore.normalizedProjectRoot))
        return { root in
            normalized.contains(WorkspaceTrustStore.normalizedProjectRoot(root)) ? .trusted : .untrusted
        }
    }
}

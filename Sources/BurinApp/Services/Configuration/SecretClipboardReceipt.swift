import Foundation
import AppKit
import CryptoKit

/// A paste receipt holds a digest, not a second copy of the secret.
struct SecretClipboardReceipt: Equatable {
    let changeCount: Int
    private let digest: Data

    init(changeCount: Int, pastedValue: String) {
        self.changeCount = changeCount
        digest = Data(SHA256.hash(data: Data(pastedValue.utf8)))
    }

    func matches(changeCount: Int, clipboardValue: String, addedValue: String) -> Bool {
        self.changeCount == changeCount
            && digest == Data(SHA256.hash(data: Data(clipboardValue.utf8)))
            && digest == Data(SHA256.hash(data: Data(addedValue.utf8)))
    }

    @MainActor
    func eraseIfUnchanged(addedValue: String, pasteboard: NSPasteboard = .general) -> Bool {
        guard let value = pasteboard.string(forType: .string),
              matches(changeCount: pasteboard.changeCount, clipboardValue: value, addedValue: addedValue) else { return false }
        pasteboard.clearContents()
        return true
    }
}

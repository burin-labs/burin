//
//  AuditTrailController.swift
//  burin
//
//  Thin ObservableObject around BurinCore's `ReceiptStore`. Lives in
//  BurinApp because it owns SwiftUI lifecycle: when the workspace root
//  changes, the controller tears down the existing watcher and spins
//  up a new one for the new root.
//
//  See `AuditTrailPanel.swift` for the rendering surface and
//  `BurinCore/AuditReceipts/ReceiptStore.swift` for the cross-platform
//  parser.
//

import BurinCore
import Foundation
import SwiftUI

@MainActor
final class AuditTrailController: ObservableObject {

    @Published private(set) var store: ReceiptStore?
    @Published private(set) var boundRoot: String?

    func bind(toProjectRoot path: String?) {
        if path == boundRoot { return }
        // Tear down old watcher.
        store?.stop()
        store = nil
        boundRoot = path

        guard let path = path, !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let newStore = ReceiptStore(projectRoot: url)
        newStore.start()
        self.store = newStore
    }

    deinit {
        // ReceiptStore's deinit stops the watcher on its own.
    }
}

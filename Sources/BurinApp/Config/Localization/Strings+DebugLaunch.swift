//
//  Strings+DebugLaunch.swift
//  burin
//

import Foundation

extension L10n {
    enum DebugLaunch {
        static let title = String(localized: "Debug configuration")
        static let type = String(localized: "Type")
        static let program = String(localized: "Program")
        static let arguments = String(localized: "Arguments")
        static let stopOnEntry = String(localized: "Stop on entry")
        static let cancel = String(localized: "Cancel")
        static let startDebugging = String(localized: "Start debugging")
        static let pythonPlaceholder = String(localized: "script.py")
        static let harnPlaceholder = String(localized: "pipeline.harn")
        static let nodePlaceholder = String(localized: "index.js")
        static let argumentsPlaceholder = String(localized: "--flag value")
        static let pythonMissing = String(localized: "Could not find Python. Install python3 or set up a virtual environment.")
        static let nodeMissing = String(localized: "Could not find Node.js. Install node or use nvm.")
        static let harnDAPMissing = String(localized: "Could not find harn-dap. Install it via cargo install harn-dap.")
    }
}

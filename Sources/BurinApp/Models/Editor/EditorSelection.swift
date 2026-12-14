//
//  EditorSelection.swift
//  burin
//

import Foundation

struct EditorSelection: Equatable, Hashable {
    var location: Int
    var length: Int

    init(location: Int, length: Int = 0) {
        self.location = max(0, location)
        self.length = max(0, length)
    }

    init(range: NSRange) {
        self.init(location: range.location, length: range.length)
    }

    var range: NSRange {
        NSRange(location: location, length: length)
    }

    var isCaret: Bool {
        length == 0
    }
}

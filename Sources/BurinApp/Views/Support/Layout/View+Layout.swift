//
//  View+Layout.swift
//  burin
//
//  Shared layout helpers for repeated full-size framing patterns.
//

import SwiftUI

extension View {
    func fillFrame(alignment: Alignment = .center) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }
}

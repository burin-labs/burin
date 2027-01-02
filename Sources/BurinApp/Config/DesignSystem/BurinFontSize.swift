//
//  BurinFontSize.swift
//  burin
//
//  Zoom, and the fonts that follow it. Sizes are in DesignMetrics.swift.
//

import BurinCore
import Observation
import SwiftUI

/// `ui` is the zoom: ⌘+, ⌘- and ⌘0 change it and nothing else, and everything
/// in the app is multiplied by it. Settings can also make the text of the
/// editor or the chat larger or smaller than the rest, at any zoom.
enum BurinZoomArea: String, CaseIterable {
    case ui
    case editor
    case agentTranscript
}

/// How far the app is zoomed, for every open window. A view that sizes
/// anything with it is redrawn when it changes.
final class BurinZoom: Observable, @unchecked Sendable {
    static let shared = BurinZoom(defaults: .standard)
    /// Steps of 10%, so 80% to 160%. At 80% the smallest text is 8 points.
    static let steps = -2...6

    /// Where changes are saved. A test clears it, so that it does not zoom the
    /// tests running beside it.
    var defaults: UserDefaults?
    private let registrar = ObservationRegistrar()
    private let stored: MutexBox<Stored>

    /// The factors are worked out when the zoom changes, because views look
    /// them up for every size they draw.
    private struct Stored {
        var steps: [BurinZoomArea: Int]
        private(set) var ui: CGFloat = 1
        private(set) var editor: CGFloat = 1
        private(set) var agentTranscript: CGFloat = 1

        init(steps: [BurinZoomArea: Int]) {
            self.steps = steps
            ui = BurinZoom.factor(steps[.ui] ?? 0)
            editor = ui * BurinZoom.factor(steps[.editor] ?? 0)
            agentTranscript = ui * BurinZoom.factor(steps[.agentTranscript] ?? 0)
        }
    }

    var all: [BurinZoomArea: Int] {
        registrar.access(self, keyPath: \.all)
        return stored.withLock { $0.steps }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        stored = MutexBox(initialState: Stored(steps: Dictionary(uniqueKeysWithValues: BurinZoomArea.allCases.map {
            ($0, Self.clamp(defaults.integer(forKey: Self.key($0))))
        })))
    }

    subscript(area: BurinZoomArea) -> Int {
        get { all[area] ?? 0 }
        set {
            let step = Self.clamp(newValue)
            var steps = stored.withLock { $0.steps }
            guard steps[area] != step else { return }
            steps[area] = step
            defaults?.set(step, forKey: Self.key(area))
            registrar.withMutation(of: self, keyPath: \.all) { stored.withLock { $0 = Stored(steps: steps) } }
        }
    }

    func reset() {
        for area in BurinZoomArea.allCases { self[area] = 0 }
    }

    /// `base` at this zoom, to the nearest half point, a whole pixel on a Retina screen.
    /// For text and for everything around it: spacing, heights and icons.
    func size(_ base: CGFloat, _ area: BurinZoomArea = .ui) -> CGFloat {
        registrar.access(self, keyPath: \.all)
        let factor = stored.withLock { stored in
            switch area {
            case .ui: stored.ui
            case .editor: stored.editor
            case .agentTranscript: stored.agentTranscript
            }
        }
        return (base * factor * 2).rounded() / 2
    }

    static func factor(_ step: Int) -> CGFloat { CGFloat(10 + step) / 10 }

    /// The step that brings `base` closest to `size`.
    static func step(from base: CGFloat, to size: CGFloat) -> Int {
        clamp(Int((size / base * 10).rounded()) - 10)
    }

    private static func clamp(_ step: Int) -> Int { min(max(step, steps.lowerBound), steps.upperBound) }
    private static func key(_ area: BurinZoomArea) -> String { "burin.zoom.\(area.rawValue)" }
}

extension Font {
    static func burin(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(size: BurinZoom.shared.size(size), weight: weight, design: design)
    }
}

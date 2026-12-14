//
//  NavigationHistory.swift
//  burin
//
//  Back/forward navigation stack for editor, like a browser history.
//

import Foundation

struct NavigationLocation: Equatable {
    let filePath: String
    let line: Int?  // 1-based, nil if unknown
}

@MainActor
class NavigationHistory: ObservableObject {
    @Published private(set) var stack: [NavigationLocation] = []
    @Published private(set) var currentIndex: Int = -1

    var canGoBack: Bool { currentIndex > 0 }
    var canGoForward: Bool { currentIndex < stack.count - 1 }

    var currentLocation: NavigationLocation? {
        guard currentIndex >= 0 && currentIndex < stack.count else { return nil }
        return stack[currentIndex]
    }

    /// Push a new location (truncates forward history)
    func push(_ location: NavigationLocation) {
        // Don't push duplicates
        if let current = currentLocation, current == location { return }

        // Truncate forward history
        if currentIndex < stack.count - 1 {
            stack = Array(stack.prefix(currentIndex + 1))
        }

        stack.append(location)
        currentIndex = stack.count - 1

        // Limit stack size
        if stack.count > 100 {
            stack.removeFirst()
            currentIndex -= 1
        }
    }

    func goBack() -> NavigationLocation? {
        guard canGoBack else { return nil }
        currentIndex -= 1
        return stack[currentIndex]
    }

    func goForward() -> NavigationLocation? {
        guard canGoForward else { return nil }
        currentIndex += 1
        return stack[currentIndex]
    }

    func clear() {
        stack.removeAll()
        currentIndex = -1
    }
}

import Foundation

// A simple example Swift file for testing the editor

struct Calculator {
    func add(_ a: Int, _ b: Int) -> Int {
        return a + b
    }
    
    func multiply(_ a: Int, _ b: Int) -> Int {
        return a * b
    }
}

class Logger {
    static let shared = Logger()
    
    func log(_ message: String) {
        let timestamp = Date()
        // swiftlint:disable:next no_print
        print("[\(timestamp)]: \(message)")
    }
}

protocol Drawable {
    func draw()
}

extension String {
    var isEmpty: Bool {
        // Naive on purpose: this fixture demonstrates a simple extension.
        // swiftlint:disable:next empty_count
        return self.count == 0
    }
}

func fibonacci(_ n: Int) -> Int {
    if n <= 1 {
        return n
    }
    return fibonacci(n - 1) + fibonacci(n - 2)
}

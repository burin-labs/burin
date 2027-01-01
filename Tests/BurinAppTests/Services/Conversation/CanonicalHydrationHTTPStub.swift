import Foundation
import BurinCore
@testable import BurinApp

final class CanonicalHydrationHTTPClient: HarnAgentsHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPaths: [String] = []
    private var visibleAtBoundary = false
    private let timeline: Data
    private let boundaries: Data?
    private let beforeBoundary: (@MainActor @Sendable () async throws -> Void)?

    private let history: ChatHistoryService?

    init(timeline: Data, boundaries: Data? = nil, history: ChatHistoryService? = nil,
         beforeBoundary: (@MainActor @Sendable () async throws -> Void)? = nil) {
        self.timeline = timeline
        self.boundaries = boundaries
        self.history = history
        self.beforeBoundary = beforeBoundary
    }

    var paths: [String] {
        lock.withLock { recordedPaths }
    }

    var timelineVisibleAtBoundaryRequest: Bool {
        lock.withLock { visibleAtBoundary }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        lock.withLock { recordedPaths.append(url.path) }
        let isTimeline = url.path.hasSuffix("/timeline")
        if !isTimeline {
            try await beforeBoundary?()
            let visible = await MainActor.run { [history] in
                !(history?.conversations.first?.messages.isEmpty ?? true)
            }
            lock.withLock { visibleAtBoundary = visible }
        }
        let response = HTTPURLResponse(
            url: url, statusCode: isTimeline || boundaries != nil ? 200 : 503, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (isTimeline ? timeline : (boundaries ?? Data("boundaries unavailable".utf8)), response)
    }
}

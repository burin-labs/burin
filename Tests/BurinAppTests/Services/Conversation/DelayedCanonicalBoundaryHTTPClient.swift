import Foundation
import BurinCore

final class DelayedCanonicalBoundaryHTTPClient: HarnAgentsHTTPClient, @unchecked Sendable {
    private let underlying: HarnAgentsHTTPClient
    private let boundaryPath: String
    private let beforeBoundary: @MainActor @Sendable () async throws -> Void
    private let lock = NSLock()
    private var requestCount = 0
    private var actionFailure: Error?

    init(underlying: HarnAgentsHTTPClient, sessionID: String,
         beforeBoundary: @escaping @MainActor @Sendable () async throws -> Void) {
        self.underlying = underlying
        boundaryPath = "/v1/session-store/sessions/\(sessionID)/boundaries"
        self.beforeBoundary = beforeBoundary
    }

    var boundaryRequests: Int { lock.withLock { requestCount } }
    var failure: Error? { lock.withLock { actionFailure } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if request.url?.path == boundaryPath {
            lock.withLock { requestCount += 1 }
            do {
                try await beforeBoundary()
            } catch {
                lock.withLock { actionFailure = error }
                throw error
            }
        }
        return try await underlying.data(for: request)
    }

    func privateInputData(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await underlying.privateInputData(for: request)
    }
}

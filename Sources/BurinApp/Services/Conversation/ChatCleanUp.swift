import BurinCore
import Foundation

/// Removes a project's chats that nobody has used for a while, in the background.
///
/// It is a program of its own, and nothing else can open the store while it
/// runs. So whatever needs the store ends it first. That is safe at any moment:
/// each chat is deleted in one transaction, which the store undoes when it is
/// cut off. A clean-up that was ended, or refused because the store was in use,
/// gets another chance once the store has been left alone for a while.
@MainActor
final class ChatCleanUp {
    typealias Sweeper = @Sendable (_ projectRoot: String, _ keep: [String]) async throws -> NativeHistoryRetentionReceipt

    /// Sessions someone has opened. They stay, however old they are.
    var openedSessions: Set<String> = []
    /// How long the store must have been left alone before another try.
    var quietTime: Duration = .seconds(600)

    private let projectRoot: String
    private let sweeper: Sweeper
    private var running: Task<Void, Never>?
    private var nextTry: Task<Void, Never>?
    private var lastNeeded: ContinuousClock.Instant?
    private var isStopped = false

    init(projectRoot: String, sweeper: @escaping Sweeper) {
        self.projectRoot = projectRoot
        self.sweeper = sweeper
    }

    var isRunning: Bool { running != nil }

    /// Waits when the store was just needed: a reply may be opening it right now.
    /// `removedSome` runs when chats may be gone, and the list has to be read again.
    func start(removedSome: @escaping @MainActor () async -> Void) {
        guard running == nil else { return }
        nextTry?.cancel()
        isStopped = false
        guard restNeeded <= .zero else { return tryAgainLater(removedSome) }
        running = Task {
            defer { running = nil }
            do {
                // The chat on screen is known by now: the list was put up before this runs.
                let receipt = try await sweeper(projectRoot, openedSessions.sorted())
                if receipt.outcome == .swept { Task { await removedSome() } }
                if receipt.outcome == .blocked { tryAgainLater(removedSome) }
            } catch NativeHistoryRetentionError.binaryUnavailable {
                chatHistoryLogger.error("Old chats cannot be cleaned up: the Burin program is missing")
            } catch {
                chatHistoryLogger.error("Old chats could not be cleaned up: \(error.localizedDescription, privacy: .public)")
                // It may have been ended after some were deleted.
                Task { await removedSome() }
                tryAgainLater(removedSome)
            }
        }
    }

    /// Wait for a clean-up under way, and end it when it takes too long.
    func finish(within limit: Duration) async {
        guard let running else { return }
        let timer = Task {
            try await Task.sleep(for: limit)
            running.cancel()
        }
        await running.value
        timer.cancel()
    }

    /// The store is needed now. Returns once a clean-up under way has let go of it.
    func makeWay() async {
        lastNeeded = .now
        running?.cancel()
        await running?.value
    }

    /// Someone did something that will need the store.
    func end() {
        lastNeeded = .now
        running?.cancel()
    }

    /// The last window closed.
    func stop() {
        isStopped = true
        running?.cancel()
        nextTry?.cancel()
    }

    /// How much longer the store must be left alone.
    private var restNeeded: Duration {
        lastNeeded.map { quietTime - $0.duration(to: .now) } ?? .zero
    }

    private func tryAgainLater(_ removedSome: @escaping @MainActor () async -> Void) {
        guard !isStopped else { return }
        nextTry?.cancel()
        nextTry = Task { [weak self, quietTime] in
            var wait = max(quietTime, .milliseconds(1))
            while wait > .zero {
                try? await Task.sleep(for: wait)
                guard let self, !Task.isCancelled else { return }
                wait = self.restNeeded
            }
            self?.start(removedSome: removedSome)
        }
    }
}

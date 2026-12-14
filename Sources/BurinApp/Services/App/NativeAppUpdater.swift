import Foundation
import Combine
import Sparkle
import BurinCore

/// The IDE's in-app updater: Sparkle's standard updater and its own progress,
/// cancel, error and relaunch UI.
///
/// Packaging owns the feed URL and public key in Info.plist. A build without
/// them, such as `swift run`, has no updater and no menu item.
///
/// One instance per process: SwiftUI may construct the `App` value more than
/// once, and a second Sparkle updater for the same bundle fails to start and
/// leaves the first one running without this delegate.
@MainActor
final class NativeAppUpdater: ObservableObject {
    static let shared = NativeAppUpdater()

    @Published private(set) var canCheckForUpdates = false
    private let controller: SPUStandardUpdaterController?
    private let delegate = NativeAppUpdaterDelegate()

    var isConfigured: Bool { controller != nil }

    private init(bundle: Bundle = .main) {
        guard bundle.bundleURL.pathExtension == "app",
              bundle.object(forInfoDictionaryKey: "SUFeedURL") is String,
              bundle.object(forInfoDictionaryKey: "SUPublicEDKey") is String else {
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil
        )
        self.controller = controller
        let updater = controller.updater
        delegate.log.info(
            "updater started: automatic checks \(updater.automaticallyChecksForUpdates), "
                + "automatic install \(updater.automaticallyDownloadsUpdates), "
                + "interval \(Int(updater.updateCheckInterval))s"
        )
        controller.updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}

/// Selects the update channel and records each updater decision.
///
/// The rehearsal channel is chosen explicitly with the `BurinUpdateFeedURL`
/// default. Any feed still has
/// to carry this app's EdDSA signature (`SURequireSignedFeed`), and so does
/// every archive it names, so the override chooses among Burin-signed builds
/// and cannot install anything else.
final class NativeAppUpdaterDelegate: NSObject, SPUUpdaterDelegate, Sendable {
    static let feedOverrideKey = "BurinUpdateFeedURL"
    let log = BurinLogger(subsystem: "com.burin.code", category: "updates")

    func feedURLString(for updater: SPUUpdater) -> String? {
        guard let override = UserDefaults.standard.string(forKey: Self.feedOverrideKey),
              !override.isEmpty else { return nil }
        // Plain http only on loopback, so nobody on the network can replay an
        // old signed feed and hold the app on it.
        guard let url = URL(string: override),
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost"].contains(url.host ?? ""))
        else {
            log.warning("update feed: ignored rehearsal override that is not https or loopback")
            return nil
        }
        log.info("update feed: rehearsal override \(override)")
        return override
    }

    func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) {
        log.info("update check: scheduled in \(Int(delay))s")
    }

    func updaterWillNotScheduleUpdateCheck(_ updater: SPUUpdater) {
        log.info("update check: automatic checks are off")
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        log.info("update feed: loaded \(appcast.items.count) item(s)")
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        log.info("update decision: offer \(item.displayVersionString) (\(item.versionString))")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let reason = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? Int
        log.info("update decision: none offered, reason \(reason.map(String.init) ?? "unknown")")
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        log.info("update download: finished \(item.versionString)")
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        log.warning("update download: failed \(item.versionString): \(Self.describe(error))")
    }

    func userDidCancelDownload(_ updater: SPUUpdater) {
        log.info("update download: cancelled by user")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        log.info("update install: starting \(item.versionString)")
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        log.info("update install: \(item.versionString) is ready and installs when the app quits")
        return false
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        log.warning("update aborted: \(Self.describe(error))")
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        log.info("update cycle: finished \(error.map(Self.describe) ?? "without error")")
    }

    private static func describe(_ error: any Error) -> String {
        let error = error as NSError
        let underlying = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map {
            "; underlying \($0.domain) \($0.code) \($0.localizedDescription)"
        } ?? ""
        return "\(error.domain) \(error.code) \(error.localizedDescription)\(underlying)"
    }
}

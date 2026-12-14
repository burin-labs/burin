import XCTest
@testable import BurinApp

/// One recorded call to `LocalNotificationDelivering.deliver`. Shared by every
/// notification test so the delivery seam has a single spy rather than one per
/// file drifting apart.
typealias NotificationDelivery = LocalNotification

final class MockLocalNotificationDeliverer: LocalNotificationDelivering {
    private(set) var deliveries: [NotificationDelivery] = []
    var receipt: LocalNotificationReceipt = .delivered

    func deliver(_ notification: LocalNotification) {
        deliveries.append(notification)
    }

    func deliver(_ notification: LocalNotification, completion: @escaping @Sendable (LocalNotificationReceipt) -> Void) {
        deliver(notification)
        completion(receipt)
    }
}

pub use burin_tui_util::notification_delivery::*;

pub fn notifier() -> Notifier {
    Notifier::for_surface(NotificationSurface::Interactive, cfg!(test))
}

// Generated from spec/launch-surface-visibility.json. Do not edit.
use crate::FeatureFlags;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LaunchSurface {
    IpadCompanion,
    WorkbenchPortal,
    DebugMenu,
    MergeCaptain,
    FlagConsole,
    DashboardFixtureImporter,
}

impl LaunchSurface {
    pub const ALL: &'static [Self] = &[Self::IpadCompanion, Self::WorkbenchPortal, Self::DebugMenu, Self::MergeCaptain, Self::FlagConsole, Self::DashboardFixtureImporter];

    pub const fn flag_key(self) -> &'static str {
        match self {
            Self::IpadCompanion => "launch.ipadCompanion",
            Self::WorkbenchPortal => "launch.workbenchPortal",
            Self::DebugMenu => "launch.debugMenu",
            Self::MergeCaptain => "launch.mergeCaptain",
            Self::FlagConsole => "launch.flagConsole",
            Self::DashboardFixtureImporter => "launch.dashboardFixtureImporter",
        }
    }

    pub fn owning_command(name: &str) -> Option<Self> {
        match name {
            "/portal" => Some(Self::WorkbenchPortal),
            "/merge-captain" => Some(Self::MergeCaptain),
            "/flags" => Some(Self::FlagConsole),
            _ => None,
        }
    }

    pub fn owning_headless_command(name: &str) -> Option<Self> {
        match name {
            "merge-captain" => Some(Self::MergeCaptain),
            _ => None,
        }
    }

    pub const fn internal_only(self) -> bool {
        match self {
            Self::IpadCompanion => false,
            Self::WorkbenchPortal => false,
            Self::DebugMenu => false,
            Self::MergeCaptain => true,
            Self::FlagConsole => false,
            Self::DashboardFixtureImporter => false,
        }
    }
}

impl FeatureFlags {
    pub fn is_surface_visible(&self, surface: LaunchSurface) -> bool { self.is_enabled(surface.flag_key()) }

    pub fn is_command_visible(&self, name: &str) -> bool {
        LaunchSurface::owning_command(name).is_none_or(|surface| self.is_surface_visible(surface))
    }
}

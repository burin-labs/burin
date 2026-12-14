#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum RenderRequest {
    None,
    Coalesced,
    Immediate,
}

impl RenderRequest {
    pub(super) fn combine(self, other: Self) -> Self {
        match (self, other) {
            (Self::Immediate, _) | (_, Self::Immediate) => Self::Immediate,
            (Self::Coalesced, _) | (_, Self::Coalesced) => Self::Coalesced,
            (Self::None, Self::None) => Self::None,
        }
    }
}

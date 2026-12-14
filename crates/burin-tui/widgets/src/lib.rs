//! Reusable ratatui widgets shared across screens. The titled rounded [`panel`]
//! block is the house style; [`list_picker`] and [`overlay`] provide the generic
//! picker + modal machinery behind the app's model/sessions/transcript-search
//! pickers and dialogs (`#1374`, part of epic `#1364`). All pure ratatui — no
//! engine/state/harn dependency.

mod fuzzy;
pub mod list_picker;
pub mod overlay;
pub mod style;

pub use list_picker::{ListPicker, PickerItem, DEFAULT_VISIBLE_WINDOW};
pub use overlay::{centered_rect, content_modal_rect, modal_block, render_modal};
pub use style::{contrast_ratio, dim_style_with, relative_luminance};

use ratatui::widgets::{Block, BorderType, Borders};

/// A rounded, titled block — the house style for panels.
pub fn panel<'a>(title: &'a str) -> Block<'a> {
    Block::default()
        .title(title)
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
}

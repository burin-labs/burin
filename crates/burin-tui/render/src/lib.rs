//! ratatui drawing (`#1369`/`#1375`). The transcript/composer/status layout the
//! product draws lives in the submodules below; `burin_tui_app::view::draw`
//! composes them.

pub mod accessibility;
pub mod activity;
pub mod advisory;
pub mod approval;
pub mod composer;
pub mod config;
mod diff_preview;
pub mod glyphs;
mod gutter;
pub mod heartbeat;
pub mod hyperlink;
mod input_highlight;
pub mod linear;
pub mod markdown;
pub mod mouse_mode;
pub mod review;
pub mod spend;
pub mod status_line;
mod structural_diff;
pub mod termcaps;
pub mod text_cursor;
pub mod theme;
pub mod tool_call;
mod tool_projection;
pub mod transcript;
pub mod workspace_trust;
mod wrap;

pub use accessibility::{
    detect_screen_reader, has_screen_reader_env_signal, load_accessibility_config,
    persist_accessibility_mode, AccessibilityMode, EnvProbe,
};
pub use activity::{activity_label, format_elapsed, TurnActivity};
pub use advisory::{
    advisory_label, advisory_lines, advisory_style, parse_runtime_advisory, user_message_text,
    RuntimeAdvisory,
};
pub use approval::{
    decision_response, permission_cancelled, permission_grant_option_id, permission_grant_response,
    permission_reject_option_id, permission_response, ApprovalExecutionContext, ApprovalOption,
    ApprovalRequest, ApprovalState,
};
pub use composer::{
    ActiveMention, Composer, FileMentionChip, ImageAttachment, MentionSpan, PasteChip,
    DEFAULT_LARGE_PASTE_THRESHOLD_LINES, LARGE_PASTE_THRESHOLD_BYTES,
};
pub use config::{RenderConfig, BRAILLE_SPINNER_FRAMES, STATIC_SPINNER_GLYPH};
pub use diff_preview::{diff_preview_for_tool_input, DiffPreview};
pub use glyphs::{resolve_glyph_mode, GlyphConcept, GlyphMode, GlyphSet};
pub use heartbeat::{heartbeat_hud_spans, turn_liveness, TurnLiveness};
pub use hyperlink::{paint_osc8_on_cells, paint_text_hyperlinks, peel_osc8, TextHyperlink};
pub use linear::{linear_text, render_linear, Landmark};
pub use markdown::{markdown_to_document, markdown_to_text, MarkdownDocument};
pub use mouse_mode::{load_mouse_config, persist_mouse_mode};
pub use review::{render_review, DiffHunk, DiffLine, DiffLineKind, FileDiff, ReviewViewState};
pub use spend::{
    spend_hud_compact_spans, spend_hud_spans, spend_hud_spans_with_cache, stop_card_request,
    STOP_CARD_RAISE, STOP_CARD_REQUEST_ID, STOP_CARD_REVIEW, STOP_CARD_STOP,
};
pub use status_line::{separator as status_separator, Segment, SegmentKind, StatusLine};
pub use termcaps::{
    decode_kitty_modifiers, downsample, osc8, parse_kitty_csi_u, plain_link, process_env,
    render_link, resolve_color_profile, resolve_color_profile_from_env,
    should_enable_kitty_keyboard, should_enable_mouse, should_enable_sync_output,
    supports_hyperlinks, supports_hyperlinks_from_env, ColorProfile, Env, KittyKeyEvent,
    KittyModifiers, TerminalCapabilities, SYNC_BEGIN, SYNC_END,
};
pub use theme::{mode_accent, resolve_theme, resolve_theme_in_env, Palette, Theme};
pub use tool_call::{
    coalesced_read_row, compact_block, compact_row, is_transcript_read_only_tool, named_group_row,
    result_preview, status_glyph, verbose_block, ToolCallView, ToolResultSpoolView, ToolStatus,
};
pub use transcript::{
    render_transcript, transcript_text, visible_turns_from_env, TranscriptCache,
    DEFAULT_VISIBLE_TURNS, FOLLOW_TRANSCRIPT_TAIL,
};
pub use workspace_trust::{
    github_login_request, session_open_request, workspace_trust_request, GITHUB_LOGIN_ALLOW,
    GITHUB_LOGIN_DEFAULT_OPTION, GITHUB_LOGIN_NOT_NOW, WORKSPACE_TRUST_DECLINE,
    WORKSPACE_TRUST_DEFAULT_OPTION, WORKSPACE_TRUST_GRANT, WORKSPACE_TRUST_REQUEST_ID,
};

// Kept last so that no `pub use` follows a `#[cfg(test)]` module
// (`clippy::items_after_test_module`).
#[cfg(test)]
pub(crate) mod test_support {
    use crate::RenderConfig;

    /// The single default render context shared by crate-local tests.
    pub(crate) fn config() -> RenderConfig {
        RenderConfig::default()
    }
}

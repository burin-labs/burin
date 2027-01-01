//! Deliver a bounded run of queued terminal events before repainting (#11408).

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_input::ChordResolver;
use tokio::sync::mpsc::UnboundedReceiver;

use super::super::{apply_action, resolve_key, Action, App};
use super::AppInput;

// A single burst should not force a frame per character, but continuous input
// must yield to engine frames, controls, and background updates too.
const MAX_INPUT_BATCH: usize = 256;

pub(super) fn deliver_batch(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    resolver: &mut ChordResolver<'_>,
    first: AppInput,
    keys: &mut UnboundedReceiver<AppInput>,
    mut synchronize: impl FnMut(&mut App) -> Result<()>,
) -> Result<bool> {
    let mut repaint = false;
    // Do not pre-drain into a vector: quitting or restarting must leave the
    // following events in the receiver for the outer controller to handle.
    for input in std::iter::once(first)
        .chain(std::iter::from_fn(|| keys.try_recv().ok()))
        .take(MAX_INPUT_BATCH)
    {
        synchronize(app)?;
        if app.should_quit || app.restart_harn_requested {
            break;
        }
        let action = match input {
            AppInput::Key(key) => resolve_key(app, resolver, key),
            AppInput::Paste(text) => Action::Paste(text),
            AppInput::Scroll(delta) => Action::Scroll(delta),
            AppInput::TerminalClosed => Action::Quit,
            AppInput::Resize => {
                repaint = true;
                continue;
            }
            AppInput::Focus(focused) => {
                app.terminal_focused = focused;
                if focused {
                    app.clear_ready_indicator();
                }
                continue;
            }
        };
        if action == Action::Ignore {
            continue;
        }
        app.clear_transient_notice_on_input();
        apply_action(app, transport, action)?;
        app.show_question_answer();
        repaint = true;
        if app.should_quit || app.restart_harn_requested {
            break;
        }
    }
    Ok(repaint)
}

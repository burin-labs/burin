use burin_tui_engine::AcpClientTransport;
use burin_tui_host::session_inputs::InputKind;
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::core::app::{App, PendingCredentialTarget};

pub(super) fn record_paste(app: &mut App, text: &str) {
    if let Some(pending) = app.pending_credential_entry.as_mut() {
        if let PendingCredentialTarget::SessionInput { paste_digest, .. } = &mut pending.target {
            *paste_digest = Some(Sha256::digest(text.as_bytes()).into());
        }
    }
}

pub(super) fn submit(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    target: &PendingCredentialTarget,
    value: &str,
) -> bool {
    let PendingCredentialTarget::SessionInput {
        spec,
        replace,
        erase_clipboard,
        paste_digest,
    } = target
    else {
        return false;
    };
    let now = u64::try_from(burin_tui_util::usage_store::current_epoch_ms()).unwrap_or_default();
    match app
        .session_inputs
        .put(spec.clone(), value.to_owned(), *replace, now)
    {
        Ok(_) => {
            let clipboard_failed = *erase_clipboard
                && paste_digest.as_ref().is_some_and(|digest| {
                    *digest == <[u8; 32]>::from(Sha256::digest(value.as_bytes()))
                })
                && erase_matching_clipboard(value).is_err();
            app.composer.clear();
            app.composer_menu = None;
            app.pending_credential_entry = None;
            let mut notice = match app.sync_session_inputs(transport) {
                Ok(()) => match spec.kind {
                    InputKind::Secret => {
                        burin_tui_util::localized_format!("Added secret {}.", spec.name)
                    }
                    InputKind::Variable => burin_tui_util::localized_format!(
                        "Added variable {}. Its value is visible to the agent.",
                        spec.name
                    ),
                },
                Err(_) => burin_tui_util::localized_format!(
                    "Added {} locally. Use /secrets retry before sending a message.",
                    spec.name
                ),
            };
            if clipboard_failed {
                notice
                    .push_str(" Burin could not erase your clipboard. Clear it when you are done.");
            }
            app.set_ui_notice_sticky(Some(notice));
        }
        Err(error) => app.set_ui_notice_sticky(Some(error.to_string())),
    }
    true
}

fn erase_matching_clipboard(added: &str) -> Result<(), arboard::Error> {
    let mut clipboard = arboard::Clipboard::new()?;
    let current = match clipboard.get_text() {
        Ok(current) => Zeroizing::new(current),
        Err(arboard::Error::ContentNotAvailable) => return Ok(()),
        Err(error) => return Err(error),
    };
    if current.as_str() == added {
        clipboard.clear()?;
    }
    Ok(())
}

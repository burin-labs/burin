//! Image attachment for the prompt composer (#3219).
//!
//! Two entry points mirror the Swift app's `ImageAttachmentStrip` semantics
//! (`Sources/.../LLMPanelView+InputArea.swift`): a clipboard-image paste
//! ([`attach_clipboard_image`]) and a `/image <path>` file attach
//! ([`attach_image_file`]). Both normalize to base64 bytes held on the
//! [`Composer`](burin_tui_render::Composer) as an
//! [`ImageAttachment`](burin_tui_render::ImageAttachment); submit then ships
//! them as ACP `image` content blocks (see `actions::submit`).
//!
//! The clipboard payload arrives as raw RGBA pixels (`arboard::ImageData`); we
//! re-encode to PNG so the provider receives a real image file. File attaches
//! ship the bytes verbatim with a sniffed media type.
//!
//! A model that cannot see images never costs the person the image. It stays
//! attached, one key switches to a model that can see it, and nothing is sent
//! until then.

use std::collections::BTreeSet;
use std::path::Path;

use base64::{engine::general_purpose::STANDARD, Engine as _};
use burin_tui_engine::AcpClientTransport;
use burin_tui_host::ProviderCredentialStore;
use burin_tui_util::model_catalog::{
    resolve_from_catalog, ModelPickerAvailability, ProviderCatalog,
};
use burin_tui_util::provider_env::DurableCredentialSource;

use crate::core::app::App;

/// Soft cap on a single attached image's encoded size (8 MiB of raw bytes).
/// Larger images are rejected with a notice rather than ballooning the prompt.
const MAX_IMAGE_BYTES: usize = 8 * 1024 * 1024;

/// Read the OS clipboard, and if it holds an image, attach it to the composer
/// (re-encoded to PNG). Sets a status notice describing the outcome.
pub(in crate::core) fn attach_clipboard_image(app: &mut App, transport: &dyn AcpClientTransport) {
    match read_clipboard_png() {
        Ok(Some(png)) => attach_bytes(app, transport, "image/png", &png, "clipboard"),
        Ok(None) => {
            app.set_ui_notice_sticky(Some(
                "No image on the clipboard. Copy a screenshot, then press Ctrl+V.".to_string(),
            ));
        }
        Err(message) => app.set_ui_notice_sticky(Some(message)),
    }
}

/// Attach an image file from disk to the composer. Sets a status notice
/// describing the outcome.
pub(crate) fn attach_image_file(app: &mut App, transport: &dyn AcpClientTransport, raw_path: &str) {
    let raw_path = raw_path.trim();
    if raw_path.is_empty() {
        app.set_ui_notice_sticky(Some("Usage: /image <path-to-image-file>".to_string()));
        return;
    }
    let path = resolve_path(&app.project_root, raw_path);
    let Some(mime) = image_mime_for_path(&path) else {
        app.set_ui_notice_sticky(Some(format!(
            "Not a recognized image file: {raw_path} (expected .png/.jpg/.jpeg/.gif/.webp/.bmp)."
        )));
        return;
    };
    let bytes = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) => {
            app.set_ui_notice_sticky(Some(format!("Could not read {raw_path}: {error}")));
            return;
        }
    };
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| raw_path.to_string());
    attach_bytes(app, transport, mime, &bytes, &name);
}

/// Encode `bytes` to base64 and push an attachment, enforcing the size cap.
fn attach_bytes(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    mime: &str,
    bytes: &[u8],
    source: &str,
) {
    if bytes.is_empty() {
        app.set_ui_notice_sticky(Some(format!("Image {source} is empty; nothing attached.")));
        return;
    }
    if bytes.len() > MAX_IMAGE_BYTES {
        app.set_ui_notice_sticky(Some(format!(
            "Image {source} is too large ({}); the limit is {}.",
            burin_tui_util::format::format_bytes(bytes.len() as u64),
            burin_tui_util::format::format_bytes(MAX_IMAGE_BYTES as u64),
        )));
        return;
    }
    let data_base64 = STANDARD.encode(bytes);
    app.composer
        .attach_image(mime, data_base64, bytes.len(), source);
    let count = app.composer.images().len();
    app.clear_follow_up_suggestions();
    if images_need_another_model(app) {
        offer_image_model(app, transport);
        return;
    }
    app.set_ui_notice(Some(format!(
        "Attached image from {source} ({}). {count} attached — type a message and press Enter.",
        burin_tui_util::format::format_bytes(bytes.len() as u64),
    )));
}

/// An image is attached and the current model is known not to see images.
pub(in crate::core) fn images_need_another_model(app: &App) -> bool {
    !app.image_input_supported && !app.composer.images().is_empty()
}

/// Say that the image is kept, and which key switches to a model that sees it.
pub(in crate::core) fn offer_image_model(app: &mut App, transport: &dyn AcpClientTransport) {
    let selection = app.host_session_controls.selected_model();
    let current = match crate::view::selected_model_label(&app.project_root, &selection).name {
        name if name.trim().is_empty() => {
            burin_tui_util::localization::translate("The current model").to_string()
        }
        name => name,
    };
    app.set_ui_notice_sticky(Some(match image_model(app, transport) {
        Some((_, label)) => burin_tui_util::localized_format!(
            "{current} cannot see images. Your image is still attached. Press Ctrl+P to switch to {label}, or type /image remove.",
            current = current,
            label = label
        ),
        None => burin_tui_util::localized_format!(
            "{current} cannot see images. Your image is still attached. Choose a model that can with /model, or type /image remove.",
            current = current
        ),
    }));
}

/// Switch to the offered model. The message and its image stay in the box.
pub(in crate::core) fn switch_to_image_model(app: &mut App, transport: &dyn AcpClientTransport) {
    let Some((route, label)) = image_model(app, transport) else {
        offer_image_model(app, transport);
        return;
    };
    if let Err(error) = app.select_model(transport, &route, &label) {
        app.set_ui_notice_sticky(Some(error));
    }
}

/// The model to offer: one that sees images and whose provider the person
/// already has a key for. Their current provider comes first, then each
/// provider's default model and the catalog's presets.
fn image_model(app: &App, transport: &dyn AcpClientTransport) -> Option<(String, String)> {
    let catalog = ProviderCatalog::load_for_project(&app.project_root)?;
    let store = ProviderCredentialStore::default_durable_source();
    let durable = store
        .as_ref()
        .map(|store| store as &dyn DurableCredentialSource);
    let provider = app.host_session_controls.selected_model().provider;
    let mut entries = catalog.picker_entries(&app.project_root, durable);
    // The picker also lists retired models, which a switch would refuse.
    entries.retain(|entry| {
        entry.availability == ModelPickerAvailability::ConfiguredHosted
            && resolve_from_catalog(&catalog, &entry.served_route).is_ok()
    });
    let providers: BTreeSet<&str> = entries.iter().map(|entry| &*entry.provider_id).collect();
    let defaults: Vec<String> = providers
        .into_iter()
        .filter_map(|provider| catalog.default_model_for_provider(provider))
        .map(|model| model.harn_selector())
        .collect();
    entries.sort_by_key(|entry| {
        (
            entry.provider_id != provider,
            !defaults.contains(&entry.served_route),
            !entry.is_preset,
        )
    });
    entries
        .into_iter()
        .find(|entry| transport.selected_model_image_support(&entry.served_route) == Some(true))
        .map(|entry| {
            let label = format!("{} ({})", entry.label, entry.provider_display);
            (entry.served_route, label)
        })
}

/// Resolve a possibly-relative path against the project root.
fn resolve_path(project_root: &str, raw: &str) -> std::path::PathBuf {
    let expanded = shellexpand_tilde(raw);
    let path = Path::new(expanded.as_ref());
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        Path::new(project_root).join(path)
    }
}

/// Minimal `~` expansion (the only home shorthand worth supporting here).
fn shellexpand_tilde(raw: &str) -> std::borrow::Cow<'_, str> {
    if let Some(rest) = raw.strip_prefix("~/") {
        if let Some(home) = std::env::var_os("HOME") {
            return std::borrow::Cow::Owned(format!("{}/{rest}", home.to_string_lossy()));
        }
    }
    std::borrow::Cow::Borrowed(raw)
}

/// The image media type implied by a path's extension, or `None` when the
/// extension is not a supported image format.
fn image_mime_for_path(path: &Path) -> Option<&'static str> {
    match path
        .extension()
        .and_then(|ext| ext.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("png") => Some("image/png"),
        Some("jpg" | "jpeg") => Some("image/jpeg"),
        Some("gif") => Some("image/gif"),
        Some("webp") => Some("image/webp"),
        Some("bmp") => Some("image/bmp"),
        _ => None,
    }
}

/// Read the clipboard. Returns `Ok(Some(png_bytes))` when an image is present,
/// `Ok(None)` when the clipboard has no image, and `Err(msg)` on a real failure.
fn read_clipboard_png() -> Result<Option<Vec<u8>>, String> {
    let mut clipboard = arboard::Clipboard::new().map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not access the system clipboard: {error}",
            error = error
        )
    })?;
    match clipboard.get_image() {
        Ok(image) => Ok(Some(rgba_to_png(&image)?)),
        // No image on the clipboard is the common case (e.g. text was copied);
        // surface it as `None` so the caller can hint rather than error.
        Err(arboard::Error::ContentNotAvailable) => Ok(None),
        Err(error) => Err(burin_tui_util::localized_format!(
            "Could not read image from clipboard: {error}",
            error = error
        )),
    }
}

/// Re-encode raw RGBA8 clipboard pixels to PNG bytes.
fn rgba_to_png(image: &arboard::ImageData) -> Result<Vec<u8>, String> {
    let width = u32::try_from(image.width).map_err(|_| {
        burin_tui_util::localization::translate("clipboard image too wide").to_string()
    })?;
    let height = u32::try_from(image.height).map_err(|_| {
        burin_tui_util::localization::translate("clipboard image too tall").to_string()
    })?;
    let buffer: image::RgbaImage =
        image::ImageBuffer::from_raw(width, height, image.bytes.clone().into_owned())
            .ok_or_else(|| "clipboard image pixel buffer was malformed".to_string())?;
    let mut png = Vec::new();
    buffer
        .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not encode clipboard image as PNG: {error}",
                error = error
            )
        })?;
    Ok(png)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn image_mime_for_path_maps_known_extensions() {
        assert_eq!(image_mime_for_path(Path::new("a.png")), Some("image/png"));
        assert_eq!(image_mime_for_path(Path::new("a.JPG")), Some("image/jpeg"));
        assert_eq!(image_mime_for_path(Path::new("a.jpeg")), Some("image/jpeg"));
        assert_eq!(image_mime_for_path(Path::new("a.gif")), Some("image/gif"));
        assert_eq!(image_mime_for_path(Path::new("a.webp")), Some("image/webp"));
        assert_eq!(image_mime_for_path(Path::new("a.bmp")), Some("image/bmp"));
        assert_eq!(image_mime_for_path(Path::new("a.txt")), None);
        assert_eq!(image_mime_for_path(Path::new("noext")), None);
    }

    #[test]
    fn resolve_path_joins_relative_to_project_root() {
        let resolved = resolve_path("/proj", "shots/a.png");
        assert_eq!(resolved, Path::new("/proj/shots/a.png"));
        let absolute = resolve_path("/proj", "/tmp/a.png");
        assert_eq!(absolute, Path::new("/tmp/a.png"));
    }
}

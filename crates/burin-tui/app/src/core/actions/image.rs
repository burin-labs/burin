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
//! Vision gating mirrors the Swift `supportsVision` check: when the active
//! Harn route does not advertise image prompt support (ACP
//! `promptCapabilities.image`), attaching is a no-op with a warning so the
//! user is never silently dropped (the degrade-gracefully requirement).

use std::path::Path;

use base64::{engine::general_purpose::STANDARD, Engine as _};

use crate::core::app::App;

/// Soft cap on a single attached image's encoded size (8 MiB of raw bytes).
/// Larger images are rejected with a notice rather than ballooning the prompt.
const MAX_IMAGE_BYTES: usize = 8 * 1024 * 1024;

/// Read the OS clipboard, and if it holds an image, attach it to the composer
/// (re-encoded to PNG). Sets a status notice describing the outcome. A no-op
/// (with a warning) when the active model lacks vision support.
pub(in crate::core) fn attach_clipboard_image(app: &mut App) {
    if warn_if_no_vision(app) {
        return;
    }
    match read_clipboard_png() {
        Ok(Some(png)) => attach_bytes(app, "image/png", &png, "clipboard"),
        Ok(None) => {
            app.set_ui_notice_sticky(Some(
                "No image on the clipboard. Copy a screenshot, then press Ctrl+V.".to_string(),
            ));
        }
        Err(message) => app.set_ui_notice_sticky(Some(message)),
    }
}

/// Attach an image file from disk to the composer. Sets a status notice
/// describing the outcome. A no-op (with a warning) when the active model lacks
/// vision support.
pub(crate) fn attach_image_file(app: &mut App, raw_path: &str) {
    let raw_path = raw_path.trim();
    if raw_path.is_empty() {
        app.set_ui_notice_sticky(Some("Usage: /image <path-to-image-file>".to_string()));
        return;
    }
    if warn_if_no_vision(app) {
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
    attach_bytes(app, mime, &bytes, &name);
}

/// Encode `bytes` to base64 and push an attachment, enforcing the size cap.
fn attach_bytes(app: &mut App, mime: &str, bytes: &[u8], source: &str) {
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
    app.set_ui_notice(Some(format!(
        "Attached image from {source} ({}). {count} attached — type a message and press Enter.",
        burin_tui_util::format::format_bytes(bytes.len() as u64),
    )));
}

/// True (and sets a warning notice) when the active model lacks vision support,
/// so callers can early-return. When the runtime never advertised prompt
/// capabilities we *allow* the attach (treat unknown as capable) and let Harn
/// degrade if needed — the warning is reserved for a confirmed no-vision route.
fn warn_if_no_vision(app: &mut App) -> bool {
    if app.image_input_supported {
        return false;
    }
    app.set_ui_notice_sticky(Some(
        "The active model does not support image input. Switch to a vision-capable model \
         (e.g. a Claude Sonnet or GPT-4o class model) before attaching images."
            .to_string(),
    ));
    true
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

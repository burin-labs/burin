//! Generate the selector projection through the product's owning resolver.

use std::path::PathBuf;

use anyhow::{bail, Context, Result};
use burin_tui_util::model_catalog::{render_selector_routes, ProviderCatalog};

fn main() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    let catalog = args.next().map(PathBuf::from);
    let output = args.next().map(PathBuf::from);
    let (Some(catalog), Some(output), None) = (catalog, output, args.next()) else {
        bail!("usage: generate-selector-routes <provider-catalog.json> <output.json>");
    };
    let catalog = ProviderCatalog::try_load(&catalog)
        .map_err(|error| anyhow::anyhow!("could not load provider catalog: {error:?}"))?;
    let rendered = render_selector_routes(&catalog);
    burin_tui_durable_file::Replace::new(&output)
        .user_file()
        .bytes(rendered.as_bytes())
        .context("could not write selector routes")?;
    Ok(())
}

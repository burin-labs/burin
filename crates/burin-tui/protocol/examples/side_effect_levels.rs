//! Export the existing generated vocabulary without linking the Harn runtime.

use burin_tui_protocol::HarnSideEffectLevel;
use serde_json::json;

fn main() {
    let levels = HarnSideEffectLevel::ALL;
    let mutation_floor = levels
        .iter()
        .position(|level| matches!(level, HarnSideEffectLevel::WorkspaceWrite))
        .expect("the protocol ladder must include workspace writes");
    let network_floor = levels
        .iter()
        .position(|level| matches!(level, HarnSideEffectLevel::Network))
        .expect("the protocol ladder must include child-process network authority");
    let rows = levels
        .iter()
        .enumerate()
        .map(|(rank, level)| {
            json!({
                "wire": level.as_str(),
                "rank": rank,
                "mutating": rank >= mutation_floor,
                "child_network": rank >= network_floor,
            })
        })
        .collect::<Vec<_>>();
    println!(
        "{}",
        json!({
            "schema": "burin.side_effect_ladder.v1",
            "undeclared": HarnSideEffectLevel::None.as_str(),
            "levels": rows,
        })
    );
}

use serde_json::{json, Value};

/// Build one optimistic mutation against Harn's canonical plan document. The
/// mutation body stays a JSON projection here so the protocol crate remains
/// harn-free; typed document values live at the engine boundary.
pub fn plan_document_mutation_params(
    session_id: &str,
    document_id: &str,
    expected_revision_id: &str,
    mutation: Value,
) -> Value {
    json!({
        "sessionId": session_id,
        "documentId": document_id,
        "expectedRevisionId": expected_revision_id,
        "mutation": mutation,
    })
}

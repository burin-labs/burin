export const ARTIFACT_SCHEMA_VERSION = "harn.artifacts.v1"
export const ARTIFACT_MANIFEST_KIND = "artifact_manifest"
export const ARTIFACT_MANIFEST_MIME_TYPE = "application/vnd.harn.artifact-manifest+json"
export const DOCUMENT_ARTIFACT_CONTRACT_PACKAGE = "@burin/documents"
export const DOCUMENT_ARTIFACT_CONTRACT_VERSION = "0.1.6"
export const DOCUMENT_ARTIFACT_MANIFEST_RELATIVE_PATH = "artifacts/manifest.json"

export const DOCUMENT_ARTIFACT_MANIFEST_KEYS = [
  "schema_version",
  "kind",
  "title",
  "artifact_count",
  "total_size_bytes",
  "artifacts",
  "metadata",
]

export const DOCUMENT_FILE_ARTIFACT_KEYS = [
  "name",
  "relative_path",
  "uri",
  "mime_type",
  "size_bytes",
  "sha256",
]

export function hasExactKeys(value: unknown, expected: string[]): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return false
  }
  return JSON.stringify(Object.keys(value).sort()) === JSON.stringify([...expected].sort())
}

export interface HarnVersion {
  tag: string
  bare: string
  parts: readonly [major: number, minor: number, patch: number]
}

/**
 * The one grammar for a Harn version: SemVer 2.0 with an optional `v`.
 *
 * A release tag (`v0.10.141`) and a commit pin's pre-release (`v0.10.141-dev`)
 * are both this shape. The body is POSIX ERE so the shell and Harn owners can
 * restate it byte for byte; `scripts/tests/test-harn-version-grammar.ts` holds
 * them to that, and refuses a hand-rolled version regex anywhere else.
 */
export const HARN_VERSION_ERE_BODY =
  "v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)" +
  "(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?" +
  "(\\+[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?"

export const HARN_VERSION_ERE = `^${HARN_VERSION_ERE_BODY}$`

const HARN_VERSION_RE = new RegExp(HARN_VERSION_ERE)

export function parseHarnVersion(value: string, requireTag = false): HarnVersion | null {
  const trimmed = value.trim()
  if (!HARN_VERSION_RE.test(trimmed) || (requireTag && !trimmed.startsWith("v"))) {
    return null
  }
  const bare = trimmed.replace(/^v/, "")
  const [major, minor, patch] = bare.split(/[-+]/, 1)[0].split(".").map(Number)
  return {
    tag: `v${bare}`,
    bare,
    parts: [major, minor, patch],
  }
}

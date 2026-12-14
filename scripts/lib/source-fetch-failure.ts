// The contract between a script that could not download a pinned source
// artifact and the check harness that has to report what happened.
//
// It lives in its own module, with no imports, because both ends need it and
// neither should pull in the other. `scripts/ci-check-verdict.ts` is read in a
// bare checkout with no installed packages, which one of its tests asserts, so
// it cannot reach for the fetch helper; and the fetch helper has no business
// importing the CI verdict reader.

/** The first token of the one line a failed source fetch prints. */
export const SOURCE_FETCH_FAILURE_MARKER = "BURIN_SOURCE_FETCH_FAILURE"

/** The schema that line declares, so a reader can refuse an unknown shape. */
export const SOURCE_FETCH_FAILURE_SCHEMA = "burin-source-fetch-failure/v1"

/**
 * The exit code a script uses when the source artifact never arrived.
 *
 * Distinct from 1, which every one of these scripts already uses to mean the
 * generated file disagrees with its source.
 */
export const SOURCE_FETCH_EXIT_CODE = 75

/** The fields one failed download reports, in the order the record prints them. */
export type SourceFetchFailureRecord = {
  url: string
  error: string
  attempts: string
  diagnostic: string
}

/** Render one record. The only writer of this line. */
export function formatSourceFetchFailure(record: SourceFetchFailureRecord): string {
  return [
    SOURCE_FETCH_FAILURE_MARKER,
    `schema=${SOURCE_FETCH_FAILURE_SCHEMA}`,
    `url=${record.url}`,
    `error=${record.error}`,
    `attempts=${record.attempts}`,
    `diagnostic=${JSON.stringify(record.diagnostic || "none")}`,
  ].join(" ")
}

/**
 * Read one record back, or undefined for anything that is not exactly one.
 *
 * STRICT ON PURPOSE, AND NOT THE TRUSTED SIGNAL. A reader that accepted the
 * marker anywhere in any line turned a failing test whose output merely
 * mentioned it into an infrastructure verdict, which is a real code failure
 * reported as a download that never happened. The line must therefore BEGIN
 * with the marker, declare this exact schema, and carry every field.
 *
 * Even so, a child's output is the child's to write. What a caller may trust
 * is the producer's exit status, which only the guard in this repository
 * sets; this record supplies the URL and the attempt count for the report
 * once that status has already answered the question.
 */
export function parseSourceFetchFailure(line: string): SourceFetchFailureRecord | undefined {
  const trimmed = line.trim()
  if (!trimmed.startsWith(`${SOURCE_FETCH_FAILURE_MARKER} `)) {
    return undefined
  }
  const body = trimmed.slice(SOURCE_FETCH_FAILURE_MARKER.length + 1)
  const schema = /^schema=(\S+) /.exec(body)
  if (schema === null || schema[1] !== SOURCE_FETCH_FAILURE_SCHEMA) {
    return undefined
  }
  const fields = /^schema=\S+ url=(\S+) error=(.+) attempts=(\S+) diagnostic=(".*")$/.exec(body)
  if (fields === null) {
    return undefined
  }
  let diagnostic: unknown
  try {
    diagnostic = JSON.parse(fields[4])
  } catch {
    return undefined
  }
  if (typeof diagnostic !== "string") {
    return undefined
  }
  return { url: fields[1], error: fields[2], attempts: fields[3], diagnostic }
}

// Shared helpers for scripts that read GitHub through `gh` and parse its JSON.
//
// Scripts differ in what one call needs (a token, stdin, where stderr goes, a
// larger capture, a timeout), not in how `gh` is run, so those are options here
// rather than a local wrapper per script. A read that should survive a
// transient 5xx calls `ghWithTransientRetry` from transient-read-retry.ts.

import {execFileSync, type ExecFileSyncOptionsWithStringEncoding} from "node:child_process"
import process from "node:process"

export interface GhOptions {
  /** Text written to gh's stdin. */
  input?: string
  /** A value written to gh's stdin as JSON. */
  json?: unknown
  /** GH_TOKEN for this call only. */
  token?: string
  /**
   * Where gh's stderr goes. Unset keeps execFileSync's default: captured on a
   * thrown error and also echoed to this process's stderr.
   */
  stderr?: "inherit" | "pipe"
  maxBuffer?: number
  timeoutMs?: number
  /** Throw `gh <subcommand> failed: <stderr>` instead of execFileSync's error. */
  briefFailure?: boolean
}

/** Run `gh` and return its stdout. */
export function gh(args: readonly string[], options: GhOptions = {}): string {
  const env = options.token === undefined ? process.env : {...process.env, GH_TOKEN: options.token}
  const input = options.json === undefined ? options.input : JSON.stringify(options.json)
  // Only set what the caller asked for: an explicit undefined would replace
  // child_process defaults such as the 1 MiB maxBuffer.
  const exec: ExecFileSyncOptionsWithStringEncoding = {encoding: "utf8"}
  if (input !== undefined) exec.input = input
  if (options.token !== undefined) exec.env = env
  if (options.maxBuffer !== undefined) exec.maxBuffer = options.maxBuffer
  if (options.timeoutMs !== undefined) exec.timeout = options.timeoutMs
  if (options.stderr !== undefined) exec.stdio = [input === undefined ? "ignore" : "pipe", "pipe", options.stderr]
  try {
    return execFileSync("gh", args, exec)
  } catch (error) {
    if (!options.briefFailure) throw error
    throw new Error(`gh ${args[0]} failed: ${(error as {stderr?: unknown}).stderr || error}`)
  }
}

/** Run `gh` and parse its stdout as JSON. */
export function ghJson<T>(args: readonly string[], options: GhOptions = {}): T {
  return JSON.parse(gh(args, options)) as T
}

/** A non-null, non-array object. */
export function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

/** The value as a record, or an Error carrying `message`. */
export function expectRecord(value: unknown, message: string): Record<string, unknown> {
  if (!isRecord(value)) throw new Error(message)
  return value
}

// When a read of GitHub is worth asking again, and how long to wait.
//
// ONE POLICY, TWO TRANSPORTS. The verdict scripts read GitHub two ways: some
// call `fetch` and see an HTTP status, others shell out to `gh` and see an
// exit code with the status buried in the message. The classification differs
// because the evidence differs; the SCHEDULE must not, or "a few attempts over
// about a minute" becomes two different numbers that drift apart and nobody
// can say what either gate actually waits.
//
// The distinction that matters is not "did it fail" but "is asking again a
// different question". A 5xx is the upstream failing and asking again is a new
// question. A 4xx is the interface answering: 404 says the pull request is not
// there and 403 is the rate limit, which retrying makes measurably worse. A
// transport reset is worth a fresh read too. Malformed bodies, cancellation,
// certificate errors and unclassified failures still refuse immediately.

import {execFileSync} from "node:child_process"
import process from "node:process"

/** Node fetch's structured transport causes, including interrupted bodies. */
export function isTransientFetchFailure(error: unknown): boolean {
  if (!(error instanceof TypeError) || !(error.cause instanceof Error)) return false
  const code = (error.cause as Error & { code?: unknown }).code
  return typeof code === "string" && [
    "ECONNRESET", "ECONNREFUSED", "EAI_AGAIN", "ETIMEDOUT",
    "UND_ERR_SOCKET", "UND_ERR_CONNECT_TIMEOUT", "UND_ERR_HEADERS_TIMEOUT", "UND_ERR_BODY_TIMEOUT",
  ].includes(code)
}

/** The first pause; it doubles from here. */
export const TRANSIENT_FIRST_BACKOFF_MS = 2_000

/** The longest pause, so a budget is spent on several reads rather than one. */
export const TRANSIENT_MAX_BACKOFF_MS = 15_000

/** How long one read may spend being retried before it is refused. */
export const TRANSIENT_READ_WALL_MS = 60_000

/** Shared wall budget across the reads made by one evidence check. */
export const TRANSIENT_TOTAL_WALL_MS = 120_000

export interface RetryClock {
  now: () => number
  sleep: (ms: number, signal?: AbortSignal) => Promise<void>
}

export const REAL_CLOCK: RetryClock = {
  now: () => performance.now(),
  sleep: (ms, signal) => new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason ?? new DOMException("The operation was aborted", "AbortError"))
      return
    }
    const timer = setTimeout(done, ms)
    function done(): void {
      signal?.removeEventListener("abort", abort)
      resolve()
    }
    function abort(): void {
      clearTimeout(timer)
      signal?.removeEventListener("abort", abort)
      reject(signal?.reason ?? new DOMException("The operation was aborted", "AbortError"))
    }
    signal?.addEventListener("abort", abort, { once: true })
  })
}

/** The bound remains effective even if a clock moves backward or freezes. */
export function monotonicClock(clock: RetryClock): RetryClock {
  let last: number | null = null
  let floor = Number.NEGATIVE_INFINITY
  const now = () => {
    const raw = clock.now()
    const reading = Math.max(raw, floor, last ?? raw)
    last = reading
    return reading
  }
  return {
    now,
    sleep: async (ms, signal) => {
      const started = now()
      await clock.sleep(ms, signal)
      floor = Math.max(floor, started + ms)
    }
  }
}

/** Retry only measured transient read failures, with per-read and shared bounds. */
export function withTransientRetry<T>(
  read: (pathname: string, signal?: AbortSignal) => Promise<T>,
  clock: RetryClock = REAL_CLOCK,
  readWallMs: number = TRANSIENT_READ_WALL_MS,
  totalWallMs: number = TRANSIENT_TOTAL_WALL_MS,
  retryTransient: (pathname: string, failure: { status: number | null }) => boolean = () => true,
): (pathname: string, signal?: AbortSignal) => Promise<T> {
  clock = monotonicClock(clock)
  const completed: Array<[number, number]> = []
  const active = new Map<symbol, number>()
  const spentAt = (now: number): number => {
    const intervals: Array<[number, number]> = [...completed, ...[...active.values()].map(start => [start, now] as [number, number])]
    intervals.sort((a, b) => a[0] - b[0])
    let total = 0
    let end = Number.NEGATIVE_INFINITY
    for (const [start, stop] of intervals) {
      total += Math.max(0, stop - Math.max(start, end))
      end = Math.max(end, stop)
    }
    return total
  }
  return async (pathname, signal) => {
    const startedAt = clock.now()
    const id = Symbol()
    try {
      for (let attempt = 1; ; attempt += 1) {
        if (signal?.aborted) throw signal.reason ?? new DOMException("The operation was aborted", "AbortError")
        try {
          return await read(pathname, signal)
        } catch (error) {
          const now = clock.now()
          const elapsedMs = now - startedAt
          const status = (error as { status?: unknown }).status
          const transient = isTransientFetchFailure(error) || (typeof status === "number" && status >= 500 && status < 600)
          // A caller with an authenticated alternate read can recover before
          // this endpoint consumes its retry wall. Non-transient failures are
          // never made retryable by the caller.
          if (transient && !retryTransient(pathname, { status: typeof status === "number" ? status : null })) throw error
          if (transient && !active.has(id)) active.set(id, startedAt)
          const delay = transient ? nextTransientDelayMs(attempt, elapsedMs, readWallMs) : null
          const sharedDelay = transient ? nextTransientDelayMs(attempt, spentAt(now), totalWallMs) : null
          if (delay === null || sharedDelay === null) {
            if (attempt === 1) throw error
            throw Object.assign(
              new Error(`${(error as Error).message} (refused after ${attempt} attempt(s) over ${elapsedMs}ms)`),
              { status },
            )
          }
          await clock.sleep(delay, signal)
        }
      }
    } finally {
      const start = active.get(id)
      if (start !== undefined) {
        completed.push([start, clock.now()])
        active.delete(id)
      }
    }
  }
}

/** Paginated review inventories include patches; Node's 1 MiB default truncates them. */
export const GH_RESPONSE_MAX_BYTES = 64 * 1024 * 1024

export class GhResponseLimitExceeded extends Error {
  readonly code = "ENOBUFS"

  constructor() {
    super(`GitHub response exceeded the ${GH_RESPONSE_MAX_BYTES}-byte capture limit`)
    this.name = "GhResponseLimitExceeded"
  }
}

/**
 * How long to wait before asking again, or null when no further read fits.
 *
 * Separated from any loop so the bound is testable without a clock. The two
 * properties that matter are that the delays are non-decreasing and that this
 * eventually returns null, and neither is observable from inside a loop that
 * sleeps for real.
 *
 * The check is that the NEXT read STARTS inside the bound, not that the pause
 * fits in it, because the read itself takes time too.
 */
export function nextTransientDelayMs(
  attempt: number,
  elapsedMs: number,
  boundMs: number = TRANSIENT_READ_WALL_MS,
  // Scaled together with the bound, never separately. A bound shrunk below the
  // first backoff admits no retry at all, so a case that meant to exercise the
  // retry would silently exercise a single attempt and pass for the wrong
  // reason.
  firstBackoffMs: number = TRANSIENT_FIRST_BACKOFF_MS,
): number | null {
  const delay = Math.min(
    firstBackoffMs * 2 ** Math.max(0, attempt - 1),
    Math.max(firstBackoffMs, TRANSIENT_MAX_BACKOFF_MS * (firstBackoffMs / TRANSIENT_FIRST_BACKOFF_MS)),
  )
  if (!Number.isFinite(elapsedMs) || elapsedMs + delay >= boundMs) return null
  return delay
}

/**
 * Whether a `gh` CLI failure is the upstream failing rather than answering.
 *
 * `gh` exits non-zero for every refusal alike and puts the status in the text,
 * so the status has to be read out of the message. That is prose matching,
 * which is usually the wrong instrument, and it is used here only because the
 * CLI publishes no structured field for it. It is therefore deliberately
 * NARROW: an explicit 5xx status, or GitHub's own machine-readable
 * `"code":"not_available"` for a diff it could not materialise. Anything it
 * does not recognise is refused on the first attempt, so a new failure shape
 * behaves exactly as it does today rather than being retried on a guess.
 *
 * `not_available` is included because it is the observed failure: GitHub
 * answers the diff read with HTTP 500 and that code while the diff is still
 * being materialised, seconds after a pull request is created (#8880).
 */
export function isTransientGhFailure(text: string): boolean {
  // `HTTP 5xx` is how `gh` states a status, and `Server Error` is the title
  // GitHub returns with the diff refusal. A bare three-digit number is NOT
  // matched: pull request numbers, run ids and line numbers all look like one,
  // and retrying on a coincidence is worse than refusing on a new shape.
  return /HTTP 5\d\d\b/.test(text)
    || /\bServer Error\b/.test(text)
    || /"code"\s*:\s*"not_available"/.test(text)
}

/**
 * Whether a `git` failure is the network failing rather than the remote
 * answering. Git publishes no structured transport status, so this reads its
 * own and curl's fixed phrases, and stays as narrow as `isTransientGhFailure`:
 * a refused connection, a failed DNS lookup, a reset or truncated transfer, or
 * an explicit HTTP 5xx. A missing ref, an auth refusal, or any 4xx is the
 * remote answering and is never asked again.
 *
 * Observed: the repin rehearsal's commits-only fetch of the Harn repository
 * failed with `Failed to connect to github.com port 443 after 133287 ms`
 * (burin-code run 36940918300), and that red held every pull request that
 * skips the rehearsal until the next full run.
 */
export function isTransientGitTransportFailure(text: string): boolean {
  // Definitive refusals win over transport wording in the same diagnostic.
  // A curl number alone is not affirmative evidence of a transient fault.
  if (/\bHTTP(?:\/[\d.]+)?\s+4\d\d\b|\breturned error:\s*4\d\d\b/i.test(text)
    || /Authentication failed|Permission denied|couldn't find remote ref|Repository not found/i.test(text)
    || /SSL peer certificate|certificate verify failed|server certificate verification failed/i.test(text)) {
    return false
  }
  return /Failed to connect to \S+ port \d+/.test(text)
    || /Could not resolve host/.test(text)
    || /Connection timed out/.test(text)
    || /Connection reset by peer/.test(text)
    || /early EOF/.test(text)
    || /Recv failure: Connection was reset/.test(text)
    || /transfer closed with outstanding read data remaining/.test(text)
    || /\bHTTP(?:\/[\d.]+)?\s+5\d\d\b/.test(text)
    || /The requested URL returned error: 5\d\d\b/.test(text)
}

/**
 * How many times one git network operation is attempted. Counted rather than
 * wall-bounded: a single refused connect can take over two minutes before git
 * reports it, which would leave a one-minute wall no retry at all.
 */
export const GIT_TRANSIENT_MAX_ATTEMPTS = 3

/**
 * Run one `git` command, asking again only while the failure is a transient
 * transport fault, at most `GIT_TRANSIENT_MAX_ATTEMPTS` times. Any other
 * failure, and the last transient one, is thrown, so it fails closed.
 */
export function gitWithTransientRetry(
  args: readonly string[],
  options: {maxBuffer?: number; env?: NodeJS.ProcessEnv} = {},
): string {
  const startedAt = Date.now()
  for (let attempt = 1; ; attempt += 1) {
    try {
      return execFileSync("git", args, {
        encoding: "utf8",
        maxBuffer: options.maxBuffer,
        env: options.env ?? process.env,
        stdio: ["ignore", "pipe", "pipe"],
      })
    } catch (error) {
      const text = `${(error as Error).message ?? ""} ${String((error as {stderr?: unknown}).stderr ?? "")}`
      if (!isTransientGitTransportFailure(text)) throw error
      if (attempt >= GIT_TRANSIENT_MAX_ATTEMPTS) {
        throw new TransientReadExhausted(attempt, Date.now() - startedAt, upstreamMessage(text))
      }
      const delay = nextTransientDelayMs(attempt, 0, Number.POSITIVE_INFINITY, transientFirstBackoffMs())!
      console.error(
        `git ${args.join(" ")} hit a transient transport failure; trying again in ${delay}ms `
          + `(attempt ${attempt} of ${GIT_TRANSIENT_MAX_ATTEMPTS}).`,
      )
      sleepSync(delay)
    }
  }
}

/**
 * Fetch `url` and read its answer with `read`, asking again while the upstream
 * fails transiently: a 5xx, a transport reset, or an attempt (body included)
 * that ran past `timeoutMs`. The retry wall starts after one full attempt, so
 * a timed-out attempt still leaves room to ask again.
 */
export async function fetchWithTransientRetry<T>(
  url: string,
  read: (response: Response) => Promise<T>,
  timeoutMs: number,
): Promise<T> {
  const startedAt = Date.now()
  for (let attempt = 1; ; attempt += 1) {
    let failure: string
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(timeoutMs) })
      if (response.status < 500 || response.status > 599) return await read(response)
      failure = `${url}: HTTP ${response.status}`
    } catch (error) {
      const timedOut = error instanceof DOMException && error.name === "TimeoutError"
      if (!timedOut && !isTransientFetchFailure(error)) throw error
      failure = `${url}: ${(error as Error).message}`
    }
    const elapsedMs = Date.now() - startedAt
    const delay = nextTransientDelayMs(attempt, elapsedMs, timeoutMs + transientWallMs(), transientFirstBackoffMs())
    if (delay === null) throw new TransientReadExhausted(attempt, elapsedMs, failure)
    console.error(`${failure}; asking again in ${delay}ms (attempt ${attempt}).`)
    await new Promise(settle => setTimeout(settle, delay))
  }
}

/** The upstream's own words, trimmed to something a person can read. */
export function upstreamMessage(text: string, limit = 400): string {
  const collapsed = text.replace(/\s+/g, " ").trim()
  return collapsed.length <= limit ? collapsed : `${collapsed.slice(0, limit)}...`
}

/**
 * Raised when a read was asked again as long as its budget allowed and the
 * upstream never answered. Carries the upstream's own words, because the
 * thing a person needs is what GitHub said, not that this script gave up.
 */
export class TransientReadExhausted extends Error {
  attempts: number
  elapsedMs: number
  upstream: string
  constructor(attempts: number, elapsedMs: number, upstream: string) {
    super(`gave up after ${attempts} attempt(s) over ${Math.round(elapsedMs / 1000)}s: ${upstream}`)
    this.name = "TransientReadExhausted"
    this.attempts = attempts
    this.elapsedMs = elapsedMs
    this.upstream = upstream
  }
}

/**
 * Whether a `gh api` call changes something. A call naming any method other
 * than GET is a write. A GraphQL call is a write when its arguments name a
 * mutation or its body arrives on stdin, where this cannot read it.
 */
export function isGhWrite(args: readonly string[]): boolean {
  const at = args.indexOf("--method")
  if (at !== -1 && (args[at + 1] ?? "").toUpperCase() !== "GET") return true
  return args.includes("graphql") && (args.includes("--input") || args.some(arg => /\bmutation\b/.test(arg)))
}

/**
 * Run one `gh` call, asking again while GitHub answers with a transient 5xx.
 *
 * Only a read is ever asked again (`isGhWrite`). A write takes one attempt,
 * because its failure can follow a commit whose response was lost.
 *
 * Sleeps by blocking on purpose. The review scripts are one synchronous pass
 * and their callers are not async; an await here would mean rewriting the call
 * sites to buy nothing, since there is nothing else to do while it waits.
 */
export function ghWithTransientRetry(
  args: string[],
  input?: unknown,
  env: NodeJS.ProcessEnv = process.env,
): string {
  const startedAt = Date.now()
  for (let attempt = 1; ; attempt += 1) {
    try {
      const stdout = execFileSync("gh", args, {
        encoding: "utf8",
        maxBuffer: GH_RESPONSE_MAX_BYTES,
        env,
        input: input === undefined ? undefined : JSON.stringify(input),
        stdio: [input === undefined ? "ignore" : "pipe", "pipe", "pipe"],
      })
      return stdout
    } catch (error) {
      // Partial response text can itself mention HTTP 5xx. A local capture
      // overflow is never upstream evidence and retrying cannot repair it.
      if ((error as NodeJS.ErrnoException).code === "ENOBUFS") throw new GhResponseLimitExceeded()
      const stderrText = String((error as {stderr?: unknown}).stderr ?? "")
      // Written back out on every attempt, so the job log shows what GitHub
      // said exactly as it did when stderr was inherited.
      if (stderrText) process.stderr.write(stderrText)
      const text = `${(error as Error).message ?? ""} ${stderrText} ${String(
        (error as {stdout?: unknown}).stdout ?? "",
      )}`
      // A definitive answer is rethrown untouched on any attempt, so a 404
      // that follows a 500 still reads as a 404 rather than arriving dressed
      // as an exhausted retry. A write is never asked again: its failure can
      // follow a commit whose response was lost, and a repeat would duplicate it.
      if (!isTransientGhFailure(text) || isGhWrite(args)) throw error
      const elapsedMs = Date.now() - startedAt
      const delay = nextTransientDelayMs(attempt, elapsedMs, transientWallMs(), transientFirstBackoffMs())
      if (delay === null) {
        if (attempt === 1) throw error
        throw new TransientReadExhausted(attempt, elapsedMs, upstreamMessage(text))
      }
      console.log(
        `GitHub answered ${args.join(" ")} with a transient failure; asking again in ${delay}ms `
          + `(attempt ${attempt}).`,
      )
      sleepSync(delay)
    }
  }
}

/**
 * The retry's wall budget, overridable for tests ONLY.
 *
 * A case that proves the budget is eventually spent has to reach the end of
 * it, and at the real bound that is a minute of a unit suite sleeping. The
 * override exists so the case can measure the behaviour rather than the clock;
 * production passes nothing and gets the one number the policy owns.
 */
export function transientWallMs(): number {
  const override = Number(process.env.BURIN_TRANSIENT_READ_WALL_MS ?? "")
  return Number.isFinite(override) && override > 0 ? override : TRANSIENT_READ_WALL_MS
}

export function transientFirstBackoffMs(): number {
  const override = Number(process.env.BURIN_TRANSIENT_FIRST_BACKOFF_MS ?? "")
  return Number.isFinite(override) && override > 0 ? override : TRANSIENT_FIRST_BACKOFF_MS
}

/** Blocking sleep, so the retry does not make this whole script async. */
function sleepSync(ms: number): void {
  const until = Date.now() + ms
  while (Date.now() < until) {
    // `Atomics.wait` blocks the thread without burning it, which `while` alone
    // would do for a fifteen-second pause on a shared runner.
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, Math.max(1, until - Date.now()))
  }
}

import fs from "node:fs"

export const CONSUMER_PRODUCT_ACK = "product_written"

/** Publish the reached judgment once. A stale file cannot acknowledge this step. */
export function writeConsumerProductDecision(
  decision: Record<string, unknown>,
  file: string | undefined,
  githubOutput: string | undefined,
): void {
  if (!file) return
  fs.writeFileSync(file, `${JSON.stringify(decision)}\n`, { flag: "wx", mode: 0o600 })
  if (githubOutput) fs.appendFileSync(githubOutput, `${CONSUMER_PRODUCT_ACK}=true\n`)
}

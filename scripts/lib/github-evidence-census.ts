/** Read a bounded GitHub REST census whose object reports its full row count. */
export async function census<T>(repo: string, token: string, read: typeof fetch, path: string, field: string): Promise<T[]> {
  const rows: T[] = []
  let total: number | undefined
  // GitHub answers 502 to `filter=latest&per_page=100` on a run with a rerun
  // attempt, so a job rerun would otherwise make the evidence unreadable.
  for (let page = 1; page <= 20; page += 1) {
    const response = await read(`https://api.github.com/repos/${repo}/${path}${path.includes("?") ? "&" : "?"}per_page=50&page=${page}`, {
      headers: { accept: "application/vnd.github+json", authorization: `Bearer ${token}`, "x-github-api-version": "2022-11-28" },
    })
    if (!response.ok) throw new Error(`GitHub evidence read failed: ${response.status}`)
    const body = await response.json() as Record<string, unknown>
    const count = body?.total_count
    const batch = body?.[field]
    if (!Number.isSafeInteger(count) || (count as number) < 0 || !Array.isArray(batch) || batch.length > 50 ||
      (total !== undefined && count !== total)) throw new Error("Unreadable or changing evidence census")
    total = count as number
    rows.push(...batch as T[])
    if (rows.length > total) throw new Error("Evidence census exceeds reported total")
    const link = response.headers.get("link")
    if (link && !link.split(",").every(part => /^\s*<https:\/\/api\.github\.com\/[^>]+>;\s*rel="(?:first|last|prev|next)"\s*$/.test(part))) {
      throw new Error("Unreadable evidence pagination")
    }
    if (rows.length === total) {
      if (link?.includes('rel="next"')) throw new Error("Evidence census reports an unread next page")
      return rows
    }
    if (batch.length === 0) throw new Error("Incomplete evidence census")
  }
  throw new Error("Evidence census exceeds twenty pages")
}

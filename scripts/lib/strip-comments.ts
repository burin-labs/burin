// One owner for "remove the comments before you match against source text".
//
// Several text checks needed this and grew their own copies. Two copies of a
// tokenizer is two chances to disagree about what a string literal is, and the
// disagreement only shows up as a gate that credits or blames the wrong file.
//
// The dialect is explicit rather than inferred inside the loop because the
// wrong dialect is not a cosmetic error, it is an OVER-STRIP: running the
// C-style rules over a shell script turns the glob `scripts/*.ts` into the
// start of a block comment and silently deletes everything up to the next
// `*/`. A gate whose corpus lost text reports a false hole, which is the one
// failure direction these ratchets promise never to have.

/**
 * Which comment forms a file actually has.
 *
 * - `slash`: `//` and block comments. TypeScript, JavaScript, and Harn.
 * - `hash`: `#` to end of line. Shell and YAML. Deliberately has NO block-
 *   comment rule, because `/` followed by `*` is a glob in both languages.
 * - `slash-and-hash`: both. Only for callers that must not change behavior;
 *   it accepts the glob hazard `hash` exists to avoid, so prefer `hash`.
 * - `none`: strip nothing. JSON, and anything whose grammar is unknown.
 */
export type CommentDialect = "slash" | "hash" | "slash-and-hash" | "none"

/** The dialect for a path, by extension. Unknown extensions strip nothing. */
export function dialectForPath(filePath: string): CommentDialect {
  if (/\.(?:ts|mts|cts|js|mjs|cjs|harn)$/.test(filePath)) {
    return "slash"
  }
  if (/\.(?:sh|bash|zsh|ya?ml|toml)$/.test(filePath)) {
    return "hash"
  }
  return "none"
}

/**
 * Strip comments, string-aware so a `//` or `#` inside a string literal (a URL,
 * a glob, an anchor) is not mistaken for one. Newlines are preserved so line
 * numbers stay meaningful for callers that report positions.
 *
 * An unterminated quote makes the remainder of the file read as string, so the
 * failure mode of a mis-lexed file is that comments SURVIVE. That is the safe
 * direction for every current caller: a surviving comment can only over-credit
 * a reference, never delete a real one.
 */
export function stripComments(src: string, dialect: CommentDialect): string {
  if (dialect === "none") {
    return src
  }
  const slash = dialect === "slash" || dialect === "slash-and-hash"
  const hash = dialect === "hash" || dialect === "slash-and-hash"
  let out = ""
  let index = 0
  const length = src.length
  let quote: string | null = null
  while (index < length) {
    const char = src[index]
    const next = index + 1 < length ? src[index + 1] : ""
    if (quote) {
      out += char
      if (char === "\\") {
        if (index + 1 < length) out += src[index + 1]
        index += 2
        continue
      }
      if (char === quote) quote = null
      index++
      continue
    }
    if (char === '"' || char === "'" || char === "`") {
      quote = char
      out += char
      index++
      continue
    }
    // A top-level backslash escapes the next character: `\/` inside a regex
    // literal (`/^\//`) must not read as the `//` comment opener — that
    // deleted real code to the end of the line, the OVER-STRIP direction this
    // module promises never to have. Same rule as inside strings above; in
    // the hash dialect it also keeps `\#` from starting a comment.
    if (char === "\\") {
      out += char
      if (index + 1 < length) out += src[index + 1]
      index += 2
      continue
    }
    if (slash && char === "/" && next === "/") {
      while (index < length && src[index] !== "\n") index++
      continue
    }
    if (slash && char === "/" && next === "*") {
      index += 2
      while (index < length && !(src[index] === "*" && src[index + 1] === "/")) {
        if (src[index] === "\n") out += "\n"
        index++
      }
      index += 2
      continue
    }
    if (hash && char === "#") {
      while (index < length && src[index] !== "\n") index++
      continue
    }
    out += char
    index++
  }
  return out
}

#!/usr/bin/env node

// Resolve the `harn run` source position from Harn's generated Clap schema.
// Unknown or ambiguous input is not resolved for the host handoff; Harn owns
// validation of the original CLI arguments.
let raw = ""
process.stdin.setEncoding("utf8")
process.stdin.on("data", (chunk) => { raw += chunk })

function runCommand(command) {
  if (command.name === "harn") {
    return command.subcommands?.find((child) => child.name === "run")
  }
  return undefined
}

function sourcePath(envelope, args) {
  if (envelope?.ok !== true || !envelope.data) return null
  const command = runCommand(envelope.data)
  if (!command) return null

  const options = new Map()
  let positional
  for (const argument of command.arguments ?? []) {
    if (argument.kind === "positional") {
      if (!positional || argument.index < positional.index) positional = argument
      continue
    }
    for (const name of [
      argument.long && `--${argument.long}`,
      ...(argument.longAliases ?? []).map((long) => `--${long}`),
      argument.short && `-${argument.short}`,
      ...(argument.shortAliases ?? []).map((short) => `-${short}`),
    ].filter(Boolean)) {
      options.set(name, argument)
    }
  }
  if (!positional) return null

  const takesValue = (argument) => argument.kind === "option"
  const consumeValue = (argument, index, attached) => {
    if (!takesValue(argument)) return null
    const min = argument.minValues ?? 1
    const max = argument.maxValues ?? min
    if (min !== max || min !== 1) return null
    if (attached) return index
    return index + 1 < args.length ? index + 1 : null
  }

  for (let index = 0; index < args.length;) {
    const token = args[index]
    if (token === "--") return null
    if (!token.startsWith("-") || token === "-") return {source: token, index}

    if (token.startsWith("--")) {
      const equals = token.indexOf("=")
      const name = equals < 0 ? token : token.slice(0, equals)
      const argument = options.get(name)
      if (!argument) return null
      if (takesValue(argument)) {
        const next = consumeValue(argument, index, equals >= 0)
        if (next === null) return null
        index = next + 1
      } else {
        if (equals >= 0) return null
        index += 1
      }
      continue
    }

    // Short flags may be clustered. A value-taking short option owns the
    // remainder of its token, or the next token when no value is attached.
    const shorts = token.slice(1)
    if (!shorts) return token
    let consumedNext = false
    for (let offset = 0; offset < shorts.length; offset += 1) {
      const argument = options.get(`-${shorts[offset]}`)
      if (!argument) return null
      if (takesValue(argument)) {
        const attached = offset + 1 < shorts.length
        const next = consumeValue(argument, index, attached)
        if (next === null) return null
        consumedNext = !attached
        break
      }
    }
    index += consumedNext ? 2 : 1
  }
  return null
}

process.stdin.on("end", () => {
  try {
    const source = sourcePath(JSON.parse(raw), process.argv.slice(2))
    if (source) process.stdout.write(`${source.index}\t${source.source}\n`)
    else process.exitCode = 1
  } catch {
    process.exitCode = 1
  }
})

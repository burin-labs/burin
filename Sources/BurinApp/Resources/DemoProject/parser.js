function parseIntegers(source) {
  const numbers = []
  let token = ""

  function flush() {
    if (token.length === 0) return
    const number = Number(token)
    if (!Number.isInteger(number)) throw new Error(`Invalid integer: ${token}`)
    numbers.push(number)
    token = ""
  }

  for (const character of source) {
    if ((character >= "0" && character <= "9") || character === "-") {
      token += character
      continue
    }
    if (character === "," || character === "\n") {
      flush()
      continue
    }
    if (/\s/.test(character)) continue
    throw new Error(`Unexpected character: ${character}`)
  }

  return numbers
}

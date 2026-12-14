ObjC.import("Foundation")

const source = $.NSString.stringWithContentsOfFileEncodingError(
  "parser.js", $.NSUTF8StringEncoding, null
)
if (source.isNil()) throw new Error("Could not read parser.js")
eval(ObjC.unwrap(source))

function expectIntegers(input, expected) {
  const actual = parseIntegers(input)
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`Expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`)
  }
}

expectIntegers("1, 2, 3,", [1, 2, 3])
expectIntegers("1, 2, 3", [1, 2, 3])
"Parser tests passed"

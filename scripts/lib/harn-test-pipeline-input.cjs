const { join } = require("node:path");

let input;
try {
  input = JSON.parse(process.env.BURIN_PIPELINE_INPUT_JSON || "{}");
} catch {
  throw new Error("Harn test pipeline input must be valid JSON");
}
if (!input || typeof input !== "object" || Array.isArray(input)) {
  throw new Error("Harn test pipeline input must be an object");
}
if (!Object.hasOwn(input, "pipelines_root")) {
  input.pipelines_root = join(process.argv[2], "Sources/BurinCore/Resources/pipelines");
}
if (typeof input.pipelines_root !== "string") {
  throw new Error("Harn test pipelines_root must be a string");
}
process.stdout.write(JSON.stringify(input));

// Hand-written, unlike its neighbours. Upstream ships its types as an ambient
// `declare module 'web-tree-sitter'`, which describes the bare specifier this
// check deliberately does not use. This file gives the vendored loader the
// types of the module it is, so the relative import is typed rather than any.
/// <reference path="./web-tree-sitter.d.ts" />
export * from "web-tree-sitter"

// swift-tools-version:6.2
import PackageDescription

// MARK: - Warnings-as-errors lock-in
//
// Every first-party Swift target treats all compiler warnings as errors. This
// is the capstone of the Swift 6 / Xcode 26.5 (Swift 6.3.2, macOS 26 SDK)
// migration: after clearing ~460 actor-isolation/Sendable warnings to zero
// across BurinCore, BurinApp, and the test targets, this gate makes a
// regression a hard build failure on both the macOS and Linux CI jobs instead
// of a silent warning that rots until the next toolchain bump. `treatAllWarnings`
// is the declarative SwiftPM mechanism (SE-0443, _PackageDescription 6.2) — it
// applies only to first-party code, never to the package's dependencies, and
// avoids the "cannot be used as a versioned dependency" stigma of `unsafeFlags`.
// The C `CSQLite` system-library target carries no Swift sources, so it is the
// one target intentionally left without this setting.
let warningsAsErrors: [SwiftSetting] = [.treatAllWarnings(as: .error)]

// MARK: - Swift 6 language mode
//
// The migration is complete: the package default language mode is **v6**
// (`swiftLanguageModes: [.v6]` below), so every target — BurinCore, LSPClient,
// CanvasCore, CollaborationEngine, the 647-file BurinApp UI, and all test
// targets — is built with complete Swift 6 data-race checking. There is no
// per-target opt-in scaffolding left; a new target inherits v6 automatically.
//
// The fixes were real ownership fixes, not papered-over assertions: runtime
// services that cross executors hold their mutable state behind a `MutexBox`
// so the compiler *verifies* `Sendable`, value types gained `Sendable`
// conformances, and UI/main-thread services are `@MainActor`. See
// `docs/swift6-migration.md` for the patterns and rationale.

// MARK: - Platform-conditional declarations
//
// Burin's non-GUI stack (BurinCore, LSPClient, CanvasCore,
// CollaborationEngine, TUI, evals, Harn bridge) is
// fully cross-platform — macOS, Linux, and eventually Windows. The SwiftUI
// + AppKit IDE (BurinApp) remains macOS-only because its frontend depends
// on Apple-only UI frameworks that have no mature Linux/Windows equivalent.
// Everything else targets true feature parity; any Mac-specific capability
// is behind a protocol with per-platform backends in Sources/BurinCore/Platform/.

#if os(macOS)
let guiProducts: [Product] = [
    .executable(name: "burin", targets: ["BurinApp"])
]
let guiAppTarget: [Target] = [
    .executableTarget(
        name: "BurinApp",
        dependencies: [
            "BurinCore",
            "BurinHostCoreBindings",
            "BurinServices",
            "CanvasCore",
            "CollaborationEngine",
            "LSPClient",
            .product(name: "TOMLDecoder", package: "TOMLDecoder"),
            .product(name: "SwiftTerm", package: "SwiftTerm"),
            .product(name: "Sparkle", package: "Sparkle"),
            .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
            .product(name: "SwiftTreeSitterLayer", package: "swift-tree-sitter"),
            .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
            .product(name: "TreeSitterGo", package: "tree-sitter-go"),
            .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
            .product(name: "TreeSitterPython", package: "tree-sitter-python"),
            .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
            .product(name: "TreeSitterJava", package: "tree-sitter-java"),
            .product(name: "TreeSitterC", package: "tree-sitter-c"),
            .product(name: "TreeSitterCPP", package: "tree-sitter-cpp"),
            .product(name: "TreeSitterBash", package: "tree-sitter-bash"),
            .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
            .product(name: "TreeSitterKotlin", package: "tree-sitter-kotlin"),
            .product(name: "TreeSitterRuby", package: "tree-sitter-ruby"),
            .product(name: "TreeSitterCSharp", package: "tree-sitter-c-sharp"),
            .product(name: "TreeSitterPHP", package: "tree-sitter-php"),
            .product(name: "TreeSitterScala", package: "tree-sitter-scala"),
            .product(name: "TreeSitterZig", package: "tree-sitter-zig-spm"),
            .product(name: "TreeSitterElixir", package: "tree-sitter-elixir-spm"),
            .product(name: "TreeSitterLua", package: "tree-sitter-lua-spm"),
            .product(name: "TreeSitterHaskell", package: "tree-sitter-haskell-spm"),
            .product(name: "TreeSitterR", package: "tree-sitter-r-spm"),
            .product(name: "TreeSitterHarn", package: "tree-sitter-harn-spm"),
            .product(name: "TreeSitterJSON", package: "tree-sitter-json"),
            .product(name: "TreeSitterHTML", package: "tree-sitter-html"),
            .product(name: "TreeSitterCSS", package: "tree-sitter-css"),
            .product(name: "TreeSitterYAML", package: "tree-sitter-yaml"),
            .product(name: "TreeSitterMarkdown", package: "tree-sitter-markdown"),
            .product(name: "TreeSitterTOML", package: "tree-sitter-toml"),
            .product(name: "TreeSitterXML", package: "tree-sitter-xml"),
            .product(name: "TreeSitterSql", package: "tree-sitter-sql"),
            .product(name: "TreeSitterDockerfile", package: "tree-sitter-dockerfile"),
            .product(name: "TreeSitterProto", package: "tree-sitter-proto"),
            .product(name: "TreeSitterDart", package: "tree-sitter-dart"),
            .product(name: "TreeSitterGraphQL", package: "tree-sitter-graphql-spm"),
            .product(name: "TreeSitterHCL", package: "tree-sitter-hcl-spm"),
            .product(name: "BurinCompanionKit", package: "BurinCompanionKit")
        ],
        path: "Sources/BurinApp",
        exclude: [
            "Info.plist",
            "Burin.entitlements",
            "BurinChildProcess.entitlements",
            "Resources/AppIcon.icns"
        ],
        resources: [
            .process("Resources/Localization"),
            .copy("Resources/intent-rules.json"),

            .copy("Resources/DemoProject"),
            .copy("Resources/Fonts"),
            .copy("Resources/harn-scripts"),
            .copy("Resources/AppIcon.png"),
            // F7: bundle Mermaid locally so the diagram renderer doesn't
            // fetch JS from cdn.jsdelivr.net at runtime. LICENSE notice
            // sits alongside in mermaid.LICENSE.
            .copy("Resources/mermaid.min.js"),
            .copy("Resources/mermaid.LICENSE"),
            // #1509: bundle Vega / Vega-Lite / Vega-Embed locally so the
            // chart renderer renders Vega-Lite v5 specs without fetching JS
            // from a CDN at runtime. LICENSE notice sits in vega.LICENSE.
            .copy("Resources/vega.min.js"),
            .copy("Resources/vega-lite.min.js"),
            .copy("Resources/vega-embed.min.js"),
            .copy("Resources/vega.LICENSE"),
            .process("Assets.xcassets")
        ],
        // Opaque SwiftUI layout changes require rebuilding the producer's consumers.
        swiftSettings: warningsAsErrors + [
            .unsafeFlags(
                ["-driver-always-rebuild-dependents"],
                .when(configuration: .debug)
            )
        ]
    )
]
let guiTestTargets: [Target] = [
    .testTarget(
        name: "BurinAppTests",
        dependencies: [
            "BurinApp",
            "XCTestReceipts",
            "BurinServices",
            "AcceptanceSupport",
            "CSQLite",
            "LSPClient",
            .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
            .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
            .product(name: "ViewInspector", package: "ViewInspector")
        ],
        path: "Tests/BurinAppTests",
        swiftSettings: warningsAsErrors
    )
]
let guiPackageDependencies: [Package.Dependency] = [
    // Pinned past v1.99.0 for `minimumContrastRatio` (SwiftTerm#747), which no
    // release contains yet. Move to the first 2.x release that does.
    .package(
        url: "https://github.com/migueldeicaza/SwiftTerm.git",
        revision: "4dcf5278fde40af60c36f667d8a472a90b38b247"
    ),
    // Signed in-app updates. Packaging embeds and re-signs this exact framework.
    .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.0"),
    // Wire contract shared with the iPad companion app in apps/ipad.
    .package(path: "apps/ipad/BurinCompanionKit"),

    // Tree-sitter core + language grammars for the native editor.
    .package(url: "https://github.com/tree-sitter/swift-tree-sitter.git", from: "0.9.0"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-typescript.git", from: "0.23.0"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-go.git", from: "0.25.0"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-rust.git", from: "0.24.0"),
    // Pinned below 0.25.0: that tag's SPM manifest gates scanner.c behind a
    // RELATIVE `FileManager.fileExists(atPath: "src/scanner.c")` check, which
    // SwiftPM evaluates from the manifest process's cwd, silently dropping the
    // external scanner and failing the link. Same bug in tree-sitter-javascript.
    .package(url: "https://github.com/tree-sitter/tree-sitter-python.git", .upToNextMinor(from: "0.23.6")),
    .package(url: "https://github.com/tree-sitter/tree-sitter-javascript.git", .upToNextMinor(from: "0.23.1")),
    .package(url: "https://github.com/tree-sitter/tree-sitter-java.git", from: "0.23.5"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-c.git", from: "0.24.2"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-cpp.git", from: "0.23.4"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-bash.git", from: "0.25.1"),
    .package(url: "https://github.com/alex-pinkus/tree-sitter-swift.git", exact: "0.7.2-with-generated-files"),
    .package(url: "https://github.com/fwcd/tree-sitter-kotlin.git", from: "0.3.8"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-ruby.git", from: "0.23.1"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-c-sharp.git", from: "0.23.1"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-php.git", from: "0.24.2"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-scala.git", from: "0.25.0"),
    .package(url: "https://github.com/burin-labs/tree-sitter-zig-spm.git", from: "0.3.0"),
    .package(url: "https://github.com/burin-labs/tree-sitter-elixir-spm.git", from: "0.3.0"),
    .package(url: "https://github.com/burin-labs/tree-sitter-lua-spm.git", from: "0.3.0"),
    .package(url: "https://github.com/burin-labs/tree-sitter-haskell-spm.git", from: "0.3.0"),
    .package(url: "https://github.com/burin-labs/tree-sitter-r-spm.git", from: "0.3.0"),
    .package(url: "https://github.com/burin-labs/tree-sitter-harn-spm.git", from: "0.4.0"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-json.git", from: "0.24.8"),
    .package(url: "https://github.com/tree-sitter/tree-sitter-html.git", from: "0.23.2"),
    // Held below 0.24: later CSS and YAML manifests drop scanner.c through the
    // same relative `fileExists` check described above for Python.
    .package(url: "https://github.com/tree-sitter/tree-sitter-css.git", .upToNextMinor(from: "0.23.2")),
    .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-yaml.git", exact: "0.7.0"),
    .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-markdown.git", from: "0.5.4"),
    .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-toml.git", from: "0.7.0"),
    .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-xml.git", from: "0.7.0"),
    // The SQL grammar publishes its generated parser only on its gh-pages
    // branch; the tagged releases carry no `src/parser.c`.
    .package(url: "https://github.com/DerekStride/tree-sitter-sql.git", revision: "e038788e5d4daba82dea35676bf49a216629e141"),
    .package(url: "https://github.com/camdencheek/tree-sitter-dockerfile.git", from: "0.2.0"),
    .package(url: "https://github.com/coder3101/tree-sitter-proto.git", from: "0.6.0"),
    // Untagged upstream; this is its main branch head.
    .package(url: "https://github.com/UserNobody14/tree-sitter-dart.git", revision: "0038280b774b65c1b89ba7fec50624d8baed9fe1"),
    .package(url: "https://github.com/burin-labs/tree-sitter-graphql-spm.git", from: "0.1.0"),
    .package(url: "https://github.com/burin-labs/tree-sitter-hcl-spm.git", from: "0.1.0"),
    .package(url: "https://github.com/nalexn/ViewInspector.git", from: "0.10.5")
]
#else
let guiProducts: [Product] = []
let guiAppTarget: [Target] = []
let guiTestTargets: [Target] = []
let guiPackageDependencies: [Package.Dependency] = []
#endif

// macOS ships SQLite in the SDK and at /usr/lib. Asking SwiftPM to discover it
// through pkg-config lets an installed Homebrew keg override that system
// library, which can raise the executable's effective deployment floor above
// Burin's declared macOS 14 minimum. Linux still needs pkg-config and its
// distro package provider because SQLite is not part of the platform SDK.
#if os(macOS)
let cSQLiteTarget: Target = .systemLibrary(name: "CSQLite")
#else
let cSQLiteTarget: Target = .systemLibrary(
    name: "CSQLite",
    pkgConfig: "sqlite3",
    providers: [
        .apt(["libsqlite3-dev"])
    ]
)
#endif

// MARK: - Package

let package = Package(
    name: "burin",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    products: guiProducts + [
        .library(name: "BurinCore", targets: ["BurinCore"]),
        .executable(name: "burin-gauntlet", targets: ["BurinGauntletCLI"])
    ],
    dependencies: [
        // Cross-platform structured logging facade (SSWG-blessed). Backs the
        // Linux implementation of Sources/BurinCore/Platform/BurinLogger.swift.
        // On macOS, os.Logger is used directly and swift-log is dead weight
        // (no call sites), so there is no runtime cost.
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", .upToNextMinor(from: "1.36.0")),

        // HELD at 4.5.0: 4.5.1 was published 2026-07-16, inside the 7-day
        // dependabot cooldown in .github/dependabot.yml. Eligible 2026-07-23.
        // The hold is enforced by the Package.resolved pin — this `from:` range
        // admits 4.5.1, so `swift package update` would re-float it.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.5.0"),
        // Swift toolchain's reusable LSP models and JSON-RPC transport.
        // Pin post-0.0.10 because 219c2b2 fixes peer-exit transport deadlocks
        // and later macOS-14-compatible revisions add complete CodeAction and
        // cancellation models. Newer revisions require macOS 15; keep Burin's
        // macOS 14 floor until that is a product choice.
        .package(
            url: "https://github.com/swiftlang/swift-tools-protocols.git",
            revision: "49678017c7b83a90a27f56b05c39a19bc2d1c608"
        ),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.2"),
        // TOML parser for user/private provider overlays.
        .package(url: "https://github.com/dduan/TOMLDecoder.git", from: "0.4.5")
    ] + guiPackageDependencies,
    targets: [
        .systemLibrary(
            name: "BurinHostCoreFFI",
            path: "Sources/BurinHostCoreFFI"
        ),
        .target(
            name: "BurinHostCoreBindings",
            dependencies: ["BurinHostCoreFFI"],
            path: "Sources/BurinHostCoreBindings",
            swiftSettings: warningsAsErrors,
            linkerSettings: [.linkedLibrary("burin_host_core_ffi")]
        ),
        // Core agent library — tool executor, agent loop, Harn, scanner (no SwiftUI)
        .target(
            name: "BurinCore",
            dependencies: [
                "LSPClient",
                "CollaborationEngine",
                "CSQLite",
                "CBurinConfigFile",
                "BurinHostCoreBindings",
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Yams", package: "Yams"),
                .product(name: "TOMLDecoder", package: "TOMLDecoder"),
                .product(name: "Logging", package: "swift-log")
            ],
            path: "Sources/BurinCore",
            exclude: [
                "Platform/README.md",
                "Transcript/README.md",
                "Resources/pipeline-tests",
                // Drift golden for the generated `.burin/.gitignore`, asserted
                // by both host renderers from the repository. Nothing loads it
                // at runtime, so it is not a bundle resource.
                "Resources/burin-artifact-catalog.gitignore",
                // Cross-surface parity corpus, read from the repository by the
                // Swift and Rust permission-policy tests. Nothing loads it at
                // runtime, so it is not a bundle resource.
                "Resources/permission-policy-parity.fixture.json",
                // Declaration ledger for capability-overlay divergences from
                // Harn's generated catalog. Read from the repository by
                // scripts/generate-model-catalog.ts at generation time only.
                "Resources/provider-catalog-overrides.json",
                "Resources/selector-routes.generated.json"
            ],
            resources: [
                .copy("Resources/skills"),
                .copy("Resources/help"),
                .copy("Resources/themes"),
                .copy("Resources/contracts"),
                .copy("Resources/host-pipelines"),
                // Runtime-only package manifest. Its dependency table is
                // parity-tested against the authoritative root harn.toml.
                .copy("Resources/harn-runtime.toml"),
                // Authoritative harn.lock and its exact immutable installed
                // generation, projected after frozen install.
                .copy("Resources/harn-package-state"),
                // Copy the runtime pipeline tree as `pipelines/<subdir>/...`.
                // Dev/CI Harn pipeline tests live under Resources/pipeline-tests
                // so SwiftPM's directory copy cannot accidentally ship them in
                // BurinCore resource bundles.
                .copy("Resources/pipelines"),
                .copy("Resources/bin"),
                .copy("Resources/personas"),
                .process("Resources/doc-formats.json"),
                .process("Resources/default-skills.json"),
                .process("Resources/environment-registry.json"),
                .process("Resources/environment-tool-catalog.json"),
                .process("Resources/feature-flag-cache-policy.fixture.json"),
                .process("Resources/burin-artifact-catalog.json"),
                .process("Resources/harn-static-check-capabilities.json"),
                .process("Resources/lsp-servers.json"),
                .process("Resources/dap-servers.json"),
                .process("Resources/negative-knowledge-seeds.json"),
                .process("Resources/negative-knowledge-patterns.json"),
                .process("Resources/approval-policy-vocabulary.fixture.json"),
                .process("Resources/model-selection-config.fixture.json"),
                .process("Resources/notifications-config.fixture.json"),
                .copy("Resources/provider-catalog"),
                .process("Resources/providers.toml"),
                // Derived from Package.swift's BurinCore resources plus the
                // packaged skill set and runtime projection. Launch and CI
                // both validate the built bundle against this manifest.
                .copy("Resources/bundle-projection.json")
            ],
            swiftSettings: warningsAsErrors
        ),

        // LSP Client
        .target(
            name: "LSPClient",
            dependencies: [
                .product(name: "LanguageServerProtocol", package: "swift-tools-protocols"),
                .product(name: "LanguageServerProtocolTransport", package: "swift-tools-protocols")
            ],
            path: "Sources/LSPClient",
            swiftSettings: warningsAsErrors
        ),

        // Collaboration Engine — shared CRDT primitives + text CRDT (no UI)
        .target(
            name: "CollaborationEngine",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto")
            ],
            path: "Sources/CollaborationEngine",
            swiftSettings: warningsAsErrors
        ),

        // Canvas Core — CRDT data model, persistence, recognition, export (no UI)
        .target(
            name: "CanvasCore",
            dependencies: ["CollaborationEngine"],
            path: "Sources/CanvasCore",
            swiftSettings: warningsAsErrors
        ),
        cSQLiteTarget,
        .target(
            name: "CBurinConfigFile",
            path: "Sources/CBurinConfigFile",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "BurinGauntletCLI",
            dependencies: ["BurinCore"],
            path: "Sources/BurinGauntletCLI",
            swiftSettings: warningsAsErrors
        ),

        .target(
            name: "BurinServices",
            dependencies: ["BurinCore"],
            path: "Sources/BurinServices",
            swiftSettings: warningsAsErrors
        ),

        // Tests
        .testTarget(
            name: "BurinServicesTests",
            dependencies: ["BurinServices", "BurinCore", "XCTestReceipts"],
            path: "Tests/BurinServicesTests",
            swiftSettings: warningsAsErrors
        ),
        .testTarget(
            name: "BurinCoreTests",
            dependencies: [
                "BurinCore",
                "XCTestReceipts",
                "CollaborationEngine",
                "AcceptanceSupport",
                "CSQLite",
                .product(name: "TOMLDecoder", package: "TOMLDecoder")
            ],
            path: "Tests/BurinCoreTests",
            exclude: [
                // Fixtures are loaded by absolute path via #filePath in tests
                // (matches PipelineResolutionTests). Excluding tells SwiftPM
                // they are not Swift sources and not resources.
                "Fixtures"
            ],
            swiftSettings: warningsAsErrors
        ),
        .testTarget(
            name: "CollaborationEngineTests",
            dependencies: ["CollaborationEngine", "XCTestReceipts"],
            path: "Tests/CollaborationEngineTests",
            swiftSettings: warningsAsErrors
        ),
        .testTarget(
            name: "CanvasCoreTests",
            dependencies: ["CanvasCore", "CollaborationEngine", "XCTestReceipts"],
            path: "Tests/CanvasCoreTests",
            swiftSettings: warningsAsErrors
        ),
        .testTarget(
            name: "LSPClientTests",
            dependencies: ["LSPClient", "XCTestReceipts"],
            path: "Tests/LSPClientTests",
            swiftSettings: warningsAsErrors
        ),
        .testTarget(
            name: "EnvironmentScannerTests",
            dependencies: ["BurinCore", "XCTestReceipts"],
            path: "Tests/EnvironmentScannerTests",
            swiftSettings: warningsAsErrors
        )
    ] + [
        .target(
            name: "XCTestReceiptsBootstrap",
            path: "Tests/XCTestReceiptsBootstrap"
        ),
        .target(
            name: "XCTestReceipts",
            dependencies: ["XCTestReceiptsBootstrap"],
            path: "Tests/XCTestReceipts",
            swiftSettings: warningsAsErrors
        ),
        .target(
            name: "AcceptanceSupport",
            dependencies: ["BurinCore", "XCTestReceipts"],
            path: "Tests/AcceptanceSupport",
            swiftSettings: warningsAsErrors
        )
    ] + guiAppTarget + guiTestTargets,
    swiftLanguageModes: [.v6]
)

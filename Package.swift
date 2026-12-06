// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.
import PackageDescription
import CompilerPluginSupport

let package = Package(
    name: "Lattice",
    platforms: [.macOS(.v14), .iOS(.v15)],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "Lattice",
            targets: ["Lattice"]),
        .library(name: "LatticeServerKit", targets: ["LatticeServerKit"]),
        .library(name: "LatticeMCP", targets: ["LatticeMCP"]),
        .library(name: "LatticeMCPTransport", targets: ["LatticeMCPTransport"]),
        .executable(name: "LatticeMain", targets: ["LatticeMain"]),
        .executable(name: "lattice-mcp", targets: ["lattice-mcp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
        // Versioned so lattice tags are consumable via `from:` (SwiftPM forbids
        // unversioned deps inside version-required packages). For the two-repo
        // dev loop use an UNCOMMITTED override:
        //   swift package edit LatticeCore --path ../LatticeCore
        // (or drag the local LatticeCore package into the Xcode workspace).
        // 0.10.4 floor is required: materialized reads consume the row-cache
        // bridge APIs introduced there.
        // 1.3.0 floor was REQUIRED, not preferred: the bridge's sync-progress
        // callback gained a sync_id parameter there, and this wrapper passes
        // a 6-argument @convention(c) closure. Pairing this wrapper with an
        // older core fails to compile deep inside a consumer's build with a
        // closure-arity error that names neither package (it bit
        // engram-server within minutes of the 1.3.0 tag). The floor makes
        // SwiftPM refuse the bad pair instead.
        // 1.4.0 floor (0.14.2 wave): raised for COHERENCE, not compilation.
        // This wrapper's observer/relay fixes are one half of a fix set whose
        // other half — upload floors that can pin forever, redundant applies
        // minting audit rows, apply-loop logging that cost 11-20s per frame —
        // lives in the core. A consumer resolving 1.6.x against a 1.3.x core
        // would get a partially-fixed fleet with no error to explain why.
        // 1.4.2 floor (0.14.3 hotfix): same coherence rule. This wrapper's
        // keeper-interlock fix pairs with the core's begin_transaction
        // busy-timeout fix, vec0 reconcile idempotence, and apply-chunk ack
        // survival — a 1.6.2 wrapper on a 1.4.1 core would still livelock
        // IPC sync under the vec0 storm it claims to have fixed.
        // 2.0.0 floor: required for audit APIs, checked-transaction failures,
        // and coordinated vec0 maintenance used by this wrapper.
        // 2.0.1 also prevents local observer replay through a stale shared reader.
        // 2.0.2 releases observer captures outside registry locks.
        // 2.0.3 allocates observer tokens atomically across observer kinds.
        // 2.0.4 preserves reader lifetime and owns audit maintenance transactions.
        // 2.0.8 avoids writer admission for startup sync repair when no work is
        // eligible, and rechecks live replication slots before an atomic repair.
        // 2.1.0 supplies the checked uncached constructor used by independent
        // reference resolution, plus statement-lifetime and commit-delivery fixes.
        // 2.2.1 supplies the scalar grouped-count bridge with closed-store errors.
        // 2.2.2 contains remote-apply setup failures and preserves the active
        // delivery's applying flag across reentrant or overlapping calls.
        // 2.2.4 initializes cold vector indexes atomically so first vector reads
        // include synced rows without reopening the store.
        // 2.2.8 also requires the vector contention/readiness fixes and rejects
        // malformed sync changes before apply, acknowledgement or cursor advance.
        // 2.3.0 supplies strict schema metadata and shared scheduler context
        // ownership required by this wrapper's actor-context destructor.
        // 2.4.0 adds deferred same-handle sync and fetched-row hydration.
        // 2.4.1 preserves observed nullable NoHistory clears through sync and
        // validates their transport metadata against physical field nullability.
        // Released checked dynamic-open errors, reverse-link indexes/storage epoch 7,
        // and native NACK/decode diagnostics.
        // 3.0.0 supplies the checked local opens, storage writer protection,
        // and bounded synchronization APIs required by this wrapper.
        // 3.1.0 supplies compatible read-only legacy attachment SQL projection
        // and enforces read-only aliases across attachment and reopen.
        // 3.1.1 shares Linux notification resources and retries inactive listeners
        // on a later same-path open instead of reusing an inactive listener.
        // 4.0.0 supplies Epoch 10 scoped storage, bounded AuditLog header ring,
        // `ScopedLattice` / `evict_scope`, and binary `lattice.sync.v2` (`synchronizer_v2`).
        // 4.0.5 adds never-reused swift_lattice identity, LatticeCache::evict()
        // re-entrancy safety, RAII ctor rollback cleanup, and Linux SQLite 3.45 test parity.
        .package(url: "https://github.com/jsflax/LatticeCore.git", from: "4.0.5"),
        .package(url: "https://github.com/swiftlang/swift-syntax.git", from: "603.0.0"),
        .package(
          url: "https://github.com/apple/swift-collections.git",
          .upToNextMinor(from: "1.1.0") // or `.upToNextMajor
        ),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.76.0"),
        .package(url: "https://github.com/vapor/websocket-kit.git", from: "2.15.0"),
        // Owned SDK fork pins the cooperative transport lifetime correction.
        // 0.13.1 is 0.13.0 plus the negotiated-version and typed-request-identity change.
        .package(url: "https://github.com/jsflax/swift-sdk.git", exact: "0.13.1"),
        // Docs-time only: enables `swift package generate-documentation` over
        // the catalog at Sources/Lattice/Lattice.docc (and the docs.yml Pages
        // deploy). No target depends on it; it adds nothing to consumer builds.
        .package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.4.0"),
    ],
    targets: [
        .systemLibrary(name: "CLatticeDiagnosticsSQLite", providers: [.apt(["libsqlite3-dev"])]),
        // Implementation target only, not a library product. Diagnostic Swift
        // consumers opt into LatticeInternals SPI on the Lattice product.
        .target(name: "LatticeDebugBridge",
                dependencies: [.product(name: "LatticeSwiftCppBridge", package: "LatticeCore")],
                publicHeadersPath: "include",
                cxxSettings: [.unsafeFlags(["-std=c++20"]),
                              .unsafeFlags(["-fno-implicit-module-maps"], .when(platforms: [.macOS, .iOS]))]),
        // Test-only real SQLite fault injection; the suite must compile on Linux.
        .systemLibrary(
            name: "CLatticeTestSQLite",
            path: "Tests/CLatticeTestSQLite",
            providers: [.apt(["libsqlite3-dev"]), .brew(["sqlite3"])]),
        .target(name: "LatticeTestSupport", path: "Tests/LatticeTestSupport"),
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .macro(
            name: "LatticeMacros",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .target(
            name: "Lattice",
            dependencies: ["LatticeMacros", "LatticeDebugBridge",
                .product(name: "LatticeSwiftCppBridge", package: "LatticeCore"),
                .product(name: "LatticeSwiftModule", package: "LatticeCore"),
                .product(name: "Collections", package: "swift-collections"),
                .product(name: "WebSocketKit", package: "websocket-kit", condition: .when(platforms: [.linux])),
            ],
            swiftSettings: [.interoperabilityMode(.Cxx)],
            linkerSettings: [
                .linkedLibrary("FoundationInternationalization", .when(platforms: [.linux])),
            ]),
        .testTarget(
            name: "LatticeTests",
            dependencies: [
                "CLatticeTestSQLite",
                "LatticeTestSupport",
                "Lattice",
                "LatticeMCP",
                "LatticeServerKit",
                "WalEpochWriterChild",
                "lattice-mcp", // Required by the unskipped standalone defaults regression.
                    .product(name: "Vapor", package: "vapor")
            ],
            swiftSettings: [.interoperabilityMode(.Cxx)]
        ),
        // Child-process writer for the WAL-epoch forensics harness
        // (Tests/LatticeTests/SyncTests/WalEpochForensicsTests.swift): kill -9
        // semantics need a real separate process holding a relay-shaped handle.
        // Test-only support; not a shipped product.
        .executableTarget(
            name: "WalEpochWriterChild",
            dependencies: ["Lattice"],
            swiftSettings: [.interoperabilityMode(.Cxx)]),
        // Cross-SDK conformance runner (plan WS-C item C4a): interprets the
        // declarative corpus in latticecore/conformance/corpus against the
        // public Lattice API. Skips gracefully when the corpus checkout is
        // absent (LATTICE_CONFORMANCE_DIR overrides the default sibling path).
        .testTarget(
            name: "LatticeConformanceTests",
            dependencies: ["Lattice", "LatticeTestSupport"],
            swiftSettings: [.interoperabilityMode(.Cxx)]
        ),
        // Keep macro consumers independent of imports in the broader SDK test suite.
        .testTarget(
            name: "LatticeUnionConsumerTests",
            dependencies: ["Lattice"],
            swiftSettings: [.interoperabilityMode(.Cxx)]
        ),
        .target(
            name: "LatticeServerKit",
            dependencies: [
                "Lattice",
                "CLatticeDiagnosticsSQLite",
                .product(name: "Vapor", package: "vapor"),
            ],
            swiftSettings: [.interoperabilityMode(.Cxx)]),
        .testTarget(
            name: "LatticeServerKitTests",
            dependencies: [
                "LatticeServerKit",
                "Lattice",
                "CLatticeDiagnosticsSQLite",
                .product(name: "Vapor", package: "vapor"),
            ],
            swiftSettings: [.interoperabilityMode(.Cxx)]),
        .executableTarget(name: "LatticeMain",
                          dependencies: ["Lattice"],
                          swiftSettings: [.interoperabilityMode(.Cxx)]),
        // Generic, file-agnostic MCP query server over the dynamic Lattice API.
        // LatticeMCP owns the Lattice/C++ boundary (Cxx interop); the executable
        // shell imports the MCP SDK WITHOUT Cxx interop so the SDK's dependency
        // graph (EventSource/swift-numerics) compiles normally.
        .target(name: "LatticeMCP",
                dependencies: ["Lattice", "CLatticeDiagnosticsSQLite"],
                swiftSettings: [.interoperabilityMode(.Cxx)]),
        .target(name: "LatticeMCPTransport", dependencies: [.product(name: "MCP", package: "swift-sdk"), .product(name: "Logging", package: "swift-log")]),
        .testTarget(
            name: "LatticeMCPTransportTests",
            dependencies: [
                "LatticeMCPTransport",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .executableTarget(name: "lattice-mcp",
                          dependencies: [
                            "LatticeMCP",
                            "LatticeMCPTransport",
                            .product(name: "MCP", package: "swift-sdk"),
                          ],
                          swiftSettings: [.interoperabilityMode(.Cxx)])
    ]
)

// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HerdrKit",
    // 26: CryptoKit's ML-KEM, for the post-quantum key exchange and the key wrapper.
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "HerdrKit", targets: ["HerdrKit"]),
        .executable(name: "kelpie-push", targets: ["kelpie-push"]),
        .executable(name: "kelpie-pair", targets: ["kelpie-pair"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        // Our fork: adds mlkem768x25519-sha256 and client algorithm allow-lists.
        // Pinned to an exact commit: this code does authentication, so a moved branch must not change it.
        .package(url: "https://github.com/kfiducia/swift-nio-ssh.git", revision: "81820f4dac2264d273b761f6fd9455ff0d11b84a"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.24.0"),
    ],
    targets: [
        // ML-DSA-44 from libcrux, the code OpenSSH 10.5 uses (see Sources/CLibcrux/NOTICE).
        .target(name: "CLibcrux", exclude: ["NOTICE"]),
        .target(
            name: "HerdrKit",
            dependencies: [
                "CLibcrux",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
            ]
        ),
        // The reference push sender and test tool (macOS): see its header.
        .executableTarget(name: "kelpie-push", dependencies: ["HerdrKit"]),
        // The machine side of QR pairing (macOS): the logic, so tests can drive it without a TTY.
        // NIOSSH for the self-test's throwaway keys (the transport itself is HerdrKit's).
        .target(
            name: "KelpiePairCore",
            dependencies: ["HerdrKit", .product(name: "NIOSSH", package: "swift-nio-ssh")]
        ),
        // A thin main over KelpiePairCore: `kelpie-pair accept --id <id>` (the bootstrap key's
        // forced command) and the helper itself. JSON.md is the `--json` contract the desktop
        // app implements.
        .executableTarget(name: "kelpie-pair", dependencies: ["KelpiePairCore"], exclude: ["JSON.md"]),
        .testTarget(
            name: "HerdrKitTests",
            dependencies: ["HerdrKit"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "KelpiePairCoreTests",
            dependencies: [
                "KelpiePairCore", "HerdrKit",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ]
        ),
    ]
)

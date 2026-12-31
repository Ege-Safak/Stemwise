// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "Stemwise",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.33.1", traits: [])
    ],
    targets: [
        .target(
            name: "StemFission",
            dependencies: [.product(name: "MLX", package: "mlx-swift")]
        ),
        .testTarget(name: "StemFissionTests", dependencies: ["StemFission"]),
        .target(
            name: "StemwiseCore",
            dependencies: ["StemFission", .product(name: "MLX", package: "mlx-swift")]
        ),
        .executableTarget(name: "Stemwise", dependencies: ["StemwiseCore"], resources: [.process("Qlementine")]),
        .testTarget(name: "StemwiseCoreTests", dependencies: ["StemwiseCore"]),
        .testTarget(name: "StemwiseTests", dependencies: ["Stemwise", "StemwiseCore"]),
    ]
)

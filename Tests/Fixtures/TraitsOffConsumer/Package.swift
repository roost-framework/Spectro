// swift-tools-version: 6.1
import PackageDescription

// Builds Spectro as a library consumer does with `traits: []`: no ArgumentParser, no Noora.
// The package root cannot check this itself: without the CLI trait its `spectro` executable does not link.
// Keep Package.resolved on the root's pins (copy the root's file, then `swift package resolve`):
// versions resolved by a newer toolchain can need newer tools than the Swift 6.1 that CI runs.
let package = Package(
    name: "TraitsOffConsumer",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "Spectro", path: "../../..", traits: [])],
    targets: [
        .target(name: "TraitsOffConsumer", dependencies: [
            .product(name: "SpectroKit", package: "Spectro"),
            .product(name: "SpectroMigrations", package: "Spectro"),
        ])
    ]
)

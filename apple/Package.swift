// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Ichor",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "IchorCore", targets: ["IchorCore"]),
        .library(name: "IchorMetal", targets: ["IchorMetal"]),
        .library(name: "IchorUI", targets: ["IchorUI"]),
        .library(name: "IchorReader", targets: ["IchorReader"]),
        .library(name: "BloodletterWeb", targets: ["BloodletterWeb"]),
        .library(name: "WebKitWeb", targets: ["WebKitWeb"])
    ],
    targets: [
        .target(name: "IchorCore"),
        .target(name: "IchorMetal", resources: [.embedInCode("Ichor.metal")]),
        .target(name: "IchorUI", dependencies: ["IchorMetal"]),
        .systemLibrary(name: "CBloodletter"),
        .target(name: "IchorReader", dependencies: [
            "IchorCore", "IchorMetal", .target(name: "CBloodletter", condition: .when(platforms: [.iOS]))
        ]),
        .target(name: "BloodletterWeb", dependencies: ["IchorCore", "IchorReader", "IchorMetal"]),
        .target(name: "WebKitWeb", dependencies: ["IchorCore", "IchorReader"]),
        .testTarget(name: "IchorCoreTests", dependencies: ["IchorCore"]),
        .testTarget(name: "IchorMetalTests", dependencies: ["IchorMetal"]),
        .testTarget(name: "IchorUITests", dependencies: ["IchorUI"]),
        .testTarget(name: "IchorReaderTests", dependencies: ["IchorReader", "IchorCore", "IchorMetal", "BloodletterWeb"]),
        .testTarget(name: "BloodletterWebTests", dependencies: ["BloodletterWeb", "IchorReader", "IchorCore"]),
        .testTarget(name: "WebKitWebTests", dependencies: ["WebKitWeb", "IchorCore"])
    ]
)

// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

/// The package definition.
let package = Package(
    name: "VHDLKripkeStructures",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        // Products define the executables and libraries a package produces, and make them visible to other
        // packages.
        .library(
            name: "VHDLKripkeStructures",
            targets: ["VHDLKripkeStructures", "VHDLArrangementStructures", "VHDLKripkeStructureStorage"]
        )
    ],
    dependencies: [
        // Dependencies declare other packages that this package depends on.
        // .package(url: /* package url */, from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-docc-plugin", from: "1.3.0"),
        .package(url: "https://github.com/mipalgu/VHDLParsing", from: "2.4.1"),
        .package(url: "https://github.com/mipalgu/VHDLMachines.git", from: "5.0.0"),
        .package(url: "https://github.com/CPSLabGU/SQLiteWrapper.git", branch: "main"),
    ],
    targets: [
        // Targets are the basic building blocks of a package. A target can define a module or a test suite.
        // Targets can depend on other targets in this package, and on products in packages this package
        // depends on.
        .target(
            name: "VHDLKripkeStructures",
            dependencies: [
                .product(name: "VHDLParsing", package: "VHDLParsing"),
                .product(name: "StringHelpers", package: "VHDLParsing"),
            ]
        ),
        .target(
            name: "VHDLArrangementStructures",
            dependencies: [
                .product(name: "VHDLParsing", package: "VHDLParsing"),
                .product(name: "VHDLMachines", package: "VHDLMachines"),
                .target(name: "VHDLKripkeStructures"),
                .target(name: "VHDLKripkeStructureStorage"),
            ]
        ),
        .target(
            name: "VHDLKripkeStructureStorage",
            dependencies: [
                .target(name: "VHDLKripkeStructures"),
                .product(name: "CSQLite", package: "SQLiteWrapper"),
                .product(name: "StringHelpers", package: "VHDLParsing"),
            ],
        ),
        .testTarget(
            name: "VHDLKripkeStructuresTests",
            dependencies: [
                .target(name: "VHDLKripkeStructures"),
                .product(name: "VHDLParsing", package: "VHDLParsing"),
            ]
        ),
        .testTarget(
            name: "VHDLArrangementStructuresTests",
            dependencies: [
                .target(name: "VHDLKripkeStructures"),
                .target(name: "VHDLArrangementStructures"),
                .target(name: "VHDLKripkeStructureStorage"),
                .product(name: "VHDLParsing", package: "VHDLParsing"),
                .product(name: "VHDLMachines", package: "VHDLMachines"),
            ]
        ),
        .testTarget(
            name: "VHDLKripkeStructureStorageTests",
            dependencies: [
                .target(name: "VHDLKripkeStructures"),
                .target(name: "VHDLKripkeStructureStorage"),
                .product(name: "VHDLParsing", package: "VHDLParsing"),
                .product(name: "VHDLMachines", package: "VHDLMachines"),
            ]
        ),
    ]
)

// swift-tools-version:5.8
import PackageDescription

let package = Package(
    name: "oekfbbackend",
    platforms: [
       .macOS(.v13)
    ],
    dependencies: [
        // Existing dependencies...
        .package(url: "https://github.com/vapor/vapor.git", from: "4.94.1"),
        .package(url: "https://github.com/vapor/fluent.git", from: "4.8.0"),
        .package(url: "https://github.com/vapor/fluent-mongo-driver.git", from: "1.0.0"),
        .package(url: "https://github.com/vapor/leaf.git", from: "4.2.4"),
        .package(url: "https://github.com/Mikroservices/Smtp.git", from: "3.0.0"),
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.6.0"),
        .package(url: "https://github.com/swiftpackages/DotEnv.git", from: "3.0.0"),
        .package(url: "https://github.com/vapor/jwt-kit.git", from: "4.13.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "2.6.0"),
        // Add Queues MongoDB Driver
        .package(url: "https://github.com/vapor-community/queues-mongo-driver.git", from: "1.0.0"),
    ],
    targets: [
        .systemLibrary(name: "CZlib", pkgConfig: "zlib", providers: [.apt(["zlib1g-dev"]), .brew(["zlib"])]),
        .executableTarget(
            name: "App",
            dependencies: [
                "CZlib",
                .product(name: "Fluent", package: "fluent"),
                .product(name: "FluentMongoDriver", package: "fluent-mongo-driver"),
                .product(name: "Leaf", package: "leaf"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "JWTKit", package: "jwt-kit"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Smtp", package: "Smtp"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
                .product(name: "DotEnv", package: "DotEnv"),
                // Add Queues MongoDB Driver product
                .product(name: "QueuesMongoDriver", package: "queues-mongo-driver"),
            ],
            resources: [.copy("Resources/jersey-kit-layout.png"), .copy("Resources/Portrait"), .copy("Resources/Reel"), .copy("Resources/Tickets")]
        ),
        .testTarget(
            name: "AppTests",
            dependencies: [
                .target(name: "App"),
                .product(name: "XCTVapor", package: "vapor")
            ],
            resources: [.copy("Fixtures")]
        )
    ]
)

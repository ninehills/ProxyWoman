// swift-tools-version: 6.2
import PackageDescription

let nio: [Target.Dependency] = [
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOHTTP1", package: "swift-nio"),
]
let nioFull: [Target.Dependency] = nio + [
    .product(name: "NIOHTTP2", package: "swift-nio-http2"),
    .product(name: "NIOHPACK", package: "swift-nio-http2"),
    .product(name: "NIOSSL", package: "swift-nio-ssl"),
    .product(name: "NIOTLS", package: "swift-nio"),
]
let crypto: [Target.Dependency] = [
    .product(name: "X509", package: "swift-certificates"),
    .product(name: "Crypto", package: "swift-crypto"),
    .product(name: "SwiftASN1", package: "swift-asn1"),
]

let package = Package(
    name: "ProxyWoman", defaultLocalization: "zh-Hans", platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ProxyWoman", targets: ["ProxyWoman"]),
        .executable(name: "proxywoman-mcp", targets: ["ProxyWomanMCPHelper"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-http2.git", exact: "1.46.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.30.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.10.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-atomics.git", from: "1.2.0"),
    ],
    targets: [
        .target(name: "CWebSocketZlib", path: "Packages/CWebSocketZlib", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("z")]),
        .target(name: "CBodyCodec", path: "Packages/CBodyCodec", publicHeadersPath: "include", linkerSettings: [.linkedLibrary("z")]),
        .target(name: "Localization", path: "Packages/Localization/Sources/Localization", resources: [.process("Resources")]),
        .target(name: "MCPWire", path: "Packages/MCPWire/Sources/MCPWire"),
        .executableTarget(name: "ProxyWomanMCPHelper", dependencies: ["MCPWire"], path: "Packages/MCPHelper/Sources/ProxyWomanMCPHelper"),
        .target(
            name: "ProxyWomanCore",
            dependencies: ["CWebSocketZlib", "CBodyCodec", "Localization", "MCPWire", .product(name: "Atomics", package: "swift-atomics")] + crypto + nioFull,
            path: "Sources/ProxyWomanCore"),
        .executableTarget(name: "ProxyWoman", dependencies: ["ProxyWomanCore"], path: "App", exclude: ["Resources"]),
        .testTarget(
            name: "LocalizationTests",
            dependencies: ["Localization", "ProxyWomanCore"], path: "Packages/Localization/Tests/LocalizationTests", resources: [.copy("Fixtures")]),
        .testTarget(
            name: "FlowStoreTests",
            dependencies: ["ProxyWomanCore"], path: "Packages/FlowStore/Tests/FlowStoreTests"),
        .testTarget(
            name: "RulesEngineTests",
            dependencies: ["ProxyWomanCore"], path: "Packages/RulesEngine/Tests/RulesEngineTests"),
        .testTarget(
            name: "AppCoreTests",
            dependencies: ["ProxyWomanCore", "Localization", "MCPWire"], path: "Packages/AppCore/Tests/AppCoreTests"),
        .testTarget(
            name: "ViewersTests",
            dependencies: ["ProxyWomanCore", "Localization"], path: "Packages/Viewers/Tests/ViewersTests"),
        .testTarget(
            name: "SystemProxyTests",
            dependencies: ["ProxyWomanCore"], path: "Packages/SystemProxy/Tests/SystemProxyTests"),
        .testTarget(
            name: "MCPWireTests",
            dependencies: ["MCPWire"], path: "Packages/MCPWire/Tests/MCPWireTests"),
        .testTarget(
            name: "MCPKitTests",
            dependencies: ["ProxyWomanCore", "MCPWire"], path: "Packages/MCPKit/Tests/MCPKitTests"),
        .testTarget(
            name: "CertKitTests",
            dependencies: ["ProxyWomanCore", .product(name: "X509", package: "swift-certificates"), .product(name: "Crypto", package: "swift-crypto")], path: "Packages/CertKit/Tests/CertKitTests"),
        .testTarget(
            name: "ProxyCoreTests",
            dependencies: ["CWebSocketZlib", "Localization", "ProxyWomanCore", .product(name: "NIOEmbedded", package: "swift-nio")] + nioFull, path: "Packages/ProxyCore/Tests/ProxyCoreTests"),
        .testTarget(
            name: "ProxyWomanAppTests",
            dependencies: ["ProxyWomanCore", "Localization", "MCPWire"] + nio, path: "AppTests"),
    ],
    swiftLanguageModes: [.v6]
)

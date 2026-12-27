// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-3.0-only
import PackageDescription

let package = Package(
    name: "xdremux-texture-adapter",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "xdremux-texture-adapter", targets: ["XDRemuxTextureAdapter"]),
    ],
    targets: [
        .target(
            name: "XDTextureNative",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-fobjc-arc", "-fno-objc-msgsend-selector-stubs"]),
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Metal"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .executableTarget(
            name: "XDRemuxTextureAdapter",
            dependencies: ["XDTextureNative"],
            linkerSettings: [
                .linkedFramework("Foundation"),
            ]
        ),
        .testTarget(
            name: "XDTextureNativeTests",
            dependencies: ["XDTextureNative"],
            cSettings: [
                .headerSearchPath("../../Sources/XDTextureNative"),
                .unsafeFlags(["-fobjc-arc", "-fno-objc-msgsend-selector-stubs"]),
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
            ]
        ),
    ]
)

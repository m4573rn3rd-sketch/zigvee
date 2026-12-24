// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ZigveeApp",
    products: [
        .executable(name: "ZigveeApp", targets: ["ZigveeApp"])
    ],
    targets: [
        .systemLibrary(
            name: "CGTKWebKit",
            path: "Sources/CGTKWebKit",
            pkgConfig: "webkit2gtk-4.1",
            providers: [
                .apt(["libgtk-3-dev", "libwebkit2gtk-4.1-dev"])
            ]
        ),
        .executableTarget(
            name: "ZigveeApp",
            dependencies: ["CGTKWebKit"],
            path: "Sources/ZigveeApp"
        )
    ]
)

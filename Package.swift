// swift-tools-version: 5.9
import Foundation
import PackageDescription

var packageTargets: [Target] = []
var executableDependencies: [Target.Dependency] = []
var executableLinkerSettings: [LinkerSetting] = []
var executableSwiftSettings: [SwiftSetting] = []

#if os(Linux)
packageTargets.append(
    .systemLibrary(
        name: "CSQLite",
        path: "Sources/CSQLiteLinux"
    )
)
executableDependencies.append("CSQLite")
executableLinkerSettings.append(.linkedLibrary("sqlite3"))

let hasSystemLlama = FileManager.default.fileExists(atPath: "/usr/local/lib/libllama.so")
    || FileManager.default.fileExists(atPath: "/usr/local/lib/libllama.a")

if hasSystemLlama {
    packageTargets.append(
        .systemLibrary(
            name: "llama",
            path: "Sources/CllamaLinux"
        )
    )
    executableDependencies.append("llama")
    executableLinkerSettings.append(contentsOf: [
        .linkedLibrary("llama"),
        .linkedLibrary("ggml"),
        .unsafeFlags(["-L/usr/local/lib", "-Xlinker", "-rpath", "-Xlinker", "/usr/local/lib"])
    ])
    executableSwiftSettings = [
        .unsafeFlags(["-I/usr/local/include"])
    ]
}
#else
packageTargets.append(
    .binaryTarget(
        name: "llama",
        path: "Frameworks/llama.xcframework"
    )
)
executableDependencies = ["llama"]
executableLinkerSettings = [
    .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
]
#endif

packageTargets.append(
    .executableTarget(
        name: "zigvee",
        dependencies: executableDependencies,
        path: "zigvee",
        swiftSettings: executableSwiftSettings,
        linkerSettings: executableLinkerSettings
    )
)

packageTargets.append(
    .testTarget(
        name: "ZigveeCoreTests",
        dependencies: ["zigvee"],
        path: "Tests/ZigveeLinuxTests",
        swiftSettings: executableSwiftSettings,
        linkerSettings: executableLinkerSettings
    )
)

let package = Package(
    name: "zigvee",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "zigvee", targets: ["zigvee"])
    ],
    targets: packageTargets
)

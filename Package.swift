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
#elseif os(Windows)
// Windows: bundle the official SQLite amalgamation as a C target (no external DLLs) and link Winsock.
// In-process llama.cpp is not linked on Windows yet — use `--url` (Ollama / llama-server) instead.
packageTargets.append(
    .target(
        name: "CSQLite",
        path: "Sources/CSQLiteWindows",
        cSettings: [
            .define("SQLITE_THREADSAFE", to: "1"),
            .define("SQLITE_OMIT_LOAD_EXTENSION"),
            .define("SQLITE_DQS", to: "0"),
            .define("SQLITE_ENABLE_FTS5")
        ]
    )
)
executableDependencies.append("CSQLite")
executableLinkerSettings.append(.linkedLibrary("ws2_32"))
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

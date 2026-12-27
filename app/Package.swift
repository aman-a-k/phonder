// swift-tools-version:5.9
import PackageDescription

// Built by ../scripts/build.sh, which compiles the engine first and tells the linker where it is.
let package = Package(
    name: "Phonder",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "CPhonder"),
        .executableTarget(
            name: "Phonder",
            dependencies: ["CPhonder"],
            linkerSettings: [
                .linkedLibrary("phonder_engine"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Quartz"),
            ]
        ),
    ]
)

// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "dbVoiceAnywhere",
    platforms: [.macOS(.v26)],
    dependencies: [
        // Parakeet TDT as CoreML on the Neural Engine. Optional at runtime — Apple's
        // SpeechTranscriber remains the default and needs no dependency at all.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.15.6")
    ],
    targets: [
        // The dictionary is its own target so it can be tested directly, and because its
        // behaviour is a cross-platform contract: the Windows app reimplements this logic in
        // C#, and both sides run the same vectors in shared/dictionary-test-vectors.json.
        .target(
            name: "MurmurDictionary",
            path: "Sources/MurmurDictionary",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Microphone choice and capture-health decisions, apart from CoreAudio so the
        // Bluetooth cases that cannot be produced on demand can still be tested.
        .target(
            name: "MurmurAudio",
            path: "Sources/MurmurAudio",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Main-thread hang detection by counting missed pings, apart from the app so it is testable.
        .target(
            name: "MurmurWatchdog",
            path: "Sources/MurmurWatchdog",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "dbVoiceAnywhere",
            dependencies: [
                "MurmurDictionary",
                "MurmurAudio",
                "MurmurWatchdog",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/dbVoiceAnywhere",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MurmurDictionaryTests",
            dependencies: ["MurmurDictionary"],
            path: "Tests/MurmurDictionaryTests",
            resources: [.copy("dictionary-test-vectors.json")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MurmurAudioTests",
            dependencies: ["MurmurAudio"],
            path: "Tests/MurmurAudioTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MurmurWatchdogTests",
            dependencies: ["MurmurWatchdog"],
            path: "Tests/MurmurWatchdogTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)

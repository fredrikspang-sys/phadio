// swift-tools-version:5.9
import PackageDescription

#if os(Linux)
// Swift's clang looks for libstdc++ next to the GCC it was configured with.
// On some distros those headers live only in a versioned directory, which
// that search misses. Point at the versions a Linux CI is likely to have.
// Missing directories are ignored. There is no Homebrew and no pkg-config.
let rubberBandFlags = [
    "-O2", "-DNDEBUG",
    "-I/usr/include/c++/14",
    "-I/usr/include/x86_64-linux-gnu/c++/14",
    "-I/usr/include/aarch64-linux-gnu/c++/14",
    "-I/usr/include/c++/13",
    "-I/usr/include/x86_64-linux-gnu/c++/13",
    "-I/usr/include/aarch64-linux-gnu/c++/13",
    "-I/usr/include/c++/12",
    "-I/usr/include/x86_64-linux-gnu/c++/12",
    "-I/usr/include/aarch64-linux-gnu/c++/12",
    "-I/usr/include/c++/11",
    "-I/usr/include/x86_64-linux-gnu/c++/11",
    "-I/usr/include/aarch64-linux-gnu/c++/11",
]
#else
// -O2 keeps the unity build usable. Debug -O0 of this one file is enormous
// and does not change the R3 signal.
let rubberBandFlags = ["-O2", "-DNDEBUG"]
#endif

#if os(Linux)
// clang++ here does not search GCC's private lib directory, so -lstdc++
// fails unless the directory that holds libstdc++.so is named.
let rubberBandLinkFlags = [
    "-L/usr/lib/gcc/x86_64-linux-gnu/14",
    "-L/usr/lib/gcc/x86_64-linux-gnu/13",
    "-L/usr/lib/gcc/x86_64-linux-gnu/12",
    "-L/usr/lib/gcc/x86_64-linux-gnu/11",
    "-L/usr/lib/gcc/aarch64-linux-gnu/14",
    "-L/usr/lib/gcc/aarch64-linux-gnu/13",
    "-L/usr/lib/gcc/aarch64-linux-gnu/12",
    "-L/usr/lib/gcc/aarch64-linux-gnu/11",
]
#endif

let package = Package(
    name: "Phadio",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BeatmatchEngine", targets: ["BeatmatchEngine"]),
        .executable(name: "Phadio", targets: ["Beatmatch"]),
    ],
    targets: [
        .target(
            name: "BeatmatchEngine",
            path: "Sources/BeatmatchEngine",
            linkerSettings: [
                .linkedFramework("CoreML", .when(platforms: [.macOS])),
                .linkedFramework("AVFoundation", .when(platforms: [.macOS])),
                .linkedFramework("Accelerate", .when(platforms: [.macOS])),
            ]
        ),
        .target(
            name: "BeatmatchRB",
            path: "Vendor/rubberband",
            sources: [
                "single/RubberBandSingle.cpp",
                "beatmatch/BeatmatchRB.cpp",
            ],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("."),
                .unsafeFlags(rubberBandFlags),
            ],
            linkerSettings: {
                var settings: [LinkerSetting] = [
                    .linkedFramework("Accelerate", .when(platforms: [.macOS])),
                    .linkedLibrary("stdc++", .when(platforms: [.linux])),
                    .linkedLibrary("atomic", .when(platforms: [.linux])),
                    .linkedLibrary("m", .when(platforms: [.linux])),
                ]
                #if os(Linux)
                settings.append(.unsafeFlags(rubberBandLinkFlags))
                #endif
                return settings
            }()
        ),
        .target(
            name: "BeatmatchRubberBand",
            dependencies: ["BeatmatchEngine", "BeatmatchRB"],
            path: "Sources/BeatmatchRubberBand"
        ),
        .executableTarget(
            name: "Beatmatch",
            dependencies: [
                "BeatmatchEngine",
                "BeatmatchRubberBand",
                "BeatmatchRB",
            ],
            path: "Sources/Beatmatch",
            linkerSettings: [
                .linkedFramework("AVFoundation", .when(platforms: [.macOS])),
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreAudio", .when(platforms: [.macOS])),
                .linkedFramework("AudioToolbox", .when(platforms: [.macOS])),
                .linkedFramework("CoreMIDI", .when(platforms: [.macOS])),
                .linkedFramework("Accelerate", .when(platforms: [.macOS])),
                .linkedFramework("Network", .when(platforms: [.macOS])),
                .linkedFramework("Security", .when(platforms: [.macOS])),
            ]
        ),
        .testTarget(
            name: "BeatmatchEngineTests",
            dependencies: ["BeatmatchEngine", "BeatmatchRB"],
            path: "Tests/BeatmatchEngineTests",
            resources: [
                .copy("Fixtures/loop_detect.log"),
            ]
        ),
    ],
    cxxLanguageStandard: .cxx17
)

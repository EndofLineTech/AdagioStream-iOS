// swift-tools-version: 5.10

import Foundation
import PackageDescription

// Wraps VideoLAN's official, unmodified VLCKit binaries (LGPL-2.1, see LICENSE).
// The xcframeworks are NOT committed (one exceeds GitHub's 100MB limit): run
// scripts/fetch-vlckit.sh, which downloads them from download.videolan.org,
// verifies pinned SHA256s, and extracts into Frameworks/ (git-ignored).
// Pins live only in that script.
// Must equal STAMP_VERSION in scripts/fetch-vlckit.sh; bump both together.
let VLCKIT_STAMP = "ios-3.7.5 tvos-3.7.4"
let stampPath = Context.packageDirectory + "/Frameworks/.stamp"
if (try? String(contentsOfFile: stampPath, encoding: .utf8)) != VLCKIT_STAMP {
    fatalError("VLCKit binaries missing or stale (want \(VLCKIT_STAMP)): run scripts/fetch-vlckit.sh from the repo root, then resolve packages again.")
}

let package = Package(
    name: "VLCKitSPM",
    platforms: [.iOS(.v12), .tvOS(.v12)],
    products: [
        .library(name: "VLCKitSPM", targets: ["VLCKitSPM"]),
    ],
    targets: [
        .binaryTarget(name: "MobileVLCKit", path: "Frameworks/MobileVLCKit.xcframework"),
        .binaryTarget(name: "TVVLCKit", path: "Frameworks/TVVLCKit.xcframework"),
        .target(
            name: "VLCKitSPM",
            dependencies: [
                .target(name: "MobileVLCKit", condition: .when(platforms: [.iOS])),
                .target(name: "TVVLCKit", condition: .when(platforms: [.tvOS])),
            ],
            linkerSettings: [
                .linkedFramework("QuartzCore", .when(platforms: [.iOS])),
                .linkedFramework("CoreText"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security", .when(platforms: [.iOS])),
                .linkedFramework("CFNetwork", .when(platforms: [.iOS])),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("OpenGLES"),
                .linkedFramework("CoreGraphics", .when(platforms: [.iOS])),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedLibrary("c++"),
                .linkedLibrary("xml2"),
                .linkedLibrary("z"),
                .linkedLibrary("bz2"),
                .linkedLibrary("iconv"),
            ]),
    ]
)

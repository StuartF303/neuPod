// swift-tools-version: 5.9
// SPDX-License-Identifier: MPL-2.0

import PackageDescription

let package = Package(
    name: "neupod_audio",
    platforms: [
        // The app's minimum (docs/app/ENVIRONMENT.md).
        .iOS("18.0")
    ],
    products: [
        .library(name: "neupod-audio", targets: ["neupod_audio"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "neupod_audio",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                "XiphVorbis",
                "XiphOpusfile",
            ],
            resources: [
                // File timestamp API (lstat, LocalFile.swift); no tracking, no data collected.
                .process("PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("MediaPlayer"),
            ]
        ),
        // The Xiph decoders for Ogg Vorbis and Ogg Opus (owner decision 5,
        // docs/app/decisions/0015-ios-ogg-opus.md), vendored unchanged from
        // the release tarballs by scripts/app/vendor_xiph.sh: libogg 1.3.6,
        // libvorbis 1.3.7, libopus 1.6.1 and opusfile 0.12, all BSD-3-Clause
        // (each folder's COPYING). Portable C only: no assembly, no
        // intrinsics, no network code.
        .target(
            name: "XiphOgg",
            exclude: ["COPYING"],
            sources: ["src"]
        ),
        .target(
            name: "XiphVorbis",
            dependencies: ["XiphOgg"],
            exclude: ["COPYING"],
            sources: ["lib"]
        ),
        .target(
            name: "XiphOpus",
            exclude: ["COPYING"],
            sources: ["celt", "silk", "src"],
            cSettings: [
                // configure's defaults for a float build.
                .define("OPUS_BUILD"),
                .define("USE_ALLOCA"),
                .define("HAVE_LRINT"),
                .define("HAVE_LRINTF"),
                // opus_get_version_string() reports it (celt.c).
                .define("PACKAGE_VERSION", to: "\"1.6.1\""),
                .headerSearchPath("celt"),
                .headerSearchPath("silk"),
                .headerSearchPath("silk/float"),
                .headerSearchPath("src"),
            ]
        ),
        .target(
            name: "XiphOpusfile",
            dependencies: ["XiphOgg", "XiphOpus"],
            exclude: ["COPYING"],
            sources: ["src"],
            cSettings: [
                // Local files only: http.c is not vendored.
                .define("OP_DISABLE_HTTP"),
                .define("OP_HAVE_LRINTF"),
            ]
        ),
    ]
)

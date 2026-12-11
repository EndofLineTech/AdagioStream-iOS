#!/bin/bash
# Fetches VideoLAN's official VLCKit xcframeworks into Packages/VLCKitSPM/Frameworks/.
# Run once after cloning (Xcode Cloud: ci_scripts/ci_post_clone.sh; GitHub CI: each workflow).
# Fails closed: any download, checksum, or layout problem exits non-zero and leaves
# no framework behind. Idempotent: skips when the version stamp already matches.
set -euo pipefail

# --- Pins (the only place versions live). SHA256s match the CocoaPods trunk podspecs. ---
# MobileVLCKit 3.7.5 (libVLC 3.0.24)
IOS_URL="https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-3.7.5-a213fd11-6de05adc.tar.xz"
IOS_SHA256="a76f7a6cfcde4209b56f943e6e18400659d8a7a93ff482f8b1d059468d11e6be"
# TVVLCKit 3.7.4 (libVLC 3.0.24; VideoLAN published no TVVLCKit 3.7.5)
TVOS_URL="https://download.videolan.org/cocoapods/prod/TVVLCKit-3.0-20260930-0854.tar.xz"
TVOS_SHA256="07892cae8e59e95a23f1fcf11692f802eae106312aa5ad9782faa2556b2d65d5"
# Stamp version: bump with any pin change. Must equal VLCKIT_STAMP in
# Packages/VLCKitSPM/Package.swift, which refuses to resolve on a mismatch.
STAMP_VERSION="ios-3.7.5 tvos-3.7.4"

DEST="$(cd "$(dirname "$0")/.." && pwd)/Packages/VLCKitSPM/Frameworks"
STAMP="$DEST/.stamp"

if [[ -f "$STAMP" && "$(cat "$STAMP")" == "$STAMP_VERSION" \
      && -d "$DEST/MobileVLCKit.xcframework" && -d "$DEST/TVVLCKit.xcframework" ]]; then
    echo "VLCKit already present ($DEST), skipping."
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
rm -rf "$DEST"   # never leave a stale or partial framework behind

fetch() { # url sha256 name -> extracts <name>-binary/<name>.xcframework into $WORK/<name>
    local url=$1 sha=$2 name=$3 tarball="$WORK/$3.tar.xz"
    echo "Downloading $name: $url"
    curl --fail --location --proto '=https' --tlsv1.2 --retry 5 --retry-all-errors \
         --connect-timeout 30 --speed-limit 102400 --speed-time 60 --retry-delay 10 --silent --show-error -o "$tarball" "$url"
    local got
    got="$(shasum -a 256 "$tarball" | cut -d' ' -f1)"
    if [[ "$got" != "$sha" ]]; then
        rm -f "$tarball"
        echo "ERROR: $name SHA256 mismatch (expected $sha, got $got). Download deleted." >&2
        exit 1
    fi
    mkdir "$WORK/$name"
    # Untrusted archive: extract data only (bsdtar refuses absolute/.. paths by default).
    tar -xJf "$tarball" -C "$WORK/$name" "$name-binary/$name.xcframework"
    rm -f "$tarball"
    [[ -f "$WORK/$name/$name-binary/$name.xcframework/Info.plist" ]] \
        || { echo "ERROR: $name.xcframework missing from archive." >&2; exit 1; }
}

fetch "$IOS_URL" "$IOS_SHA256" MobileVLCKit
fetch "$TVOS_URL" "$TVOS_SHA256" TVVLCKit

mkdir -p "$DEST"
mv "$WORK/MobileVLCKit/MobileVLCKit-binary/MobileVLCKit.xcframework" "$DEST/"
mv "$WORK/TVVLCKit/TVVLCKit-binary/TVVLCKit.xcframework" "$DEST/"
printf '%s' "$STAMP_VERSION" > "$STAMP"
echo "VLCKit installed into $DEST"

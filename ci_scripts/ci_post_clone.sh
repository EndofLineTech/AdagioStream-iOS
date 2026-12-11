#!/bin/sh

# Xcode Cloud post-clone script
#
# Build number (CURRENT_PROJECT_VERSION) is controlled entirely by
# Xcode Cloud's CI_BUILD_NUMBER. To change it, set "Next Build Number"
# in App Store Connect → Xcode Cloud → Settings → Build Number.
#
# Steps (CI only, guarded on $CI_PRIMARY_REPOSITORY_PATH):
#   1. Fetch VLCKit binaries (scripts/fetch-vlckit.sh). The VLCKitSPM local
#      package's binaryTarget(path:) xcframeworks are not in git (too large);
#      they must exist before any package resolution. Fails the build on any
#      download or checksum error.
#   2. Regenerate the Xcode project with xcodegen.
#   3. Pre-resolve the remaining remote SPM packages with a retry/backoff loop,
#      so a transient GitHub timeout recovers instead of failing the build's
#      one-shot resolution. -resolvePackageDependencies populates the same
#      cache the build later uses.

if [ -n "$CI_PRIMARY_REPOSITORY_PATH" ]; then
    cd "$CI_PRIMARY_REPOSITORY_PATH"

    ./scripts/fetch-vlckit.sh || exit 1

    if command -v xcodegen >/dev/null 2>&1; then
        echo "Regenerating Xcode project with xcodegen..."
        xcodegen generate
    fi

    # Pre-resolve SPM packages with retry/backoff. Backoff: 15s, 30s, 60s, 120s.
    if command -v xcodebuild >/dev/null 2>&1 && [ -d "AdagioStream.xcodeproj" ]; then
        # Keep resolved packages under the CI derived-data dir so the build
        # reuses the exact same cache.
        SPM_DIR="${CI_DERIVED_DATA_PATH:-$CI_PRIMARY_REPOSITORY_PATH/DerivedData}/SourcePackages"

        attempt=1
        max_attempts=5
        sleep_s=15
        resolved=0
        while [ "$attempt" -le "$max_attempts" ]; do
            echo "Resolving SPM packages (attempt $attempt/$max_attempts)..."
            if xcodebuild -resolvePackageDependencies \
                -project AdagioStream.xcodeproj \
                -scheme AdagioStream \
                -clonedSourcePackagesDirPath "$SPM_DIR"; then
                echo "SPM packages resolved."
                resolved=1
                break
            fi
            echo "Resolution failed (attempt $attempt). Retrying in ${sleep_s}s..."
            sleep "$sleep_s"
            attempt=$((attempt + 1))
            sleep_s=$((sleep_s * 2))
        done

        if [ "$resolved" -ne 1 ]; then
            echo "ERROR: SPM package resolution failed after $max_attempts attempts." >&2
            exit 1
        fi
    fi
fi

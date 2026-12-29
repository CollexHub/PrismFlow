#!/bin/bash
set -euo pipefail

if [[ ${1:-} == "-h" || ${1:-} == "--help" || $# -gt 1 ]]; then
    printf 'Usage: %s [output-directory]\n' "${0##*/}"
    printf 'Default output: build/PrismFlow.xcframework (relative to the repository).\n'
    if [[ $# -gt 1 ]]; then
        exit 2
    fi
    exit 0
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
output_dir="${1:-"$repo_root/build"}"
mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd)"
framework_name="PrismFlow"
output="$output_dir/$framework_name.xcframework"

if [[ -e "$output" || -L "$output" ]]; then
    printf 'Output already exists: %s. Choose another output directory.\n' "$output" >&2
    exit 1
fi

work_dir="$(mktemp -d "$output_dir/.prismflow.XXXXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT
framework_args=()

archive() {
    local sdk="$1"
    local destination="$2"
    local archive_path="$work_dir/$sdk.xcarchive"
    local framework="$archive_path/Products/Library/Frameworks/$framework_name.framework"

    xcodebuild archive \
        -project "$repo_root/$framework_name.xcodeproj" \
        -scheme "$framework_name" \
        -configuration Release \
        -destination "$destination" \
        -derivedDataPath "$work_dir/DerivedData" \
        -archivePath "$archive_path" \
        SKIP_INSTALL=NO \
        BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
        CODE_SIGNING_ALLOWED=NO \
        ONLY_ACTIVE_ARCH=NO

    if [[ ! -s "$framework/default.metallib" && ! -s "$framework/Resources/default.metallib" ]]; then
        printf 'Missing default.metallib in %s archive.\n' "$sdk" >&2
        exit 1
    fi
    framework_args+=(-framework "$framework")
}

archive iphoneos 'generic/platform=iOS'
archive iphonesimulator 'generic/platform=iOS Simulator'
archive macosx 'generic/platform=macOS'
archive xros 'generic/platform=visionOS'
archive xrsimulator 'generic/platform=visionOS Simulator'

xcodebuild -create-xcframework "${framework_args[@]}" \
    -output "$work_dir/$framework_name.xcframework"

# Publish the completed bundle without overwriting an existing build.
mv -n -- "$work_dir/$framework_name.xcframework" "$output_dir/"
if [[ -d "$work_dir/$framework_name.xcframework" ]]; then
    printf 'Output already exists: %s. Choose another output directory.\n' "$output" >&2
    exit 1
fi
printf 'Created %s\n' "$output"

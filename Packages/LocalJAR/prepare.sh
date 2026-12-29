#!/bin/bash
# Pinned Gnoix binary dependency. Never fetch or execute a TVBox site's code at build time.
set -euo pipefail
[[ "$PLATFORM_NAME" == iphoneos ]] || exit 0
payload="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/LocalJAR"
if [[ "$IDJ_JAR" == NO ]]; then
    # Do not ship stale resources when switching the build setting without cleaning.
    if [[ -d "$payload" ]]; then
        mkdir -p "$DERIVED_FILE_DIR/LocalJAR-empty"
        rsync -a --delete "$DERIVED_FILE_DIR/LocalJAR-empty/" "$payload/"
    fi
    exit 0
fi
[[ "$IDJ_JAR" == YES ]] || { echo "error: IDJ_JAR must be YES or NO"; exit 1; }
base="$SRCROOT/Packages/LocalJAR"
dir="$DERIVED_FILE_DIR/LocalJAR"
archive="${IDJ_JAR_ARCHIVE:-$SRCROOT/third_party/jar-ios/AppleRuntime-ios.tar.gz}"
url="https://github.com/oilycn/Gnoix-TvboxRuntimePlugin/releases/download/v1.0.0/AppleRuntime-ios.tar.gz"
digest=014c8cf888a078cb217bc7a16f0559d9121892b173222ad1748814c96c3369a1
verify() {
    [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$digest" ]] || {
        echo "error: Invalid OpenJDK Zero archive checksum: $1"
        exit 1
    }
}
mkdir -p "$dir"
if [[ ! -f "$archive" && -z "${IDJ_JAR_ARCHIVE:-}" ]]; then
    mkdir -p "$(dirname "$archive")"
    temp=$(mktemp "$archive.XXXXXX")
    trap 'unlink "$temp" 2>/dev/null || true' EXIT
    curl --proto '=https' --proto-redir '=https' -fLsS --connect-timeout 20 --max-time 300 --retry 2 "$url" -o "$temp"
    verify "$temp"
    mv "$temp" "$archive"
else
    verify "$archive"
fi
runtime="$dir/iphoneos"
if [[ ! -e "$dir/$digest.ready" || ! -s "$runtime/lib/libTVAppleRuntime.a" ]]; then
    COPYFILE_DISABLE=1 tar -xzf "$archive" -C "$dir" --exclude='._*' iphoneos
    touch "$dir/$digest.ready"
fi
for name in lib/lib/modules JavaHost/host.jar JavaHost/apple-bindings.jar; do
    [[ -s "$runtime/Resources/$name" ]] || { echo "error: Missing $name"; exit 1; }
done
xcrun --sdk iphoneos clang -target "arm64-apple-ios$IPHONEOS_DEPLOYMENT_TARGET" -isysroot "$SDKROOT" \
    -fobjc-arc -fblocks -O2 -I "$runtime/include" -c "$base/TvboxAppleRuntime.m" -o "$dir/TvboxAppleRuntime.o"
mkdir -p "$payload"
rsync -a --delete --exclude='._*' "$runtime/Resources/" "$payload/"
cp "$base/NOTICE" "$SRCROOT/LICENSE" "$payload/"
cp "$runtime/runtime-version" "$payload/"

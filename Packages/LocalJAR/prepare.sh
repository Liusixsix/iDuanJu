#!/bin/bash
# Pinned Gnoix binary dependency. Never fetch or execute a TVBox site's code at build time.
set -euo pipefail
[[ "$PLATFORM_NAME" == iphoneos ]] || exit 0
root="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
payload="$root/LocalJAR"
# Statically linked OpenJDK computes java.home from the main executable BEFORE
# reading -Djava.home. Only the two owned subdirectories are mirrored.
mkdir -p "$DERIVED_FILE_DIR/LocalJAR-empty"
clear_runtime() {
    if [[ -d "$1" ]]; then
        rsync -a --delete "$DERIVED_FILE_DIR/LocalJAR-empty/" "$1/"
    fi
}
if [[ "$IDJ_JAR" == NO ]]; then
    # Do not ship stale resources when switching the build setting without cleaning.
    if [[ -f "$payload/runtime-version" ]]; then
        clear_runtime "$root/lib"
        clear_runtime "$root/JavaHost"
        clear_runtime "$payload"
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
# Rebuild the local object from pristine input on policy changes. Never
# patch the downloadable archive or patch a previously edited object twice.
stamp="$dir/$digest.nio-ready"
policy=$(cat "$base/NioAccept.c" "$base/prepare-accept.sh" | shasum -a 256 | cut -d' ' -f1)
if [[ ! -s "$runtime/lib/libTVAppleRuntime.a" || "$(cat "$stamp" 2>/dev/null || true)" != "$policy" ]]; then
    : > "$stamp"
    if [[ -f "$dir/$digest.ready" ]]; then unlink "$dir/$digest.ready"; fi
    COPYFILE_DISABLE=1 tar -xzf "$archive" -C "$dir" --exclude='._*' iphoneos
    bash "$base/prepare-accept.sh" "$runtime/lib/libTVAppleRuntime.a"
    printf '%s\n' "$policy" > "$stamp"
fi
for name in lib/lib/modules JavaHost/host.jar JavaHost/apple-bindings.jar; do
    [[ -s "$runtime/Resources/$name" ]] || { echo "error: Missing $name"; exit 1; }
done
xcrun --sdk iphoneos clang -target "arm64-apple-ios$IPHONEOS_DEPLOYMENT_TARGET" -isysroot "$SDKROOT" \
    -fobjc-arc -fblocks -O2 -I "$runtime/include" -c "$base/TvboxAppleRuntime.m" -o "$dir/TvboxAppleRuntime.o"
mkdir -p "$payload"
for component in lib JavaHost; do
    # Clear only this runtime's old nested location when upgrading the build.
    clear_runtime "$payload/$component"
    mkdir -p "$root/$component"
    rsync -a --delete --exclude='._*' "$runtime/Resources/$component/" "$root/$component/"
done
test -s "$root/lib/lib/modules" && test -s "$root/JavaHost/host.jar" || exit 1
cp "$base/NOTICE" "$SRCROOT/LICENSE" "$payload/"
cp "$runtime/runtime-version" "$payload/"

# Apply the request handler and DEX load adapter to the app copy only.
# The distribution archive and the on-disk class converter remain untouched.
bash "$base/JavaHost/prepare-home.sh" "$root" "$dir" "$base/JavaHost"

#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# The input is a freshly extracted build copy, never the distribution archive.
set -euo pipefail
lib=$1
source="$(dirname "$0")/NioAccept.c"
work=$(mktemp -d "$(dirname "$lib")/nio.XXXXXX")
trap 'rm -rf "$work"' EXIT
# Net.o has exactly one accept relocation, inside Java_sun_nio_ch_Net_accept.
# Refuse an unreviewed runtime rather than risk routing any other call.
xcrun ar -p "$lib" Net.o > "$work/input.o"
if [[ "$(shasum -a 256 "$work/input.o" | cut -d' ' -f1)" != 3f5d2fdd96186ccf5fd0c38961185a2bf95622350abb2035a3c00e68a0e043c9 ]]; then
    echo "error: Unexpected TVBox OpenJDK Net.o"
    exit 1
fi
cc=(xcrun --sdk iphoneos clang -target "arm64-apple-ios$IPHONEOS_DEPLOYMENT_TARGET" -isysroot "$SDKROOT" -O2 -c "$source")
"${cc[@]}" -DTVBOX_NIO_FORWARDER -o "$work/forward.o"
"${cc[@]}" -o "$work/NioAccept.o"
# Keep Net.o's existing hidden _handleSocketError reachable by other JDK
# objects, but localize both names of our forwarding function before archiving.
xcrun ld -r -arch arm64 -platform_version ios "$IPHONEOS_DEPLOYMENT_TARGET" "$(xcrun --sdk iphoneos --show-sdk-version)" \
    -keep_private_externs -alias _TVBoxNetLocal _accept \
    "$work/input.o" "$work/forward.o" -o "$work/partial.o"
printf '%s\n' _accept _TVBoxNetLocal > "$work/local"
xcrun nmedit -R "$work/local" "$work/partial.o" -o "$work/Net.o"
# Check all external symbols, including undefined imports. No _accept symbol
# may be exported; other JDK modules and the player must keep using libSystem.
symbols() { xcrun nm -g "$1" | awk '{print $(NF-1), $NF}' | LC_ALL=C sort; }
symbols "$work/input.o" | sed 's/^U _accept$/U _TVBoxNioAccept/' | LC_ALL=C sort > "$work/expected"
symbols "$work/Net.o" > "$work/actual"
diff -u "$work/expected" "$work/actual"
xcrun ar -rs "$lib" "$work/Net.o" "$work/NioAccept.o"

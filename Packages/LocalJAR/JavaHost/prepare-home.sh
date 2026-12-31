#!/bin/bash
set -euo pipefail
root=$1
host="$root/JavaHost"
classes="$2/home-classes"
source="$3"
marker="$root/LocalJAR/split-home-v1"
if [[ -f "$marker" ]]; then unlink "$marker"; fi

# Compile against the exact JavaHost shipped in this build. A changed upstream
# host needs a new review before overlaying the session and loader.
original=59a4a1406fddcc9d8d46a48af52bf4105f8160ae300d4249f63261688f30f087
if [[ "$(shasum -a 256 "$host/host.jar" | cut -d' ' -f1)" != "$original" ]]; then
    echo "warning: Unknown TVBox JavaHost. Keeping its original home handler."
    exit 0
fi

# Xcode's PATH need not include Homebrew and /usr/bin/javac may be a stub.
bin=""
for candidate in "${JAVA_HOME:-}/bin" /opt/homebrew/opt/openjdk@17/bin /usr/local/opt/openjdk@17/bin \
                 /opt/homebrew/opt/openjdk/bin /usr/local/opt/openjdk/bin "$(command -v javac | sed 's|/javac$||' || true)"; do
    if [[ -x "$candidate/javac" && -x "$candidate/jar" ]] &&
       "$candidate/javac" -version 2>&1 | grep -Eq '^javac (1[7-9]|[2-9][0-9])([.]|$)'; then
        bin=$candidate
        break
    fi
done
if [[ -z "$bin" ]]; then
    echo "warning: JDK 17+ unavailable. TVBox will use the original combined home request."
    exit 0
fi
mkdir -p "$classes"
work=$(mktemp -d "$classes/overlay.XXXXXX")
classpath="$host/host.jar:$host/apple-bindings.jar:$host/lib/*"
"$bin/javac" --release 17 -proc:none -encoding UTF-8 -cp "$classpath" -d "$work" \
    "$source/PluginSession.java" "$source/IOSFileMode.java" "$source/PrepareLoader.java" \
    "$source/DexIndexCache.java" "$source/LazyDexArchive.java" \
    "$source/DirectPlayer.java" "$source/MediaReady.java" "$source/PrepareMedia.java" \
    "$source/ProxyPolicy.java" "$source/PrepareProxy.java"
"$bin/java" -cp "$work:$classpath" PrepareLoader "$host/host.jar" "$work"
"$bin/java" -cp "$work:$classpath" PrepareMedia "$host/host.jar" "$work"
"$bin/jar" --update --file "$host/host.jar" --date=2020-01-01T00:00:00Z \
    -C "$work" tvbox/runtime -C "$work" dalvik/system/DexClassLoader.class
# Only remove this invocation's generated class files after a successful update.
find "$work" -name '*.class' -type f -delete
rmdir "$work/tvbox/runtime" "$work/tvbox" "$work/dalvik/system" "$work/dalvik" "$work"
# The original converter is unchanged, so an upgrade can keep its verified
# class cache. Bind the marker to this exact output, not just the release tag.
shasum -a 256 "$host/host.jar" | cut -d' ' -f1 > "$marker"

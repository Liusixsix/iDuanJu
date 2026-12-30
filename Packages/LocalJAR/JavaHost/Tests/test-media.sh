#!/bin/bash
# JAVA_HOST points to the app's built JavaHost. Add --loopback for its local proxy.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
host="$(cd "$JAVA_HOST" && pwd)"
cp="$host/host.jar:$host/apple-bindings.jar:$host/lib/*"
testdir=$(mktemp -d)
trap 'rm -rf -- "$testdir"' EXIT
cd "$testdir"
javac -proc:none --release 17 -encoding UTF-8 -cp "$cp" -d . "$src/TestMediaReady.java"
java -cp "$cp:." tvbox.runtime.TestMediaReady "$@"

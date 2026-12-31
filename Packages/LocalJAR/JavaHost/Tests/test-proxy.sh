#!/bin/bash
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
host="$(cd "$JAVA_HOST" && pwd)"
cp="$host/host.jar:$host/apple-bindings.jar:$host/lib/*"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
javac -proc:none --release 17 -encoding UTF-8 -cp "$cp" -d . "$src/TestProxyPolicy.java"
java -Xverify:all -cp "$cp:." tvbox.runtime.TestProxyPolicy

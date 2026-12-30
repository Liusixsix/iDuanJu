#!/bin/bash
# Run with JAVA_HOST pointing at the built app's JavaHost directory and d8 on PATH.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
host="$(cd "$JAVA_HOST" && pwd)"
cp="$host/host.jar:$host/apple-bindings.jar:$host/lib/*"
java="$(command -v java)"
testdir=$(mktemp -d)
cd "$testdir"
trap 'rm -rf -- "$testdir"' EXIT
mkdir guest classes
javac -proc:none --release 8 -encoding UTF-8 -cp "$cp" -d guest "$src/ModeTest.java"
fixture=guest/com/github/catvod/spider/ModeTest.class
d8 --min-api 26 --classpath "$host/host.jar" --output fixture.jar "$fixture"
javac -proc:none --release 17 -encoding UTF-8 -cp "$cp" -d classes "$src/TestMode.java"
PATH="" "$java" -Dtvbox.lazyDex=true -cp "$cp:classes" tvbox.runtime.TestMode fixture.jar "$fixture"

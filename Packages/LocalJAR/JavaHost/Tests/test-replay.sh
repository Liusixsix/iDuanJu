#!/bin/bash
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
host="$(cd "$JAVA_HOST" && pwd)"
cp="$host/host.jar:$host/apple-bindings.jar:$host/lib/*"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir guest classes
javac -proc:none --release 8 -encoding UTF-8 -cp "$cp" -d guest "$src/Replay.java" "$src/StatefulReplay.java" "$src/ProxyReplay.java"
d8 --min-api 26 --classpath "$host/host.jar" --output fixture.jar guest/com/github/catvod/spider/*.class
javac -proc:none --release 17 -encoding UTF-8 -cp "$cp" -d classes "$src/TestReplay.java"
java -Xverify:all -Xmx128m -Dtvbox.lazyDex=true -cp "$cp:classes" tvbox.runtime.TestReplay

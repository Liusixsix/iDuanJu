#!/bin/bash
# Offline smoke test. JAVA_HOST points to an app's JavaHost folder, with JDK 17 and d8 on PATH.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
host="$(cd "$JAVA_HOST" && pwd)"
cp="$host/host.jar:$host/apple-bindings.jar:$host/lib/*"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir guest classes first second
javac -proc:none --release 8 -encoding UTF-8 -d guest "$src/IndexFixture.java"
d8 --min-api 26 --output single.jar guest/example/*.class
d8 --min-api 26 --output first guest/example/{Feature,片源}.class
d8 --min-api 26 --classpath guest --output second guest/example/IndexFixture.class
mv second/classes.dex second/classes2.dex
jar --create --file multi.jar -C first classes.dex -C second classes2.dex
# The same methods in a tiny and a padded archive must yield identical bytecode.
cat > Shapes.java <<'JAVA'
package example;
class A extends 片源 {}
class B extends 片源 {}
class Join {
    int choose(boolean p) { 片源 parent = p ? new A() : new B(); return parent.base(); }
    int branch(int i) { switch(i) {case 0: return 2; case 3: return 4; default: return 1;} }
}
class Catch {
    int safe(int i) { try { return 3 / i; } catch (ArithmeticException ignored) { return 0; } }
}
class Outer { static class Inner { int value() { return 3; } } }
JAVA
javac -proc:none --release 8 -encoding UTF-8 -cp guest -d guest Shapes.java
d8 --min-api 26 --output shapes.jar guest/example/*.class
echo 'package example;' > Padding.java
for i in {1..70}; do echo "class Padding$i {}" >> Padding.java; done
javac -proc:none --release 8 -d guest Padding.java
d8 --min-api 26 --output padded.jar guest/example/*.class
javac -proc:none --release 17 -encoding UTF-8 -cp "$cp" -d classes "$src/TestIndex.java"
java -Xmx96m -Dtvbox.lazyDex=true -cp "$cp:classes" tvbox.runtime.TestIndex single.jar multi.jar

package example;

interface Feature { int value(); }
class 片源 { int base() { return 41; } }
public final class IndexFixture extends 片源 implements Feature {
    @Override public int value() { return base() + 1; }
}

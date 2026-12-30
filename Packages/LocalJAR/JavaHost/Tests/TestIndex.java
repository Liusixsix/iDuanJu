package tvbox.runtime;

import java.nio.ByteBuffer;
import java.nio.file.*;
import java.nio.file.attribute.FileTime;
import java.util.*;
import java.util.concurrent.*;
import java.util.zip.CRC32;

/** Standalone, with the locally compiled example only. */
public final class TestIndex {
    private static void check(boolean value) {
        if (!value) throw new AssertionError();
    }
    private static LazyDexArchive open(String source, Path cache) throws Exception {
        var archive = new LazyDexArchive(source, cache);
        check(archive.size() == 3 && archive.contains("example.IndexFixture"));
        check(!archive.contains("example.Unrelated"));
        check(archive.references("example.IndexFixture").containsAll(List.of("example.片源", "example.Feature")));
        return archive;
    }
    private static void seal(byte[] bytes) {
        CRC32 crc = new CRC32();
        crc.update(bytes, 0, bytes.length - 4);
        ByteBuffer.wrap(bytes).putInt(bytes.length - 4, (int)crc.getValue());
    }
    private static void test(String source) throws Exception {
        Path cache = Files.createTempDirectory(Path.of("."), "index-");
        open(source, cache);
        Path index;
        try (var files = Files.walk(cache)) {
            index = files.filter(p -> p.endsWith("dex-index-v1.bin")).findFirst().orElseThrow();
        }
        byte[] valid = Files.readAllBytes(index);
        FileTime marker = FileTime.fromMillis(946684800000L);
        Files.setLastModifiedTime(index, marker);
        var hot = open(source, cache);
        check(Files.getLastModifiedTime(index).equals(marker)); // A real cache hit, no rewrite.
        check(Files.isRegularFile(hot.prepare("example.IndexFixture")));
        check(open(source, cache).converted("example.IndexFixture"));
        byte[] wrongArchive = valid.clone();
        wrongArchive[6] ^= 1;
        seal(wrongArchive);
        byte[] brokenCount = valid.clone();
        ByteBuffer.wrap(brokenCount).putInt(70, Integer.MAX_VALUE);
        seal(brokenCount);
        byte[] flipped = valid.clone();
        flipped[valid.length / 2] ^= 1;
        byte[] trailing = Arrays.copyOf(valid, valid.length + 1);
        seal(trailing);
        for (byte[] bad : List.of(new byte[0], Arrays.copyOf(valid, 40), wrongArchive, brokenCount,
                                  flipped, trailing, new byte[2 * 1024 * 1024 + 1])) {
            Files.write(index, bad);
            open(source, cache);
            check(Arrays.equals(Files.readAllBytes(index), valid));
        }
        Files.delete(index);
        Path outside = Files.createTempFile(cache, "untouched", ".bin");
        Files.createSymbolicLink(index, outside.toAbsolutePath());
        open(source, cache);
        check(Files.isSymbolicLink(index) && Files.size(outside) == 0);
        Files.delete(index);
        var pool = Executors.newFixedThreadPool(4);
        try {
            List<Callable<LazyDexArchive>> jobs = Collections.nCopies(8, () -> open(source, cache));
            for (var future : pool.invokeAll(jobs)) future.get();
        } finally { pool.shutdownNow(); }
        check(Arrays.equals(Files.readAllBytes(index), valid));
        try (var files = Files.list(index.getParent())) {
            check(files.noneMatch(p -> p.toString().endsWith(".tmp")));
        }
    }
    private static byte[] converted(LazyDexArchive archive, String name) throws Exception {
        try (var file = new java.util.jar.JarFile(archive.prepare("example." + name).toFile());
             var in = file.getInputStream(file.getJarEntry("example/" + name + ".class"))) {
            return in.readAllBytes();
        }
    }
    private static void compareHierarchy() throws Exception {
        Path cache = Files.createTempDirectory(Path.of("."), "shapes-");
        var small = new LazyDexArchive("shapes.jar", cache);
        var large = new LazyDexArchive("padded.jar", cache);
        check(small.size() < 64 && large.size() > 64);
        for (String name : List.of("IndexFixture", "Feature", "Join", "Catch", "Outer", "Outer$Inner")) {
            check(Arrays.equals(converted(small, name), converted(large, name)));
        }
    }
    public static void main(String[] args) throws Exception {
        for (String source : args) test(source);
        compareHierarchy();
        System.out.println("Single/multi DEX indexes, cache recovery, conversion and concurrent access passed");
    }
}

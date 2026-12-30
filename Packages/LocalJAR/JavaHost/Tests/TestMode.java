package tvbox.runtime;
import java.nio.file.*;
import java.nio.file.attribute.PosixFilePermissions;
import java.util.UUID;
import org.json.JSONObject;

/** Run in an empty temporary directory, never with an external plugin. */
public final class TestMode {
    private static void check(boolean value) {
        if (!value) throw new AssertionError();
    }
    public static void main(String[] args) throws Exception {
        Thread.currentThread().setUncaughtExceptionHandler((t,e) -> { e.printStackTrace(); System.exit(1); });
        Path work = Files.createTempDirectory(Path.of(".").toAbsolutePath().normalize(), "test-");
        Path root = Files.createDirectory(work.resolve("site"));
        Path privateFile = Files.createFile(root.resolve("data"));
        Path outside = Files.createFile(work.resolve("outside"));
        Path symlink = Files.createSymbolicLink(root.resolve("link"), outside);
        Path hardlink = Files.createLink(root.resolve("hardlink"), outside);
        check(!IOSFileMode.apply(root, "600", outside));
        check(!IOSFileMode.apply(root, "600", symlink));
        check(!IOSFileMode.apply(root, "600", hardlink));
        check(!IOSFileMode.apply(root, "600", root.resolve("../outside")));
        check(!IOSFileMode.apply(root, "600", root));
        check(!IOSFileMode.apply(root, "777", privateFile));
        check(!IOSFileMode.apply(root, "+x", privateFile));
        check(!IOSFileMode.apply(null, "600", privateFile));
        byte[] fixture=Files.readAllBytes(Path.of(args[1]));
        check(IOSFileMode.adapt(fixture) != fixture);
        check(IOSFileMode.request(Runtime.getRuntime(), "chmod 600 " + privateFile).waitFor() != 0);
        // A non-command path and empty PATH also prevent accidental host execution.
        System.setProperty("fixture.private.file", privateFile.toString());
        JSONObject q = new JSONObject().put("runtime","test").put("session","test").put("cache",root.toString())
            .put("runtimeCache",Files.createDirectory(work.resolve("runtime")).toString())
            .put("conversionCache",Files.createDirectory(work.resolve("converted")).toString())
            .put("jar",Path.of(args[0]).toAbsolutePath().toString()).put("api","csp_ModeTest").put("key","mode")
            .put("ext","").put("deadline",15);
        for (int i=0;i<2;i++) {
            Files.setPosixFilePermissions(privateFile,PosixFilePermissions.fromString("r--------"));
            String answer=InProcessHost.request(q.put("params",new JSONObject().put("_homeOnly",true))
                .put("request",UUID.randomUUID().toString()).toString());
            JSONObject reply = new JSONObject(answer);
            if (!reply.has("result")) throw new AssertionError(answer);
            check(new JSONObject(reply.getString("result")).getInt("code")==0);
            check(Files.getPosixFilePermissions(privateFile).equals(PosixFilePermissions.fromString("rw-------")));
            InProcessHost.request("{\"command\":\"trim\"}");
        }
        System.out.println("Private mode checks and cold/cached DEX passed");
        System.exit(0);
    }
}

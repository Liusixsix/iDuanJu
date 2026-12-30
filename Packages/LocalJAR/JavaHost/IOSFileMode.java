package tvbox.runtime;

import java.io.*;
import java.nio.file.*;
import java.nio.file.attribute.*;
import java.util.*;
import org.objectweb.asm.*;
import static java.nio.file.LinkOption.NOFOLLOW_LINKS;

/** A narrow adapter for Android plugins that try to spawn chmod. No process or shell is started. */
public final class IOSFileMode {
    private IOSFileMode() {}

    // Scan only the constant pool. Avoid allocating a String the size of every
    // loaded class on Zero. Unknown class formats fall back to normal loading.
    private static boolean mentionsMode(byte[] b) {
        int count = (b[8] & 255) << 8 | (b[9] & 255);
        int p = 10;
        for (int i = 1; i < count && p < b.length; i++) {
            switch (b[p++]) {
                case 1 -> {
                    if (p + 2 > b.length) return false;
                    int size = (b[p] & 255) << 8 | (b[p + 1] & 255);
                    p += 2;
                    if (p + size > b.length) return false;
                    for (int j = p; j <= p + size - 5; j++) {
                        if (b[j] == 'c' && b[j+1] == 'h' && b[j+2] == 'm' && b[j+3] == 'o' && b[j+4] == 'd') return true;
                    }
                    p += size;
                }
                case 3, 4, 9, 10, 11, 12, 17, 18 -> p += 4;
                case 5, 6 -> { p += 8; i++; }
                case 7, 8, 16, 19, 20 -> p += 2;
                case 15 -> p += 3;
                default -> { return false; }
            }
        }
        return false;
    }

    // Inspect only the in-memory copy. Cached conversions and the JAR never change.
    public static byte[] adapt(byte[] bytes) {
        if (bytes.length < 32 || bytes.length > 1024 * 1024 || !mentionsMode(bytes)) return bytes;
        try {
            var reader = new ClassReader(bytes);
            var out = new ClassWriter(reader, 0);
            boolean[] changed = {false};
            reader.accept(new ClassVisitor(Opcodes.ASM9, out) {
                @Override public MethodVisitor visitMethod(int flags, String name, String type, String sig, String[] errors) {
                    var target = super.visitMethod(flags, name, type, sig, errors);
                    return new MethodVisitor(Opcodes.ASM9, target) {
                        @Override public void visitMethodInsn(int op, String owner, String method, String desc, boolean iface) {
                            if (op == Opcodes.INVOKEVIRTUAL && owner.equals("java/lang/Runtime") && method.equals("exec")
                                    && (desc.equals("(Ljava/lang/String;)Ljava/lang/Process;")
                                        || desc.equals("([Ljava/lang/String;)Ljava/lang/Process;"))) {
                                // Preserve the operand stack and the original caller's Process contract.
                                changed[0] = true;
                                super.visitMethodInsn(Opcodes.INVOKESTATIC, "tvbox/runtime/IOSFileMode", "request",
                                    "(Ljava/lang/Runtime;" + desc.substring(1), false);
                            } else super.visitMethodInsn(op, owner, method, desc, iface);
                        }
                    };
                }
            }, 0);
            return changed[0] ? out.toByteArray() : bytes;
        } catch (RuntimeException incompatible) {
            return bytes;
        }
    }

    public static Process request(Runtime runtime, String command) throws IOException {
        return request(runtime, command.trim().split("\\s+", 4));
    }

    public static Process request(Runtime runtime, String[] argv) throws IOException {
        Objects.requireNonNull(runtime);
        if (argv.length == 0 || !("chmod".equals(argv[0]) || "/system/bin/chmod".equals(argv[0])))
            throw new IOException("External commands unavailable on iOS");
        int code = 1;
        if (argv.length == 3 && argv[1] != null && argv[2] != null) {
            try {
                if (apply(HttpDiagnostics.promptFolder(), argv[1], Path.of(argv[2]))) code = 0;
            } catch (IOException | SecurityException | InvalidPathException | UnsupportedOperationException denied) {
                // Report an ordinary nonzero status rather than a native launch exception.
            }
        }
        return new Completed(code);
    }

    // Operate only on a private regular file immediately under this request's
    // site directory. Never grant execute, group or world access, or follow links.
    static boolean apply(Path root, String mode, Path target) throws IOException {
        if (root == null || !target.isAbsolute() || !target.equals(target.normalize())
                || !root.equals(target.getParent()) || Files.isSymbolicLink(root)) return false;
        String wanted = switch (mode) {
            case "0600", "600" -> "rw-------";
            case "0400", "400" -> "r--------";
            default -> null;
        };
        if (wanted == null || !Files.isRegularFile(target, NOFOLLOW_LINKS)
                || !Integer.valueOf(1).equals(Files.getAttribute(target, "unix:nlink", NOFOLLOW_LINKS))) return false;
        var attrs = Files.getFileAttributeView(target, PosixFileAttributeView.class, NOFOLLOW_LINKS);
        if (attrs == null) return false;
        var permissions = PosixFilePermissions.fromString(wanted);
        if (!attrs.readAttributes().permissions().equals(permissions)) attrs.setPermissions(permissions);
        return true;
    }

    private static final class Completed extends Process {
        private final int code;
        Completed(int code) { this.code = code; }
        public OutputStream getOutputStream() { return OutputStream.nullOutputStream(); }
        public InputStream getInputStream() { return InputStream.nullInputStream(); }
        public InputStream getErrorStream() { return InputStream.nullInputStream(); }
        public int waitFor() { return code; }
        public int exitValue() { return code; }
        public void destroy() {}
    }
}

// Build-time adaptation of the exact pinned host. Leave range validation, the
// original second probe and the total five-second wait per probe untouched.
import java.nio.file.*;
import java.util.jar.JarFile;
import org.objectweb.asm.*;
import org.objectweb.asm.tree.*;

public final class PrepareMedia implements Opcodes {
    private static final String HOST = "tvbox/runtime/";
    public static void main(String[] args) throws Exception {
        try (var jar = new JarFile(args[0])) {
            adapt(jar, Path.of(args[1]), "CloudDriveBridge");
            adapt(jar, Path.of(args[1]), "HttpDiagnostics");
        }
    }

    private static void adapt(JarFile jar, Path root, String name) throws Exception {
        var path = HOST + name + ".class";
        var type = new ClassNode();
        try (var bytes = jar.getInputStream(jar.getJarEntry(path))) { new ClassReader(bytes).accept(type, 0); }
        int waits = 0, signals = 0, limits = 0, probes = 0;
        for (var method : type.methods) {
            for (var insn : method.instructions.toArray()) {
                if (method.name.equals("directMedia")) {
                    if (insn instanceof MethodInsnNode m && m.getOpcode() == INVOKEVIRTUAL &&
                        m.owner.equals("java/net/HttpURLConnection") && m.name.equals("getResponseCode") && m.desc.equals("()I")) {
                        method.instructions.set(m, new MethodInsnNode(INVOKESTATIC, HOST + "MediaReady", "responseCode",
                            "(Ljava/net/HttpURLConnection;)I", false));
                        probes++;
                    }
                    if (insn instanceof IntInsnNode n && n.getOpcode() == BIPUSH && n.operand == 50) {
                        n.operand = 1;
                        limits++;
                    }
                    if (insn instanceof MethodInsnNode m && m.owner.equals("java/lang/Thread") &&
                        m.name.equals("sleep") && m.desc.equals("(J)V") &&
                        m.getPrevious() instanceof LdcInsnNode time && Long.valueOf(100).equals(time.cst)) {
                        time.cst = 5000L;
                        m.owner = HOST + "MediaReady";
                        m.name = "await";
                        waits++;
                    }
                }
                if (method.name.equals("recordMedia") && insn instanceof FieldInsnNode f &&
                    f.getOpcode() == PUTSTATIC && f.owner.equals(HOST + "HttpDiagnostics") && f.name.equals("capturedMedia")) {
                    method.instructions.insert(f, new MethodInsnNode(INVOKESTATIC, HOST + "MediaReady", "signal", "()V", false));
                    signals++;
                }
            }
        }
        if (name.equals("CloudDriveBridge") ? waits != 1 || limits != 1 || probes != 1 : signals != 2)
            throw new IllegalStateException("Unexpected JavaHost media handling in " + name);
        if (name.equals("CloudDriveBridge")) PrepareProxy.adapt(type, root);
        var out = new ClassWriter(0);
        type.accept(out);
        Files.write(root.resolve(path), out.toByteArray());
    }
}

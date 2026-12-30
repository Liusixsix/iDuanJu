// Build-time adapter for the pinned JavaHost. No site code is read at build time.
import java.nio.file.*;
import java.util.jar.JarFile;
import org.objectweb.asm.*;

public final class PrepareLoader {
    public static void main(String[] args) throws Exception {
        String entry = "dalvik/system/DexClassLoader.class";
        try (var jar = new JarFile(args[0]); var stream = jar.getInputStream(jar.getJarEntry(entry))) {
            var reader = new ClassReader(stream);
            var out = new ClassWriter(reader, 0);
            int[] matched = {0, 0};
            reader.accept(new ClassVisitor(Opcodes.ASM9, out) {
                @Override public MethodVisitor visitMethod(int flags, String name, String type, String sig, String[] errors) {
                    var target = super.visitMethod(flags, name, type, sig, errors);
                    if (!"findPluginClass".equals(name)) return target;
                    return new MethodVisitor(Opcodes.ASM9, target) {
                        @Override public void visitMethodInsn(int op, String owner, String method, String desc, boolean iface) {
                            super.visitMethodInsn(op, owner, method, desc, iface);
                            if ("java/io/InputStream".equals(owner) && "readAllBytes".equals(method) && "()[B".equals(desc)) {
                                matched[0]++;
                                super.visitMethodInsn(Opcodes.INVOKESTATIC, "tvbox/runtime/IOSFileMode", "adapt", "([B)[B", false);
                            }
                            // The pinned loader keeps the adapted bytes in local 3.
                            if ("defineClass".equals(method) &&
                                "(Ljava/lang/String;[BIILjava/security/CodeSource;)Ljava/lang/Class;".equals(desc)) {
                                matched[1]++;
                                super.visitInsn(Opcodes.DUP);
                                super.visitVarInsn(Opcodes.ALOAD, 3);
                                super.visitMethodInsn(Opcodes.INVOKESTATIC, "tvbox/runtime/DirectPlayer", "loaded",
                                    "(Ljava/lang/Class;[B)V", false);
                            }
                        }
                    };
                }
            }, 0);
            if (matched[0] != 1 || matched[1] != 1) throw new IllegalStateException("Unsupported JavaHost class loader");
            Path file = Path.of(args[1], entry);
            Files.createDirectories(file.getParent());
            Files.write(file, out.toByteArray());
        }
    }
}

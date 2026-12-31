// Build-time only. Keep the pinned host's private API private. Compile the
// policy as Java so all its exception tables and stack frames come from javac.
import java.nio.file.*;
import org.objectweb.asm.*;
import org.objectweb.asm.commons.*;
import org.objectweb.asm.tree.*;

final class PrepareProxy implements Opcodes {
    private static final String POLICY = "tvbox/runtime/ProxyPolicy";
    private static final String BRIDGE = "tvbox/runtime/CloudDriveBridge";
    private static final String HTTP = "com/sun/net/httpserver/HttpServer";
    private static final String SERVER = "L" + HTTP + ";";

    static void adapt(ClassNode host, Path root) throws Exception {
        var policy = new ClassNode();
        var source = root.resolve(POLICY + ".class");
        new ClassReader(Files.readAllBytes(source)).accept(new ClassRemapper(policy,
                new SimpleRemapper(ASM9, POLICY, BRIDGE)), 0);
        int lazy = 0, standard = 0, addresses = 0, settings = 0, skip = 0, cleanup = 0, recover = 0;
        for (var m : host.methods) {
            var code = m.instructions;
            if (m.name.equals("standardPort")) {
                code.insert(new MethodInsnNode(INVOKESTATIC, BRIDGE, "iosStandard", "()V", false));
            }
            for (var insn : code.toArray()) {
                if (insn instanceof FieldInsnNode f && f.getOpcode() == GETFIELD && f.owner.equals(BRIDGE) &&
                        f.name.equals("server")) {
                    switch (m.name) {
                        case "base", "openToNetwork" -> {
                            String getter = m.name.equals("base") ? "iosServer" : "iosForSettings";
                            code.set(f, new MethodInsnNode(INVOKEVIRTUAL, BRIDGE, getter, "()" + SERVER, false));
                            if (getter.equals("iosServer")) lazy++; else settings++;
                        }
                        case "ensureAvailable" -> {
                            // The first read is the branch after a failed HEAD.
                            if (recover++ == 0) {
                                code.insertBefore(f, new InsnNode(DUP));
                                code.insertBefore(f, new MethodInsnNode(INVOKEVIRTUAL, BRIDGE, "iosBeforeRepair", "()V", false));
                            }
                        }
                    }
                }
                if (!(insn instanceof MethodInsnNode call)) continue;
                if (call.owner.equals(HTTP) && call.name.equals("stop") && m.name.equals("close")) {
                    code.set(call, new MethodInsnNode(INVOKESTATIC, BRIDGE, "iosStop", "(" + SERVER + "I)V", false));
                    cleanup++;
                }
                if (!call.owner.equals(BRIDGE)) continue;
                if (m.name.equals("<init>") && call.name.equals("listen") && call.desc.equals("(I)" + SERVER)) {
                    // Replace listen(0) by a null listener until an address is needed.
                    code.insertBefore(call, new InsnNode(POP2));
                    code.set(call, new InsnNode(ACONST_NULL));
                    lazy++;
                } else if (m.name.equals("<init>") && call.name.equals("startStandardPort")) {
                    code.remove(call);
                    standard++;
                } else if (m.name.equals("playback") && call.name.equals("ensureAvailable")) {
                    // Only rewriteAddress branches which actually use base() need a live proxy.
                    code.set(call, new InsnNode(POP));
                    skip++;
                } else if (call.name.equals("base")) {
                    switch (m.name) {
                        case "rewriteAddress" -> { call.name = "iosLocalPlayback"; addresses++; }
                        case "getUrl", "getOwnProxyUrl", "extension" -> { call.name = "iosPublish"; addresses++; }
                    }
                }
            }
            var original = switch (m.name) {
                case "ensureAvailable" -> "iosCheck";
                case "directMedia" -> "iosExtract";
                case "serve" -> "iosServe";
                default -> null;
            };
            if (original != null) {
                m.name = original;
                m.access = (m.access & ~ACC_PUBLIC) | ACC_PRIVATE;
            }
        }
        if (lazy != 2 || standard != 1 || addresses != 6 || settings != 2 || skip != 1 || cleanup != 1 || recover != 2)
            throw new IllegalStateException("Unexpected JavaHost proxy layout");
        // Settings are updated under the class monitor, idle cleanup uses
        // the instance monitor. Avoid acquiring the two locks in reverse.
        for (var f : host.fields) if (f.name.equals("network")) f.access |= ACC_VOLATILE;
        for (var f : policy.fields) {
            boolean found = host.fields.stream().anyMatch(h -> h.name.equals(f.name) && h.desc.equals(f.desc)
                    && ((h.access ^ f.access) & ACC_STATIC) == 0);
            if (f.name.startsWith("ios") && !found) host.fields.add(f);
            else if (!found || f.name.startsWith("ios")) throw new IllegalStateException(f.name);
        }
        for (var m : policy.methods) {
            if (m.name.equals("<init>")) continue;
            boolean found = host.methods.stream().anyMatch(h -> h.name.equals(m.name) && h.desc.equals(m.desc)
                    && ((h.access ^ m.access) & ACC_STATIC) == 0);
            if (found != ((m.access & ACC_NATIVE) != 0)) throw new IllegalStateException(m.name);
            if (!found) host.methods.add(m);
        }
        Files.delete(source);
    }
}

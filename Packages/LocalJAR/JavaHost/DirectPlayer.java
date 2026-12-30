// SPDX-License-Identifier: GPL-3.0-only
package tvbox.runtime;

import com.github.catvod.crawler.Spider;
import java.util.WeakHashMap;
import org.objectweb.asm.*;
import org.objectweb.asm.tree.*;
import static org.objectweb.asm.Opcodes.*;

/** Recognize only a straight-line URL-to-JSON wrapper. A direct-looking URL
 * alone says nothing about a plugin's dependency on its last detailContent. */
public final class DirectPlayer {
    private static final WeakHashMap<Class<?>, Boolean> wrappers = new WeakHashMap<>();

    // Defer ASM until an actual return to a previous direct video. Keep at
    // most four small definitions per runtime, never a loader or a spider.
    private static final WeakHashMap<Class<?>, byte[]> pending = new WeakHashMap<>();

    public static void loaded(Class<?> type, byte[] bytes) {
        if (bytes.length > 65536 || !type.getName().startsWith("com.github.catvod.spider.")
                || !Spider.class.isAssignableFrom(type)) return;
        synchronized (wrappers) {
            if (pending.size() >= 4) {
                var keys = pending.keySet().iterator();
                if (keys.hasNext()) { keys.next(); keys.remove(); }
            }
            pending.put(type, bytes);
        }
    }

    static boolean candidate(Spider spider) {
        synchronized (wrappers) {
            return pending.containsKey(spider.getClass()) || wrappers.containsKey(spider.getClass());
        }
    }

    static boolean independent(Spider spider) {
        Class<?> type = spider.getClass();
        byte[] bytes;
        synchronized (wrappers) {
            if (wrappers.containsKey(type)) return true;
            bytes = pending.remove(type);
        }
        if (bytes == null) return false;
        try {
            var body = new MethodNode();
            new ClassReader(bytes).accept(new ClassVisitor(ASM9) {
                @Override public MethodVisitor visitMethod(int flags, String name, String desc, String sig, String[] errors) {
                    if (!"playerContent".equals(name) ||
                        !"(Ljava/lang/String;Ljava/lang/String;Ljava/util/List;)Ljava/lang/String;".equals(desc) ||
                        (flags & (ACC_NATIVE | ACC_STATIC | ACC_SYNCHRONIZED)) != 0) return null;
                    return body;
                }
            }, ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);
            if (!simple(body)) return false;
            synchronized (wrappers) { wrappers.put(type, true); }
            return true;
        } catch (RuntimeException | LinkageError unsupported) {
            // A nonstandard class is still playable with normal detail restoration.
            return false;
        }
    }

    // Require the exact expression new JSONObject().put("parse",0)
    // .put("url",id).toString(), in either key order. A wrapper returning
    // a proxy, another URL or additional headers may depend on the last detail.
    private static boolean simple(MethodNode method) {
        if ((method.tryCatchBlocks != null && !method.tryCatchBlocks.isEmpty()) ||
            method.instructions.size() != 11) return false;
        var ops = method.instructions.toArray();
        return ops[0] instanceof TypeInsnNode type && type.getOpcode() == NEW && type.desc.equals("org/json/JSONObject")
            && ops[1].getOpcode() == DUP && call(ops[2], INVOKESPECIAL, "<init>", "()V")
            && ((parse(ops, 3) && url(ops, 6)) || (url(ops, 3) && parse(ops, 6)))
            && call(ops[9], INVOKEVIRTUAL, "toString", "()Ljava/lang/String;") && ops[10].getOpcode() == ARETURN;
    }

    private static boolean call(AbstractInsnNode op, int code, String name, String desc) {
        return op instanceof MethodInsnNode method && method.getOpcode() == code
            && method.owner.equals("org/json/JSONObject") && method.name.equals(name) && method.desc.equals(desc);
    }

    private static boolean parse(AbstractInsnNode[] ops, int i) {
        return ops[i] instanceof LdcInsnNode key && "parse".equals(key.cst) && ops[i+1].getOpcode() == ICONST_0
            && call(ops[i+2], INVOKEVIRTUAL, "put", "(Ljava/lang/String;I)Lorg/json/JSONObject;");
    }

    private static boolean url(AbstractInsnNode[] ops, int i) {
        return ops[i] instanceof LdcInsnNode key && "url".equals(key.cst)
            && ops[i+1] instanceof VarInsnNode load && load.getOpcode() == ALOAD && load.var == 2
            && call(ops[i+2], INVOKEVIRTUAL, "put", "(Ljava/lang/String;Ljava/lang/Object;)Lorg/json/JSONObject;");
    }
}

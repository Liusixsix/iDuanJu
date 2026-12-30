// SPDX-License-Identifier: GPL-3.0-only
package tvbox.runtime;

import java.io.*;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.file.*;
import java.util.ArrayList;
import java.util.List;
import java.util.zip.CRC32;
import java.util.zip.CheckedOutputStream;
import tvbox.runtime.LazyDexArchive.Header;

/** Only class declarations, never bytecode, objects, permissions or site state.
 *  The archive SHA-256 and converter-specific folder identify the input. The
 *  CRC detects broken writes, it does not grant trust to a plugin or archive. */
final class DexIndexCache {
    private static final int MAGIC = 0x49445801;
    private static final int MAX_BYTES = 2 * 1024 * 1024;
    private static final int MAX_CLASSES = 16_384;
    private static final int MAX_INTERFACES = 256;
    private static final int MAX_TOTAL_INTERFACES = 32_768;

    private static boolean type(String value) {
        return value.length() >= 3 && value.startsWith("L") && value.endsWith(";");
    }

    static List<Header> read(Path file, String hash, int count, List<String> names) {
        if (count <= 0 || count > MAX_CLASSES) return null;
        try {
            if (!Files.isRegularFile(file, LinkOption.NOFOLLOW_LINKS)) return null;
            byte[] bytes;
            try (var channel = FileChannel.open(file, StandardOpenOption.READ, LinkOption.NOFOLLOW_LINKS)) {
                long length = channel.size();
                if (length < 12 || length > MAX_BYTES) return null;
                bytes = new byte[(int) length];
                var buffer = ByteBuffer.wrap(bytes);
                while (buffer.hasRemaining()) if (channel.read(buffer) <= 0) return null;
            }
            int length = bytes.length - Integer.BYTES;
            var crc = new CRC32();
            crc.update(bytes, 0, length);
            if ((int)crc.getValue() != ByteBuffer.wrap(bytes).getInt(length)) return null;
            var input = new DataInputStream(new ByteArrayInputStream(bytes, 0, length));
            if (input.readInt() != MAGIC || !hash.equals(input.readUTF()) || input.readInt() != count) return null;
            var headers = new ArrayList<Header>(count);
            int remaining = MAX_TOTAL_INTERFACES;
            for (int i = 0; i < count; i++) {
                int access = input.readInt();
                String name = input.readUTF();
                String parent = input.readUTF();
                if (!type(name) || (!parent.isEmpty() && !type(parent)) ||
                    (names != null && !names.get(i).equals(name))) return null;
                int n = input.readInt();
                if (n < -1 || n > MAX_INTERFACES || n > remaining) return null;
                String[] interfaces = n < 0 ? null : new String[n];
                for (int j = 0; j < n; j++) {
                    interfaces[j] = input.readUTF();
                    if (!type(interfaces[j])) return null;
                    remaining--;
                }
                headers.add(new Header(access, name, parent.isEmpty() ? null : parent, interfaces));
            }
            return input.read() == -1 ? headers : null;
        } catch (IOException | RuntimeException ignored) {
            return null; // Always fall back to the original DEX scan.
        }
    }

    static void save(Path file, String hash, List<Header> headers, List<String> names) {
        int count = headers.size();
        if (count <= 0 || count > MAX_CLASSES || (names != null && count != names.size())) return;
        // Concurrent loaders use different temporary files. They may publish
        // equivalent snapshots, but readers always see a complete generation.
        Path pending = null;
        try {
            if (Files.isSymbolicLink(file)) return;
            pending = Files.createTempFile(file.getParent(), "dex-index-", ".tmp");
            var crc = new CRC32();
            try (var output = new DataOutputStream(new BufferedOutputStream(
                    new CheckedOutputStream(Files.newOutputStream(pending, StandardOpenOption.WRITE,
                        LinkOption.NOFOLLOW_LINKS), crc)))) {
                output.writeInt(MAGIC);
                output.writeUTF(hash);
                output.writeInt(count);
                int remaining = MAX_TOTAL_INTERFACES;
                for (int i = 0; i < count; i++) {
                    Header h = headers.get(i);
                    if ((names != null && !names.get(i).equals(h.name())) || !type(h.name()) ||
                        (h.parent() != null && !type(h.parent()))) return;
                    output.writeInt(h.access());
                    output.writeUTF(h.name());
                    output.writeUTF(h.parent() == null ? "" : h.parent());
                    String[] interfaces = h.interfaces();
                    int n = interfaces == null ? -1 : interfaces.length;
                    if (n > MAX_INTERFACES || n > remaining) return;
                    output.writeInt(n);
                    for (int j = 0; j < n; j++) {
                        if (!type(interfaces[j])) return;
                        output.writeUTF(interfaces[j]);
                        remaining--;
                        if (output.size() > MAX_BYTES - Integer.BYTES) return;
                    }
                    if (output.size() > MAX_BYTES - Integer.BYTES) return;
                }
                output.flush();
                output.writeInt((int)crc.getValue());
            }
            Files.move(pending, file, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            pending = null;
        } catch (IOException | RuntimeException ignored) {
            // Read-only storage, unusual DEX strings or a full disk cannot block a site.
        } finally {
            if (pending != null) {
                try { Files.deleteIfExists(pending); } catch (IOException | RuntimeException ignored) { }
            }
        }
    }
}

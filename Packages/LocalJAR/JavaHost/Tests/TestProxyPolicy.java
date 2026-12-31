// SPDX-License-Identifier: GPL-3.0-only
package tvbox.runtime;

import com.sun.net.httpserver.HttpServer;
import java.io.*;
import java.net.*;
import java.nio.file.Path;
import java.util.*;
import java.util.concurrent.*;
import org.json.JSONObject;

/** Offline tests of the assembled host. No guest plugin, account or external request. */
public final class TestProxyPolicy {
    private static final String DIRECT = "https://video.invalid/test.mp4";
    private static void check(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
    private static Object read(CloudDriveBridge b, String name) throws Exception {
        var f = CloudDriveBridge.class.getDeclaredField(name);
        f.setAccessible(true);
        return f.get(b);
    }
    private static void expireCheck(CloudDriveBridge b) throws Exception {
        var f = CloudDriveBridge.class.getDeclaredField("iosCheckedAt");
        f.setAccessible(true);
        f.setLong(b, 0);
    }
    private static long ticket(CloudDriveBridge b) throws Exception { return (long)read(b, "iosLease"); }
    private static HttpServer server(CloudDriveBridge b) throws Exception { return (HttpServer)read(b, "server"); }
    private static void retire(CloudDriveBridge b, long ticket) throws Exception {
        var m = CloudDriveBridge.class.getDeclaredMethod("iosRetire", long.class);
        m.setAccessible(true);
        m.invoke(b, ticket);
    }
    private static String play(CloudDriveBridge b, String url) throws Exception {
        return new JSONObject(b.playback(new JSONObject().put("url", url).toString())).getString("url");
    }
    private static void direct() throws Exception {
        try (var b = new CloudDriveBridge(Path.of("."))) {
            check(server(b) == null && read(b, "standard") == null, "eager bind");
            for (int i = 0; i < 64; i++) check(play(b, DIRECT).equals(DIRECT), "direct rewrite");
            String list = "{\"url\":[\"a\",\"https://v.invalid/a\",\"b\",\"https://v.invalid/b\"]}";
            check(new JSONObject(b.playback(list)).getJSONArray("url").length() == 4, "lost stream");
            check(server(b) == null && read(b, "standard") == null, "direct started proxy");
            check(b.recoverProxy("http://127.0.0.1:1234/fake/drive") == null && server(b) == null, "unowned URL");
        }
    }

    private static void recovery() throws Exception {
        try (var b = new CloudDriveBridge(Path.of("."))) {
            String old = CloudDriveBridge.getOwnProxyUrl("clip");
            HttpServer original = server(b);
            original.stop(0);
            expireCheck(b);
            check(play(b, DIRECT).equals(DIRECT) && server(b) == original, "direct triggered repair");
            String renewed = b.recoverProxy(old);
            check(renewed != null && server(b) != original, "missing recovery");
            var second = server(b);
            second.stop(0);
            expireCheck(b);
            try {
                b.recoverProxy(renewed);
                throw new AssertionError("unbounded repair");
            } catch (IOException expected) { check(server(b) == second, "repair loop"); }
        }
    }

    private static void live() throws Exception {
        var entered = new CountDownLatch(1);
        var proceed = new CountDownLatch(1);
        try (var b = new CloudDriveBridge(Path.of("."))) {
            b.setDriveProxy((params, path, headers) -> {
                entered.countDown();
                check(proceed.await(5, TimeUnit.SECONDS), "busy transfer timeout");
                return new Object[]{200, "video/mp4", new ByteArrayInputStream(new byte[]{1,2,3}), Map.of("Content-Length","3")};
            });
            String url = CloudDriveBridge.getOwnProxyUrl("active");
            var active = server(b);
            var request = new FutureTask<>(() -> {
                var c = (HttpURLConnection) new URL(url).openConnection(Proxy.NO_PROXY);
                c.setReadTimeout(5000);
                try (var stream = c.getInputStream()) { return stream.readAllBytes(); }
                finally { c.disconnect(); }
            });
            new Thread(request).start();
            try {
                check(entered.await(4, TimeUnit.SECONDS), "handler");
                expireCheck(b);
                b.ensureAvailable();
                check(play(b, DIRECT).equals(DIRECT), "next episode");
                retire(b, ticket(b));
                check(server(b) == active, "interrupted a transfer");
            } finally { proceed.countDown(); }
            check(Arrays.equals(request.get(5, TimeUnit.SECONDS), new byte[]{1,2,3}), "media bytes");
            retire(b, ticket(b));
            check(server(b) == active, "paused stream lost its server");
        }
    }

    private static void reuse() throws Exception {
        try (var b = new CloudDriveBridge(Path.of("."))) {
            String old = play(b, "proxy://do=test");
            check(old.startsWith("http://127.0.0.1:") && server(b) != null, "missing rewrite");
            check(read(b,"standard") == null, "eager standard");
            long previous = ticket(b);
            String address = CloudDriveBridge.getOwnProxyUrl("clip");
            var active = server(b);
            retire(b, previous);
            check(server(b) == active, "old cleanup affected new address");
            var workers = (ExecutorService)read(b, "workers");
            retire(b, ticket(b));
            check(server(b) == null && workers.isShutdown(), "failed to release");
            int port = new URI(address).getPort();
            try (var occupied = new ServerSocket()) {
                occupied.setReuseAddress(true);
                occupied.bind(new InetSocketAddress("127.0.0.1", port));
                String restored = b.recoverProxy(address);
                check(restored != null && new URI(restored).getPort() != port, "old port occupied");
                check(new URI(address).getPath().equals(new URI(restored).getPath()), "capability changed");
                check(b.recoverProxy(address.replaceFirst("/[^/]+/drive/", "/wrong/drive/")) == null, "wrong token");
            }
            check(CloudDriveBridge.standardPort() > 0, "lazy standard");
            check(CloudDriveBridge.standardPort() == com.github.catvod.Proxy.getPort(), "standard reuse");
        } finally { CloudDriveBridge.closeStandardPort(); }
    }

    public static void main(String[] args) throws Exception {
        direct();
        recovery();
        reuse();
        live();
        System.out.println("Direct, local, cooldown, busy/paused stream, stale cleanup, port reuse and isolation passed");
    }
}

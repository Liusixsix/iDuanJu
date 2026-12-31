// SPDX-License-Identifier: GPL-3.0-only
package tvbox.runtime;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.PrintStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.Map;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicInteger;
import okhttp3.*;
import org.json.JSONObject;

/** Exercise the adapted host.jar, never a real plugin, account or upstream server. */
public final class TestMediaReady {
    private static final String MEDIA = "https://test.invalid/video";

    private static void check(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    private static void diagnostic(int code, String body, boolean redirected, String expected) throws Exception {
        var destination = new URL(MEDIA);
        var fake = new HttpURLConnection(new URL("http://127.0.0.1:49152/test/media")) {
            int calls, reads;
            @Override public void connect() { throw new AssertionError("Unexpected connection"); }
            @Override public boolean usingProxy() { return false; }
            @Override public void disconnect() { throw new AssertionError(); }
            @Override public int getResponseCode() throws IOException {
                check(++calls == 1);
                if (redirected) url = destination;
                if (code < 0) throw new IOException("probe");
                return code;
            }
            @Override public ByteArrayInputStream getErrorStream() {
                check(code == 400 && !redirected);
                return new ByteArrayInputStream(body.getBytes(StandardCharsets.US_ASCII)) {
                    @Override public int read(byte[] data, int offset, int length) {
                        check(++reads == 1 && length <= 64 && length <= available() && length > 0);
                        return super.read(data, offset, length);
                    }
                };
            }
        };
        var err = System.err;
        var log = new ByteArrayOutputStream();
        try (var sink = new PrintStream(log)) {
            System.setErr(sink);
            try { check(MediaReady.responseCode(fake) == code && code >= 0); }
            catch (IOException ex) { check(code < 0 && ex.getMessage().equals("probe")); }
        } finally { System.setErr(err); }
        check(fake.calls == 1);
        check(log.toString().equals(expected == null ? "" : "CLOUD_DIRECT_MEDIA 400 cause=" + expected + System.lineSeparator()));
    }

    private static void capture(int status, String range) throws Exception {
        var connection = new HttpURLConnection(new URL(MEDIA)) {
            @Override public void connect() { throw new AssertionError("Unexpected connection"); }
            @Override public boolean usingProxy() { return false; }
            @Override public void disconnect() {}
            @Override public int getResponseCode() { return status; }
            @Override public String getHeaderField(String name) {
                return "Content-Range".equalsIgnoreCase(name) ? range : null;
            }
        };
        connection.setRequestProperty("Range", "bytes=0-1");
        check(HttpDiagnostics.responseCode(connection) == status);
    }

    private static void captureOkHttp() throws Exception {
        var request = new Request.Builder().url(MEDIA).header("Range", "bytes=0-1").build();
        var response = new Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
            .code(206).message("Partial Content").header("Content-Range", "bytes 0-1/16").build();
        var call = (Call) java.lang.reflect.Proxy.newProxyInstance(Call.class.getClassLoader(),
            new Class<?>[]{Call.class}, (proxy, method, args) -> switch (method.getName()) {
                case "request" -> request;
                case "execute" -> response;
                default -> throw new AssertionError(method.getName());
            });
        check(HttpDiagnostics.execute(call) == response);
    }

    // Check that the probe has really parked before delivering a response.
    private static void parked(Thread thread) throws Exception {
        long start = System.nanoTime();
        while (thread.isAlive() && System.nanoTime() - start < TimeUnit.SECONDS.toNanos(3)) {
            if (thread.getState() == Thread.State.TIMED_WAITING) {
                for (var frame : thread.getStackTrace()) {
                    if (frame.getClassName().equals(MediaReady.class.getName())) return;
                }
            }
            Thread.sleep(2);
        }
        throw new AssertionError("Probe did not enter MediaReady.await");
    }

    private static void exerciseWait() throws Exception {
        HttpDiagnostics.captureMedia(true);
        capture(206, "bytes 0-1/16");
        long start = System.nanoTime();
        MediaReady.await(5000);
        check(HttpDiagnostics.capturedMedia().length == 16);
        check(System.nanoTime() - start < TimeUnit.SECONDS.toNanos(2));
        HttpDiagnostics.captureMedia(true);
        capture(200, "bytes 0-1/16");
        capture(206, "malformed");
        start = System.nanoTime();
        MediaReady.await(40);
        check(System.nanoTime() - start >= TimeUnit.MILLISECONDS.toNanos(40));
        check(HttpDiagnostics.capturedMedia() == null);
        for (int i = 0; i < 3; i++) {
            HttpDiagnostics.captureMedia(true);
            var wait = new FutureTask<Void>(() -> { MediaReady.await(5000); return null; });
            var thread = new Thread(wait);
            thread.start();
            try {
                parked(thread);
                if (i == 2) {
                    thread.interrupt();
                    try { wait.get(2, TimeUnit.SECONDS); throw new AssertionError(); }
                    catch (ExecutionException e) { check(e.getCause() instanceof InterruptedException); }
                    continue;
                }
                MediaReady.signal(); // A wakeup without a captured request must not complete.
                try { wait.get(40, TimeUnit.MILLISECONDS); throw new AssertionError(); }
                catch (TimeoutException expected) {}
                parked(thread);
                if (i == 0) capture(206, "bytes 0-1/16"); else captureOkHttp();
                wait.get(2, TimeUnit.SECONDS);
                check(HttpDiagnostics.capturedMedia().url.equals(MEDIA));
            } finally { wait.cancel(true); }
        }
    }

    /** Optional host integration uses only JavaHost's own 127.0.0.1 listener. */
    private static void loopback(boolean idle) throws Exception {
        try (var bridge = new CloudDriveBridge(Path.of("."))) {
            var probes = new AtomicInteger();
            bridge.setDriveProxy((params, path, headers) -> {
                int first = probes.getAndIncrement() == 0 ? 0 : 8;
                check(headers.get("range").equals("bytes=" + first + "-" + (first + 1)));
                // A wrong upstream length must force the original second probe.
                if (first == 0) capture(206, "bytes 0-1/32");
                return new Object[]{206, "video/mp4", new ByteArrayInputStream(new byte[2]),
                    Map.of("Content-Range", "bytes " + first + "-" + (first + 1) + "/16")};
            });
            var local = CloudDriveBridge.getOwnProxyUrl("test");
            check(bridge.directMedia(local.replaceFirst("/[^/]+/drive/", "/wrong/drive/")) == null);
            var extract = new FutureTask<>(() -> bridge.directMedia(local));
            var thread = new Thread(extract);
            thread.start();
            try {
                parked(thread);
                check(probes.get() == 2);
                capture(206, "bytes 8-9/16");
                var result = new JSONObject(extract.get(2, TimeUnit.SECONDS));
                check(result.getString("url").equals(MEDIA) && result.getLong("length") == 16);
            } finally { extract.cancel(true); }
            if (idle) {
                var listener = CloudDriveBridge.class.getDeclaredField("server");
                listener.setAccessible(true);
                check(listener.get(bridge) != null);
                Thread.sleep(32_000);
                check(listener.get(bridge) == null);
                check(bridge.recoverProxy(local) != null && listener.get(bridge) != null);
                System.out.println("Timed listener retirement and same-session recovery passed");
            }
        } finally { CloudDriveBridge.closeStandardPort(); }
    }

    public static void main(String[] args) throws Exception {
        String prefix = "<h1>400 Bad Request</h1>";
        diagnostic(400, prefix + "Bad request URI", false, "bad_uri");
        diagnostic(400, prefix + "URISyntaxException thrown", false, "bad_uri");
        diagnostic(400, prefix + "Bad request line", false, "other");
        diagnostic(400, "example".repeat(512), false, "other");
        diagnostic(400, "", false, "unknown");
        diagnostic(400, prefix + "Bad request URI", true, null);
        diagnostic(206, "", false, null);
        diagnostic(-1, "", false, null);
        try { exerciseWait(); } finally { HttpDiagnostics.captureMedia(false); }
        System.out.println("Early capture, timeout, interruption and both response notifications passed");
        if (args.length >= 1 && "--loopback".equals(args[0])) {
            loopback(args.length == 2 && "--idle".equals(args[1]));
            System.out.println("Loopback capability, second probe and direct media passed");
        }
    }
}

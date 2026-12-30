// SPDX-License-Identifier: GPL-3.0-only
package tvbox.runtime;

import java.io.IOException;
import java.net.HttpURLConnection;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.concurrent.TimeUnit;

/** One notification channel per JavaHost runtime. The existing directMedia lock
 * serializes captures. Do not take that lock from the response thread. */
public final class MediaReady {
    private static final Object event = new Object();
    private static final byte[] BAD_URI = "<h1>400 Bad Request</h1>Bad request URI".getBytes(StandardCharsets.US_ASCII);
    private static final byte[] BAD_URI_17 = "<h1>400 Bad Request</h1>URISyntaxException thrown".getBytes(StandardCharsets.US_ASCII);

    /** Only the existing directMedia probe. Never inspect a redirected response. */
    public static int responseCode(HttpURLConnection connection) throws IOException {
        var target = connection.getURL();
        int status = connection.getResponseCode();
        if (status == 400 && target == connection.getURL() && "http".equals(target.getProtocol())
                && "127.0.0.1".equals(target.getHost()) && !Thread.currentThread().isInterrupted()) {
            System.err.println("CLOUD_DIRECT_MEDIA 400 cause=" + classify(connection));
        }
        return status;
    }

    // The host discards error bodies. Compare only the two fixed HttpServer
    // replies, with one non-waiting read. Never print or decode response data.
    private static String classify(HttpURLConnection connection) {
        try {
            var stream = connection.getErrorStream();
            int count = stream == null ? 0 : stream.available();
            if (count > BAD_URI_17.length) return "other";
            if (count < BAD_URI.length) return "unknown";
            byte[] data = new byte[count];
            if (stream.read(data) != count) return "unknown";
            if (Arrays.equals(data, BAD_URI) || Arrays.equals(data, BAD_URI_17)) return "bad_uri";
            return Arrays.mismatch(data, BAD_URI_17) == count ? "unknown" : "other";
        } catch (IOException | RuntimeException ignored) {
            return "unknown";
        }
    }

    public static void signal() {
        synchronized (event) { event.notifyAll(); }
    }

    public static void await(long millis) throws InterruptedException {
        long budget = TimeUnit.MILLISECONDS.toNanos(millis);
        long start = System.nanoTime();
        synchronized (event) {
            // Also covers a capture just before wait, or a spurious notification.
            while (HttpDiagnostics.capturedMedia() == null) {
                long remaining = budget - (System.nanoTime() - start);
                if (remaining <= 0) break;
                TimeUnit.NANOSECONDS.timedWait(event, remaining);
            }
        }
    }
}

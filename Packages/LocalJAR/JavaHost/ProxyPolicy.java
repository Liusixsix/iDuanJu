// SPDX-License-Identifier: GPL-3.0-only
package tvbox.runtime;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.net.BindException;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.TimeUnit;

/**
 * Merged into the pinned CloudDriveBridge at build time. These declarations
 * refer to existing private members, never to a second bridge or session.
 * The host still owns address validation, rewriting, login and media I/O.
 */
final class ProxyPolicy {
    private volatile HttpServer server;
    private static HttpServer network;
    private static ProxyPolicy current;
    private boolean closed;
    private long lastTouch;
    private ExecutorService workers;
    private Map<String, byte[]> files;
    private static native ExecutorService newWorkers();
    private static native void startStandardPort();
    private native HttpServer listen(int port) throws IOException;
    private native String base();
    private native void iosCheck() throws IOException;
    private native void iosServe(HttpExchange exchange);
    private native String iosExtract(String url) throws Exception;

    private long iosCheckedAt, iosRepairAt, iosLease;
    private int iosPort, iosTransfers, iosProbes;
    private boolean iosStreaming;

    private static void iosStandard() {
        // Called under the host's standardPort lock, only for Proxy.getPort().
        if (current != null) startStandardPort();
    }

    private static void iosStop(HttpServer value, int delay) {
        if (value != null) value.stop(delay);
    }

    private synchronized HttpServer iosServer() throws IOException {
        if (closed) throw new IOException("Plugin proxy was closed");
        if (server == null) {
            if (workers.isShutdown()) workers = newWorkers();
            try { server = listen(iosPort); }
            catch (BindException busy) {
                if (iosPort == 0) throw busy;
                // The original host records every bound port. A cached URL
                // can only be recovered with the same source capability.
                server = listen(0);
            }
            iosCheckedAt = System.nanoTime();
        }
        return server;
    }

    // A published URL may be used later. Invalidate any old extraction timer.
    private synchronized String iosPublish() throws IOException {
        iosLease++;
        return base();
    }

    private synchronized String iosLocalPlayback() throws IOException {
        ensureAvailable();
        return iosPublish();
    }

    private synchronized HttpServer iosForSettings() throws IOException {
        iosLease++;
        return iosServer();
    }

    public synchronized void ensureAvailable() throws IOException {
        iosServer();
        // A shared runtime may call recoverProxy twice during one extraction.
        long now = System.nanoTime();
        if (now - iosCheckedAt < TimeUnit.SECONDS.toNanos(1)) return;
        // A busy media pool may have no spare worker to answer a health
        // check. A recent successful relay is already evidence it is live.
        if (iosTransfers > 0 && lastTouch != 0 && now - lastTouch < TimeUnit.SECONDS.toNanos(5)) return;
        iosCheck();
        iosCheckedAt = System.nanoTime();
    }

    private boolean iosServingSettings() {
        HttpServer settings = network;
        return settings != null && settings.getExecutor() == workers;
    }

    // Only called after the original health request failed. Never tear down
    // a busy listener or replace its worker pool under a settings connection.
    private void iosBeforeRepair() throws IOException {
        long now = System.nanoTime();
        if (iosTransfers != 0 || iosServingSettings() ||
                (iosRepairAt != 0 && now - iosRepairAt < TimeUnit.SECONDS.toNanos(3))) {
            throw new IOException("Local proxy recovery deferred");
        }
        iosRepairAt = now;
        iosLease++;
    }

    private void serve(HttpExchange exchange) {
        // The caller of HEAD /health holds the bridge monitor while waiting.
        // This path must not acquire it, even for bookkeeping.
        if ("HEAD".equals(exchange.getRequestMethod()) &&
                exchange.getRequestURI().getPath().endsWith("/health")) {
            iosServe(exchange);
            return;
        }
        boolean probe;
        synchronized (this) {
            iosTransfers++;
            // directMedia only reads two bytes at offset zero or the midpoint.
            // A real playback client may pause or seek long after its last read.
            String range = exchange.getRequestHeaders().getFirst("Range");
            probe = iosProbes > 0 && iosProbeRange(range);
        }
        try { iosServe(exchange); }
        finally {
            synchronized (this) {
                iosTransfers--;
                int status = exchange.getResponseCode();
                if (!probe && status >= 200 && status < 400 && !exchange.getRequestURI().getPath().equals("/proxy"))
                    iosStreaming = true;
            }
        }
    }

    private static boolean iosProbeRange(String range) {
        if (range == null || !range.startsWith("bytes=") || range.length() > 45) return false;
        int dash = range.indexOf('-', 6);
        if (dash < 7) return false;
        try {
            long start = Long.parseLong(range, 6, dash, 10);
            long end = Long.parseLong(range, dash + 1, range.length(), 10);
            return start >= 0 && end > start && end - start == 1;
        } catch (NumberFormatException badRange) { return false; }
    }

    public String directMedia(String address) throws Exception {
        long lease;
        synchronized (this) { iosProbes++; lease = iosLease; }
        String result = null;
        try { return result = iosExtract(address); }
        finally {
            synchronized (this) {
                iosProbes--;
                // Only reclaim a temporary probe listener after a successful
                // handoff. A raw proxy URL has no safe playback idle timeout.
                if (result != null && iosMayRetire(lease)) {
                    long ticket = ++iosLease;
                    CompletableFuture.delayedExecutor(30, TimeUnit.SECONDS).execute(() -> iosRetire(ticket));
                }
            }
        }
    }

    private boolean iosMayRetire(long lease) {
        return !closed && iosLease == lease && server != null && iosProbes == 0 &&
            !iosStreaming && files.isEmpty() && !iosServingSettings();
    }

    private synchronized void iosRetire(long lease) {
        if (!iosMayRetire(lease) || iosTransfers != 0) return;
        iosPort = server.getAddress().getPort();
        server.stop(0);
        server = null;
        workers.shutdown();
        iosLease++;
    }
}

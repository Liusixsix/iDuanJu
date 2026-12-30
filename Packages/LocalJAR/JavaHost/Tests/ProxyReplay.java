package com.github.catvod.spider;

import java.util.List;
import org.json.JSONObject;

/** Merely reading id is insufficient. A different target may rely on detail state. */
public final class ProxyReplay extends Replay {
    @Override public String playerContent(String flag, String id, List<String> vip) throws Exception {
        return new JSONObject().put("title", id).put("url", "https://example.invalid/proxy").toString();
    }
}

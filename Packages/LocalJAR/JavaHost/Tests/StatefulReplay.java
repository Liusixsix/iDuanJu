package com.github.catvod.spider;

import java.util.List;
import org.json.JSONObject;

public final class StatefulReplay extends Replay {
    @Override public String playerContent(String flag, String id, List<String> vip) throws Exception {
        return new JSONObject().put("parse", 0).put("url", id).put("required", last).toString();
    }
}

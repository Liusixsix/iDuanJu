package com.github.catvod.spider;

import com.github.catvod.crawler.Spider;
import java.util.List;
import org.json.JSONObject;

/** Local DEX guest. The counter makes hidden detail calls observable. */
public class Replay extends Spider {
    protected String last;
    private int count;
    @Override public String detailContent(List<String> ids) {
        last = ids.get(0);
        return "{\"list\":[{\"vod_id\":\"" + last + "\",\"count\":" + ++count + "}]}";
    }
    @Override public String playerContent(String flag, String id, List<String> vip) throws Exception {
        return new JSONObject().put("parse", 0).put("url", id).toString();
    }
}

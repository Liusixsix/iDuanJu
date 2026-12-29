package com.github.catvod.spider;

import com.github.catvod.crawler.Spider;
import java.util.HashMap;
import java.util.List;

/** Self-contained offline fixture. Neither the plugin nor its test opens a media URL. */
public final class Offline extends Spider {
    private static final String CARD = "\"vod_id\":\"offline-1\",\"vod_name\":\"离线示例\",\"vod_pic\":\"\"";
    private static final String PAGE = "\"page\":1,\"pagecount\":1,\"limit\":1,\"total\":1,\"list\":[{" + CARD + "}]";
    private static final String RESULT = "{" + PAGE + "}";

    @Override public String homeContent(boolean filter) {
        return "{\"class\":[{\"type_id\":\"1\",\"type_name\":\"示例分类\"}]," + PAGE + "}";
    }
    @Override public String homeVideoContent() { return RESULT; }
    @Override public String categoryContent(String tid, String pg, boolean filter, HashMap<String, String> extend) {
        return RESULT;
    }
    @Override public String searchContent(String key, boolean quick) { return RESULT; }
    @Override public String searchContent(String key, boolean quick, String pg) { return RESULT; }
    @Override public String detailContent(List<String> ids) {
        return "{\"list\":[{" + CARD + ",\"vod_play_from\":\"offline\",\"vod_play_url\":\"第1集$episode-1\"}]}";
    }
    @Override public String playerContent(String flag, String id, List<String> vipFlags) {
        return "{\"parse\":0,\"jx\":0,\"url\":\"https://media.example.invalid/offline/one.m3u8\"}";
    }
}

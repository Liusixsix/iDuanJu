package tvbox.runtime;

import java.nio.file.*;
import java.util.UUID;
import org.json.JSONObject;

public final class TestReplay {
    private static JSONObject call(JSONObject env, JSONObject params) throws Exception {
        var answer = new JSONObject(InProcessHost.request(env.put("request", UUID.randomUUID().toString())
            .put("params", params).toString()));
        if (!answer.has("result")) throw new AssertionError(answer);
        return new JSONObject(answer.getString("result"));
    }
    private static int visit(JSONObject env, String id) throws Exception {
        return call(env, new JSONObject().put("ids", id).put("_detailRevision", "0")).getJSONArray("list").getJSONObject(0).getInt("count");
    }
    private static void check(boolean ok, String reason) {
        if (!ok) throw new AssertionError(reason);
    }
    public static void main(String[] args) throws Exception {
        Thread.currentThread().setUncaughtExceptionHandler((t,e) -> { e.printStackTrace(); System.exit(1); });
        Path root = Files.createTempDirectory(Path.of(".").toAbsolutePath().normalize(), "test-");
        String media = "https://example.invalid/sample.mp4";
        for (String api : new String[]{"Replay", "StatefulReplay", "ProxyReplay"}) {
            boolean simple = api.equals("Replay");
            JSONObject env = new JSONObject().put("runtime","replay").put("session",api)
                .put("cache",Files.createDirectory(root.resolve(api)).toString())
                .put("runtimeCache",Files.createDirectories(root.resolve("runtime")).toString())
                .put("conversionCache",Files.createDirectories(root.resolve("converted")).toString())
                .put("jar",Path.of("fixture.jar").toAbsolutePath().toString()).put("api","csp_"+api).put("key",api)
                .put("ext","").put("deadline",15);
            check(visit(env,"A")==1 && visit(env,"B")==2, "details");
            var play = new JSONObject().put("play",media).put("flag","直连").put("detailID","A").put("_direct",true).put("_detailRevision","0");
            var result = call(env,play);
            String expected = api.equals("ProxyReplay") ? "https://example.invalid/proxy" : media;
            check(expected.equals(result.getString("url")), "player result");
            if (api.equals("StatefulReplay")) check(result.getString("required").equals("A"), "state must follow requested film");
            int count = visit(env,"C");
            check(count == (simple ? 3 : 4), "unexpected detail count "+api+" "+count);
            call(env,play.put("detailID","D"));
            check(visit(env,"E")==count+2, "unseen detail");
            call(env,play.put("detailID","A").put("_direct",false));
            check(visit(env,"F")==count+4, "unconfirmed line");
            call(env,play.put("_direct",true).put("_detailRevision","1"));
            check(visit(env,"G")==count+6, "login state must invalidate");
            InProcessHost.request("{\"command\":\"trim\"}");
            call(env,play);
            check(visit(env,"G")==2, "new runtime must restore");
            InProcessHost.request("{\"command\":\"trim\"}");
        }
        System.out.println("Direct replay, stateful playback and cold restoration passed");
        System.exit(0);
    }
}

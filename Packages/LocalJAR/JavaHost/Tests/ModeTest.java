package com.github.catvod.spider;

import com.github.catvod.crawler.Spider;

/** Offline guest fixture, compiled only by the desktop test. */
public final class ModeTest extends Spider {
    @Override public String homeContent(boolean filter) {
        try {
            String target = System.getProperty("fixture.private.file");
            Process result = Runtime.getRuntime().exec(new String[] { "chmod", "600", target });
            return "{\"code\":" + result.waitFor() + "}";
        } catch (Exception error) { throw new AssertionError(error); }
    }
}

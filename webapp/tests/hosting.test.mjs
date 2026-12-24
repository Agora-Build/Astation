import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";
import { verifyAgentChat, verifyStoa } from "../../.github/scripts/verify-station.mjs";

const origin = process.env.WEBAPP_TEST_ORIGIN;

test("webapp serves Stoa and Agent without obsolete routes or a running relay", { skip: !origin }, async () => {
    // Allow a freshly started container's entrypoint to render the nginx template.
    let ready = false;
    for (let attempt = 0; attempt < 40; attempt++) {
        try {
            ready = (await fetch(new URL("/", origin))).ok;
            if (ready) break;
        } catch {}
        await new Promise(resolve => setTimeout(resolve, 250));
    }
    assert.ok(ready, "webapp did not become ready");
    const build = await fetch(new URL('/.well-known/astation-webapp-build.json', origin));
    assert.equal(build.status, 200);
    assert.equal(build.headers.get('cache-control'), 'no-store');
    const metadata = await build.json();
    assert.deepEqual(metadata, { version: 1, source_tree: process.env.WEBAPP_TEST_SOURCE_TREE ?? '' });
    await Promise.all([verifyAgentChat({ origin, log() {} }), verifyStoa({ origin, log() {} })]);

    const redirect = await fetch(new URL("/agent?preview=1", origin), { redirect: "manual" });
    assert.equal(redirect.status, 308);
    assert.equal(redirect.headers.get("location"), "/agent/?preview=1");
    assert.equal(new URL(redirect.headers.get("location"), origin).pathname, "/agent/");
    assert.equal(new URL(redirect.headers.get("location"), origin).search, "?preview=1");
    assert.equal(redirect.headers.get("referrer-policy"), "no-referrer");

    for (const [path, target] of [
        ["/agent?preview=1", "/agent/?preview=1"],
        ["/stoa", "/stoa/"]
    ]) {
        const response = await fetch(new URL(path, origin), { redirect: "manual" });
        assert.equal(response.status, 308, path);
        assert.equal(response.headers.get("location"), target, "redirect must retain the browser's public HTTPS origin");
        const location = new URL(response.headers.get("location"), origin);
        assert.equal(location.pathname + location.search, target);
    }
    for (const path of [
        "/agent/missing.mjs", "/agent/missing", "/stoa/missing.mjs", "/stoa/rtc/missing.mjs",
        "/session", "/session/test-session?view=1", "/chat", "/chat/?preview=1", "/chat/chat.mjs"
    ]) {
        const response = await fetch(new URL(path, origin), { redirect: "manual" });
        assert.equal(response.status, 404, path);
        assert.equal(response.headers.get("location"), null, path);
    }
    const rtcPage = await fetch(new URL("/stoa/session/test-session", origin));
    assert.equal(rtcPage.status, 200);
    assert.match(await rtcPage.text(), /type="module" src="\/stoa\/app.mjs"/);
    for (const path of ["/stoa/app.mjs", "/stoa/session-link.mjs", "/stoa/rtc/channel.mjs", "/stoa/rtc/codec.mjs", "/stoa/rtc/screen-share.mjs"]) {
        const response = await fetch(new URL(path, origin));
        assert.equal(response.status, 200, path);
        assert.equal(response.headers.get("content-type")?.split(";")[0], "text/javascript", path);
        assert.doesNotMatch(await response.text(), /<!doctype/i);
    }

    // This fixture deliberately has no relay. An upstream failure proves these
    // requests were proxied instead of falling through to static-file 404s.
    for (const [path, method] of [
        ["/agora-build/v1/details", "GET"],
        ["/agora-build/v1/changes", "POST"],
        ["/agora-build/v1/integrations/i-test/provision", "POST"],
    ]) {
        const response = await fetch(new URL(path, origin), {
            method,
            ...(method === "POST" ? { headers: { "Content-Type": "application/json" }, body: "{}" } : {}),
        });
        assert.equal(response.status, 502, `${method} ${path} must reach the relay upstream`);
    }
});

test("retired browser links show the native instructions and only the preview enables chat", {
    skip: !origin || !process.env.CHROME_BIN,
}, async (t) => {
    const profile = await mkdtemp(join(tmpdir(), "astation-agent-browser-"));
    t.after(() => rm(profile, { recursive: true, force: true }));
    async function render(path) {
        const { stdout } = await promisify(execFile)(process.env.CHROME_BIN, [
            "--headless", "--disable-background-networking", "--disable-gpu",
            `--user-data-dir=${profile}`, "--dump-dom", new URL(path, origin).href,
        ], { timeout: 30000 });
        return stdout;
    }
    const fragment = "#station=test&session=test&key=retired-link-fixture";
    const landing = await render("/agent/" + fragment);
    assert.match(landing, /id="connection-notice"[^>]*>\s*For a live session,[^<]*choose your agent/);
    assert.match(landing, /href="\?preview=1">Try the interactive preview</);
    assert.match(landing, /<textarea\b[^>]*\bdisabled\b/);
    assert.match(landing, /<button\b[^>]*id="send"[^>]*\bdisabled\b/);
    const preview = await render("/agent/?preview=1" + fragment);
    assert.match(preview, /Interactive preview \/ Sample conversation \/ No agent is connected/);
    assert.match(preview, /Here is a first pass at a quieter workspace/);
    assert.doesNotMatch(preview, /<textarea\b[^>]*\bdisabled\b/);
});

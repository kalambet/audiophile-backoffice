import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { sessionFromResponse } from "./qobuz-login.mjs";

const frame = {};
const page = { mainFrame: () => frame };

function response({
    url = "https://www.qobuz.com/api.json/0.2/user/get",
    ok = true,
    source = frame,
    serviceWorker = null,
    body = {},
    headers = {
        "x-app-id": "123456789",
        "x-user-auth-token": "fixture.session",
        cookie: "fixture.unrelated",
    },
} = {}) {
    return {
        ok: () => ok,
        json: async () => body,
        request: () => ({
            url: () => url,
            frame: () => source,
            serviceWorker: () => serviceWorker,
            headerValue: async (name) => headers[name],
        }),
    };
}

test("selects just the two required values", async () => {
    assert.deepEqual(await sessionFromResponse(response(), page), {
        appID: "123456789",
        token: "fixture.session",
    });
});

test("accepts a completed Qobuz web-player authorization response", async () => {
    const url = "https://www.qobuz.com/api.json/0.2/oauth/callback";
    const headers = { "x-app-id": "123456789" };
    const body = { token: "fixture.authorization", user_id: "fixture-user" };
    assert.deepEqual(await sessionFromResponse(response({ url, headers, body }), page), {
        appID: "123456789",
        token: "fixture.authorization",
    });
    for (const candidate of [
        response({ url, headers, body: { token: body.token } }),
        response({ url, headers, body: { ...body, error: "fixture-error" } }),
        response({ url, headers: {}, body }),
        response({ url: "https://www.qobuz.com/api.json/0.2/album/get", headers, body }),
    ]) {
        assert.equal(await sessionFromResponse(candidate, page), undefined);
    }
});

test("ignores other traffic and incomplete sessions", async () => {
    for (const candidate of [
        response({ url: "http://www.qobuz.com/api.json/0.2/user/get" }),
        response({ url: "https://www.qobuz.com.example.test/api.json/0.2/user/get" }),
        response({ url: "https://www.qobuz.com/signin/login" }),
        response({ ok: false }),
        response({ source: {} }),
        response({ serviceWorker: {} }),
        response({ headers: { "x-app-id": "123456789" } }),
        response({ headers: { "x-user-auth-token": "fixture.session" } }),
    ]) {
        assert.equal(await sessionFromResponse(candidate, page), undefined);
    }
});

async function runHelperFixture(cancel) {
    const directory = await mkdtemp(join(tmpdir(), "qobuz-login-test-"));
    try {
        const fixture = join(directory, "fixture.mjs");
        await writeFile(fixture, `
            import { EventEmitter } from "node:events";
            export const chromium = {
                async launch() {
                    return {
                        async newPage() {
                            const frame = {};
                            return Object.assign(new EventEmitter(), {
                                mainFrame() { return frame; },
                                async goto() {
                                    process.stderr.write("ready");
                                    if (${cancel}) return;
                                    this.emit("response", {
                                        ok: () => true,
                                        request: () => ({
                                            url: () => "https://www.qobuz.com/api.json/0.2/user/get",
                                            frame: () => frame,
                                            serviceWorker: () => null,
                                            headerValue: async (name) =>
                                                name === "x-app-id" ? "123456789" : "fixture.session",
                                        }),
                                    });
                                },
                            });
                        },
                        async close() { process.stderr.write("closed"); },
                    };
                },
            };
        `);
        const helper = fileURLToPath(new URL("./qobuz-login.mjs", import.meta.url));
        const child = spawn(process.execPath, [helper, fixture]);
        const closed = once(child, "close");
        let output = "";
        let reports = "";
        child.stdout.setEncoding("utf8").on("data", (chunk) => { output += chunk; });
        child.stderr.setEncoding("utf8").on("data", (chunk) => {
            reports += chunk;
            if (cancel && reports === "ready") child.stdin.end();
        });
        const [status, signal] = await closed;
        return { status, signal, output, reports };
    } finally {
        await rm(directory, { recursive: true, force: true });
    }
}

test("sends the session through the process pipe after closing the browser", { timeout: 5000 }, async () => {
    const result = await runHelperFixture(false);
    assert.deepEqual(result, {
        status: 0,
        signal: null,
        output: '{"appID":"123456789","token":"fixture.session"}',
        reports: "readyclosed",
    });
});

test("closing the private control pipe cancels sign-in and closes the browser", { timeout: 5000 }, async () => {
    assert.deepEqual(await runHelperFixture(true), {
        status: 2,
        signal: null,
        output: "",
        reports: "readyclosed",
    });
});

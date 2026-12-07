import { pathToFileURL } from "node:url";

const playerURL = "https://play.qobuz.com/login";

export async function sessionFromResponse(response, page) {
    if (!response.ok()) return undefined;
    const request = response.request();
    const url = new URL(request.url());
    if (url.origin !== "https://www.qobuz.com" || !url.pathname.startsWith("/api.json/0.2/")) {
        return undefined;
    }
    if (request.serviceWorker() || request.frame() !== page.mainFrame()) return undefined;

    const appID = await request.headerValue("x-app-id");
    if (!appID || !/^[0-9]{1,32}$/.test(appID)) return undefined;
    let token = await request.headerValue("x-user-auth-token");
    if (url.pathname === "/api.json/0.2/oauth/callback") {
        const authorization = await response.json();
        if (!authorization || authorization.error || !authorization.user_id) return undefined;
        token = authorization.token;
    }
    if (typeof token !== "string" || !/^[!-~]{1,4096}$/.test(token)) return undefined;
    return { appID, token };
}

async function captureSession(modulePath) {
    const abort = new AbortController();
    const cancel = () => abort.abort(2);
    const timer = setTimeout(() => abort.abort(3), 300_000);
    process.stdin.once("end", cancel);
    process.stdin.once("error", cancel);
    process.stdin.resume();
    let browser;
    try {
        const { chromium } = await import(pathToFileURL(modulePath).href);
        abort.signal.throwIfAborted();
        browser = await chromium.launch({ channel: "chrome", headless: false, timeout: 15_000 });
        abort.signal.throwIfAborted();
        const page = await browser.newPage();
        abort.signal.throwIfAborted();
        return await new Promise((resolve, reject) => {
            const abortCapture = () => reject(abort.signal.reason);
            abort.signal.addEventListener("abort", abortCapture, { once: true });
            page.once("close", cancel);
            page.on("response", (response) => {
                sessionFromResponse(response, page).then((session) => {
                    if (session) resolve(session);
                }).catch(() => {
                    // Closing a tab can invalidate an in-flight browser request.
                });
            });
            page.goto(playerURL, { waitUntil: "domcontentloaded" }).catch(reject);
        });
    } finally {
        clearTimeout(timer);
        process.stdin.removeListener("end", cancel);
        process.stdin.removeListener("error", cancel);
        process.stdin.pause();
        await browser?.close();
    }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    try {
        const session = await captureSession(process.argv[2]);
        process.stdout.write(JSON.stringify(session));
    } catch (error) {
        // The parent receives a status only. Browser errors can contain private URLs.
        process.exitCode = error === 2 || error === 3 ? error : 1;
    }
}

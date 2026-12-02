// Run with Playwright available on NODE_PATH; uses an isolated Brave profile and
// intercepted synthetic pages. No Google requests, accounts or live messages.
const { chromium } = require("playwright");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const root = path.resolve(__dirname, "../Sources/JottieUI/Resources/GoogleMeetCompanion");
const url = "https://meet.google.com/abc-defg-hij";
const sessionID = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA";
const attempt = "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB";
const notice = "👋 Jottie: local transcription.\n<plain text> & 🥨";

async function main() {
  const browser = await chromium.launch({
    executablePath: process.env.JOTTIE_TEST_BROWSER || "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    headless: true,
  });
  let passed = 0;
  try {
    async function scenario(name, options = {}) {
      const context = await browser.newContext();
      const page = await context.newPage();
      const requests = [];
      let reserved = false;
      await page.exposeFunction("mockNative", async request => {
        requests.push(request);
        if (request.operation === "peek") return reserved ? { status: "uncertain" } : { status: "ready", sessionID };
        if (request.operation === "claim") {
          reserved = true;
          if (options.stopAtClaim) await page.locator('[aria-label="Leave call"]').evaluate(element => element.remove());
          return { status: "reserved", sessionID, attempt, message: notice };
        }
        if (request.operation === "validate") {
          if (options.userEdits) await page.locator("textarea").fill("A human draft");
          return { status: options.cancel ? "inactive" : "send", sessionID, attempt,
                   validUntil: Date.now() + (options.expired ? -1000 : 1000) };
        }
        return { status: request.outcome };
      });
      await page.route("**/*", route => route.request().url() === url ? route.fulfill({
        contentType: "text/html", body: `<!doctype html><html lang="en"><body>
          ${options.prejoin ? "" : '<button aria-label="Leave call">Leave</button>'}
          <button aria-label="Chat with everyone">Chat</button>
          <section id="chat" ${options.closed ? "hidden" : ""}>
            <label>Message ${options.contenteditable ? '<div contenteditable="true" role="textbox" aria-label="Send a message"></div>' : '<textarea aria-label="Send a message"></textarea>'}</label>
            <button aria-label="Send message" ${options.disabled ? "disabled" : ""}>Send</button>
            <div id="messages"></div>
          </section>
          <button id="unrelated" aria-label="Send">Unrelated send</button>
        </body></html>`,
      }) : route.abort());
      await page.goto(url);
      await page.evaluate(({ draft, acknowledge }) => {
        window.clicks = 0;
        window.polls = [];
        window.setInterval = callback => window.polls.push(callback);
        window.chrome = { runtime: { sendMessage: request => window.mockNative(request) } };
        const input = document.querySelector("textarea, [contenteditable]");
        if (draft) input.value = draft;
        document.querySelector('[aria-label="Chat with everyone"]').onclick = () => document.querySelector("#chat").hidden = false;
        document.querySelector('[aria-label="Send message"]').onclick = () => {
          window.clicks++;
          if (!acknowledge) return;
          const element = document.createElement("div");
          element.dataset.messageId = "synthetic-" + window.clicks;
          element.textContent = "value" in input ? input.value : input.textContent;
          document.querySelector("#messages").append(element);
          if ("value" in input) input.value = ""; else input.textContent = "";
        };
        document.querySelector("#unrelated").onclick = () => { throw new Error("Unrelated Send clicked"); };
      }, { draft: options.draft, acknowledge: !options.uncertain });
      await page.addScriptTag({ path: path.join(root, "meet.js") });
      await page.evaluate(() => window.polls[0]());
      await page.evaluate(() => window.polls[0]()); // Duplicate poll must not resend.
      assert.equal(await page.evaluate(() => window.clicks), options.send ? 1 : 0, name);
      if (options.draft || options.userEdits) assert.equal(await page.locator("textarea").inputValue(), options.draft || "A human draft", name);
      if (options.prejoin || options.draft) assert.equal(requests.filter(r => r.operation === "claim").length, 0, name);
      if (options.send) assert.equal(requests.find(r => r.operation === "complete")?.outcome, options.uncertain ? "uncertain" : "sent", name);
      if (options.cancel || options.disabled || options.expired || options.stopAtClaim || options.userEdits) {
        assert.equal(requests.find(r => r.operation === "complete")?.outcome, "blocked", name);
      }
      await context.close();
      passed++; console.log("PASS " + name);
    }
    await scenario("send exact multiline Unicode notice once", { send: true });
    await scenario("open chat and use contenteditable composer", { send: true, closed: true, contenteditable: true });
    await scenario("preserve an existing draft", { draft: "My draft" });
    await scenario("pre-join page cannot request notice", { prejoin: true });
    await scenario("disabled chat send cannot click", { disabled: true });
    await scenario("recording stopped before final authorization", { cancel: true });
    await scenario("expired authorization cannot click", { expired: true });
    await scenario("leaving call after reservation prevents click", { stopAtClaim: true });
    await scenario("user editing during final check preserves draft", { userEdits: true });
    await scenario("unknown chat acknowledgment is never retried", { send: true, uncertain: true });

    let listener, calls = [];
    const sandbox = { URL, chrome: { runtime: { id: "synthetic-extension",
      onMessage: { addListener: callback => listener = callback },
      sendNativeMessage: (host, request, reply) => { calls.push({ host, request }); reply({ status: "ready" }); },
    } } };
    vm.runInNewContext(fs.readFileSync(path.join(root, "background.js"), "utf8"), sandbox);
    const sender = { id: "synthetic-extension", frameId: 0, tab: { id: 1 }, url };
    for (const invalid of [{ ...sender, frameId: 1 }, { ...sender, url: "https://evil.example/abc-defg-hij" }, { ...sender, id: "another-extension" }, { ...sender, tab: null }]) {
      assert.equal(listener({ operation: "peek" }, invalid, () => {}), false);
    }
    assert.equal(listener({ operation: "read_transcript" }, sender, () => {}), false);
    assert.equal(listener({ operation: "claim", sessionID: "malformed" }, sender, () => {}), false);
    assert.equal(calls.length, 0);
    assert.equal(listener({ operation: "claim", sessionID, url: "https://evil.example", transcript: "ignored" }, sender, () => {}), true);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].request.url, url);
    assert.deepEqual(Object.keys(calls[0].request).sort(), ["operation", "sessionID", "url"]);
    passed++; console.log("PASS background rejects foreign frames/origins and drops untrusted fields");

    async function embeddedScenario(name, { hidden = false, leave = false, standalone = false } = {}) {
      const context = await browser.newContext();
      const page = await context.newPage();
      const chatURL = "https://chat.google.com/embedded/synthetic-meeting";
      const native = [];
      let listener, reserved = false;
      const runtime = { id: "synthetic-extension", onMessage: { addListener: callback => listener = callback },
        sendNativeMessage: async (host, request, reply) => {
          native.push(request);
          if (request.operation === "peek") { reply({ status: reserved ? "uncertain" : "ready", sessionID }); return; }
          if (request.operation === "claim") {
            reserved = true;
            if (leave) await page.locator('[aria-label="Leave call"]').evaluate(element => element.remove());
            reply({ status: "reserved", sessionID, attempt, message: notice }); return;
          }
          if (request.operation === "validate") reply({ status: "send", sessionID, attempt, validUntil: Date.now() + 1000 });
          else reply({ status: request.outcome });
        },
      };
      vm.runInNewContext(fs.readFileSync(path.join(root, "background.js"), "utf8"), {
        URL, chrome: { runtime, tabs: { sendMessage: async (tabID, request, options, reply) => {
          const response = await page.evaluate(({ request, id }) => new Promise(resolve => {
            window.listeners[0](request, { id }, resolve);
          }), { request, id: runtime.id });
          reply(response);
        } } },
      });
      await context.exposeFunction("extensionMessage", (request, frameURL) => new Promise(resolve => {
        listener(request, { id: runtime.id, tab: { id: 1 }, url: frameURL, frameId: frameURL === chatURL ? (standalone ? 0 : 2) : 0 }, resolve);
      }));
      await context.addInitScript(() => {
        window.polls = []; window.listeners = []; window.clicks = 0;
        window.setInterval = callback => window.polls.push(callback);
        window.chrome = { runtime: { id: "synthetic-extension", onMessage: { addListener: listener => window.listeners.push(listener) },
          sendMessage: request => window.extensionMessage(request, location.href) } };
      });
      await page.route("**/*", route => {
        if (route.request().url() === url) return route.fulfill({ contentType: "text/html", body:
          `<button aria-label="Leave call">Leave</button><iframe src="${chatURL}" ${hidden ? "hidden" : ""}></iframe>` });
        if (route.request().url() === chatURL) return route.fulfill({ contentType: "text/html", body:
          '<section><div role="textbox" contenteditable="true" aria-label="Message everyone"></div><div role="button" aria-label="Send message (Enter)">Send</div><div id="messages"></div></section>' });
        return route.abort();
      });
      await page.goto(standalone ? chatURL : url);
      await page.addScriptTag({ path: path.join(root, "meet.js") });
      const frame = standalone ? page.mainFrame() : page.frames().find(frame => frame.url() === chatURL);
      assert.ok(frame);
      if (!standalone) await frame.addScriptTag({ path: path.join(root, "meet.js") });
      await frame.evaluate(() => {
        const input = document.querySelector('[role="textbox"]');
        document.querySelector('[role="button"]').onclick = () => {
          window.clicks++;
          const message = document.createElement("div"); message.dataset.messageId = "embedded-message";
          message.textContent = input.textContent; document.querySelector("#messages").append(message); input.textContent = "";
        };
      });
      if (standalone) assert.equal(await frame.evaluate(() => window.polls.length), 0);
      else {
        await frame.evaluate(() => window.polls[0]());
        await frame.evaluate(() => window.polls[0]());
        assert.equal(await frame.evaluate(() => window.clicks), hidden || leave ? 0 : 1, name);
      }
      if (hidden || standalone) assert.equal(native.length, 0, name);
      else {
        assert.ok(native.every(request => request.url === url), name);
        if (!leave) assert.equal(native.find(request => request.operation === "complete")?.outcome, "sent", name);
        else assert.equal(native.filter(request => request.operation === "validate").length, 0, name);
      }
      await context.close(); passed++; console.log("PASS " + name);
    }
    await embeddedScenario("embedded Google Chat sends only through verified parent Meet call");
    await embeddedScenario("hidden embedded chat cannot request a notice", { hidden: true });
    await embeddedScenario("leaving parent call cancels embedded chat authorization", { leave: true });
    await embeddedScenario("standalone Google Chat never requests a recording notice", { standalone: true });
    console.log(`${passed} synthetic Brave companion checks passed.`);
  } finally { await browser.close(); }
}
main().catch(error => { console.error(error); process.exitCode = 1; });

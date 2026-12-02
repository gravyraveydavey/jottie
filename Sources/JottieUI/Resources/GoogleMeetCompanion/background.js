"use strict";

// No external messaging, page-injected scripts, cookies, tokens or network calls.
// An embedded Chat composer must obtain a fresh joined-call check from this
// extension's top-level Meet script. Standalone Chat and foreign frames fail closed.
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  let url;
  try { url = new URL(sender.url); } catch { return false; }
  const direct = sender.frameId === 0 && url.origin === "https://meet.google.com" && /^\/[a-z]{3}-[a-z]{4}-[a-z]{3}$/.test(url.pathname);
  const embedded = sender.frameId > 0 && url.origin === "https://chat.google.com";
  if (sender.id !== chrome.runtime.id || !sender.tab || (!direct && !embedded) ||
      !["peek", "claim", "validate", "complete"].includes(message?.operation)) return false;
  const request = { operation: message.operation };
  for (const key of ["sessionID", "attempt"]) {
    if (message[key] !== undefined) {
      if (typeof message[key] !== "string" || !/^[A-Fa-f0-9-]{36}$/.test(message[key])) return false;
      request[key] = message[key];
    }
  }
  if (message.operation === "complete") {
    if (!["sent", "uncertain", "blocked"].includes(message.outcome)) return false;
    request.outcome = message.outcome;
  }
  const forward = target => {
    request.url = target.origin + target.pathname;
    chrome.runtime.sendNativeMessage("com.jottie.google_meet", request, response => {
      if (chrome.runtime.lastError) reply({ status: "unavailable" });
      else reply(response ?? { status: "unavailable" });
    });
  };
  if (direct) forward(url);
  else chrome.tabs.sendMessage(sender.tab.id, { operation: "meet-probe", frameURL: sender.url }, { frameId: 0 }, call => {
    if (chrome.runtime.lastError || (!call?.joined || !call?.embedded)) { reply({ status: "inactive" }); return; }
    let target;
    try { target = new URL(call.url); } catch { reply({ status: "inactive" }); return; }
    if (target.origin !== "https://meet.google.com" || !/^\/[a-z]{3}-[a-z]{4}-[a-z]{3}$/.test(target.pathname)) {
      reply({ status: "inactive" }); return;
    }
    forward(target);
  });
  return true;
});

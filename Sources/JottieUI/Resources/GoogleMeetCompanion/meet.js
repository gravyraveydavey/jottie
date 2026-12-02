"use strict";

// Google has no public Meet chat-send API. Use only recognizable, visible chat
// controls, and fail closed when Meet changes. Never inspect or forward chat history.
(() => {
  let embeddedChat = false;
  try {
    embeddedChat = location.origin === "https://chat.google.com" && window.top !== window &&
      new URL(document.referrer).origin === "https://meet.google.com";
  } catch {}
  if (location.origin !== "https://meet.google.com" && !embeddedChat) return;
  if (!embeddedChat && window.top !== window) return;
  let busy = false;
  const finished = new Set();
  const visible = element => {
    const rect = element.getBoundingClientRect();
    const style = getComputedStyle(element);
    return element.getClientRects().length > 0 && rect.width > 0 && rect.height > 0 &&
      style.visibility !== "hidden" && style.visibility !== "collapse" && style.opacity !== "0";
  };
  const unique = selector => {
    const elements = [...document.querySelectorAll(selector)].filter(visible);
    return elements.length === 1 ? elements[0] : null;
  };
  const joined = () => embeddedChat || unique('button[aria-label="Leave call"], button[aria-label="Leave meeting"]') !== null;
  // The background rechecks this top-level call for every embedded-chat request.
  if (!embeddedChat) chrome.runtime.onMessage?.addListener((request, sender, reply) => {
    if (sender.id === chrome.runtime.id && request?.operation === "meet-probe") {
      const frames = [...document.querySelectorAll("iframe")].filter(frame =>
        visible(frame) && frame.src === request.frameURL);
      reply({ joined: joined(), url: location.href, embedded: frames.length === 1 });
    }
  });
  const composer = () => unique('textarea[aria-label="Send a message"], textarea[aria-label="Send a message to everyone"], [contenteditable="true"][role="textbox"][aria-label="Send a message"], [contenteditable="true"][role="textbox"][aria-label="Send a message to everyone"]' +
    (embeddedChat ? ', [contenteditable="true"][role="textbox"][aria-label="Message"], [contenteditable="true"][role="textbox"][aria-label^="Message "]' : ""));
  const sendButton = input => {
    let container = input.parentElement;
    for (let depth = 0; container && depth < 4; depth++, container = container.parentElement) {
      const buttons = [...container.querySelectorAll(':is(button, [role="button"]):is([aria-label="Send a message"], [aria-label="Send message"], [aria-label="Send"], [aria-label="Send message (Enter)"], [aria-label="Send (Enter)"])')].filter(visible);
      if (buttons.length > 1) return null;
      if (buttons.length === 1) return buttons[0];
    }
    return null;
  };
  let lastTyping = 0;
  for (const name of ["input", "compositionstart", "keydown"]) {
    document.addEventListener(name, event => { if (event.isTrusted) lastTyping = Date.now(); }, true);
  }
  const text = element => "value" in element ? element.value : element.textContent;
  const setText = (element, value) => {
    // Text only: no innerHTML, injected page code, eval or synthetic Enter.
    if (element instanceof HTMLTextAreaElement) {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set.call(element, value);
    } else element.textContent = value;
    element.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertText", data: value }));
  };
  const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
  const ask = message => chrome.runtime.sendMessage(message);
  const messageNodes = () => [...document.querySelectorAll("[data-message-id]")];

  async function poll() {
    if (busy || !joined() || (!embeddedChat && !/^\/[a-z]{3}-[a-z]{4}-[a-z]{3}$/.test(location.pathname))) return;
    busy = true;
    let claim, input, drafted = false, clicked = false, userEdited = false;
    try {
      const ready = await ask({ operation: "peek" });
      if (ready?.status !== "ready" || finished.has(ready.sessionID)) return;
      const callURL = location.href;
      if (!joined()) return;
      if (!composer()) {
        if (embeddedChat) return;
        const chat = unique('button[aria-label="Chat with everyone"], button[aria-label="In-call messages"]');
        if (!chat || chat.disabled) return;
        chat.click();
        await pause(300);
      }
      input = composer();
      // Preserve drafts, active typing and IME composition. Never use a generic
      // textbox or the first Send button elsewhere in the page.
      if (!input || input.disabled || input.getAttribute("aria-disabled") === "true" || text(input) !== "" || Date.now() - lastTyping < 5_000) return;
      if (callURL !== location.href || !joined()) return;
      claim = await ask({ operation: "claim", sessionID: ready.sessionID });
      if (claim?.status !== "reserved") return;
      finished.add(claim.sessionID);
      if (typeof claim.message !== "string" || !claim.message.trim() || !joined() || composer() !== input || text(input) !== "" || Date.now() - lastTyping < 5_000) return;
      const edited = event => { if (event.isTrusted) userEdited = true; };
      input.addEventListener("input", edited);
      input.addEventListener("compositionstart", edited);
      try {
        setText(input, claim.message); drafted = true;
        await pause(100);
        const button = sendButton(input);
        if (!button || button.disabled || button.getAttribute("aria-disabled") === "true") return;
        const permission = await ask({ operation: "validate", sessionID: claim.sessionID, attempt: claim.attempt });
        if (permission?.status !== "send" || !Number.isFinite(permission.validUntil) || Date.now() > permission.validUntil || permission.sessionID !== claim.sessionID || permission.attempt !== claim.attempt ||
            callURL !== location.href || !joined() || composer() !== input || sendButton(input) !== button ||
            userEdited || Date.now() - lastTyping < 5_000 || text(input) !== claim.message || button.disabled || button.getAttribute("aria-disabled") === "true") return;
        const before = new Set(messageNodes().map(element => element.getAttribute("data-message-id")));
        clicked = true; // Any exception/unknown result from here must retain the reservation.
        button.click();
        let confirmed = false;
        for (let i = 0; i < 20; i++) {
          await pause(200);
          if (location.href !== callURL) break;
          confirmed = text(input) === "" && messageNodes().some(element =>
            !before.has(element.getAttribute("data-message-id")) &&
            [element, ...element.querySelectorAll("*")].some(node => node.textContent === claim.message));
          if (confirmed) break;
        }
        await ask({ operation: "complete", sessionID: claim.sessionID, attempt: claim.attempt, outcome: confirmed ? "sent" : "uncertain" });
      } finally {
        input.removeEventListener("input", edited);
        input.removeEventListener("compositionstart", edited);
      }
    } catch {
      // No automatic retry after a reservation, including a disconnected host.
    } finally {
      if (claim?.status === "reserved" && !clicked) {
        try {
          if (drafted && !userEdited && input?.isConnected && text(input) === claim.message) setText(input, "");
        } catch {}
        try { await ask({ operation: "complete", sessionID: claim.sessionID, attempt: claim.attempt, outcome: "blocked" }); } catch {}
      }
      busy = false;
    }
  }
  setInterval(poll, 2_000);
})();

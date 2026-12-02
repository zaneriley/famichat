// Reads the chat page as data, for the agent walkthrough.
// Run it inside a playwright-cli session, and pipe the output to history.js:
//   playwright-cli -s=A --raw run-code --filename=verification/walkthrough/read-view.js \
//     | node verification/walkthrough/history.js "$H" view A
// The agent does not copy what it sees by hand; this script reads the page.
// Same selectors as verification/reliable-send/browser/driver.js.
async (page) => {
  return await page.evaluate(() => {
    const text = (el) => (el.querySelector(".ac-chat-bubble")?.innerText || "").trim();
    const rows = [...document.querySelectorAll("#messages-list [data-role=message]")]
      .filter((el) => !el.classList.contains("self-center"));
    const sent = rows.map((el) => ({ mine: el.classList.contains("self-end"), text: text(el), state: "sent",
      ...(el.dataset.clientId ? { client_id: el.dataset.clientId } : {}) }));
    const outbox = [...document.querySelectorAll("#outbox [data-client-id]")]
      .map((el) => ({ mine: true, text: text(el), state: el.dataset.sendState, client_id: el.dataset.clientId }));
    const state = document.querySelector("[data-channel-state]")?.dataset.channelState;
    return { url: location.pathname, composer: document.querySelector("#message-input")?.value ?? null,
      joined: state === "joined", items: [...sent, ...outbox] };
  });
}

// Observe the existing two-person, single-chat fixtures. Only the posts
// and the recipient's opened messages are real. Simulate a second, offline
// device for B. Nothing goes to a notification service.
const assert = require("node:assert/strict");
const { simulate } = require("./decision");

function observe(a, b) {
  const posts = [];
  const listeners = [a, b].map((page) => {
    function record(response) {
      const request = response.request();
      if (request.method() !== "POST" || !response.url().endsWith("/messages"))
        return;
      const { kind, follows, client_message_id } = request.postDataJSON();
      posts.push({
        chat: "family",
        sender: page === a ? "A" : "B",
        status: response.status(),
        kind,
        id: client_message_id,
        follows: Boolean(follows),
      });
    }
    page.on("response", record);
    return () => page.off("response", record);
  });

  return async function verify({ retry }) {
    listeners.forEach((stop) => stop());
    assert.ok(
      posts.some((p) => p.status === 413),
      "missing refused send",
    );
    if (retry) {
      assert.ok(
        posts.some(
          (p) =>
            p.status === 200 &&
            p.kind === "application" &&
            posts.some((q) => q.status === 201 && q.id === p.id),
        ),
        "missing duplicate POST",
      );
    } else {
      assert.ok(
        posts.some((p) => p.follows && p.status === 201),
        "missing multipart media",
      );
    }

    // Independent expectation from B's decrypted history. Count each row
    // once, including items outside the viewport. Never copy message text.
    const expected = await b
      .locator('#messages-list [data-side="incoming"][data-client-id]')
      .evaluateAll((rows) =>
        rows
          .filter(
            (row) =>
              !row.closest("[hidden]") &&
              row.querySelector("[data-encrypted-seq][data-filled]"),
          )
          .map((row) => row.dataset.clientId),
      );
    assert.ok(expected.length > 0);
    const recipient = {
      chat: "family",
      person: "B",
      device: "phone",
      optedIn: true,
      deviceActive: true,
      joinedByEntry: true,
      memberNow: true,
      messagePresent: true,
      unexpired: true,
      muted: false,
      onlineHere: false,
    };
    const active = { ...recipient, device: "desktop", onlineHere: true };
    const admit = simulate({ requireHint: false });
    const alerts = [];
    for (const post of posts) {
      if (post.kind === "application")
        assert.ok(post.id, "missing application ID");
      assert.equal(admit(post, active), undefined);
      const dispatch = admit(post, recipient);
      if (dispatch?.(recipient)) alerts.push(post.id);
    }
    assert.deepEqual(alerts.sort(), expected.sort());
    console.log(
      `ok   simulated alerts match all ${alerts.length} visible incoming messages, none on the active device`,
    );
  };
}

module.exports = { observe };

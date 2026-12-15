// In-memory experiment for ADR 016. No subscriptions, persistence or push API.
// The baseline considers every otherwise eligible application post.
// The alternative takes a simulated hint. Neither changes a Phoenix request.
// Re-evaluate the current membership interval against this entry, including
// after leaving and rejoining (Membership.reads?/3).
function accessible(post, target) {
  return (
    post.chat === target.chat &&
    target.deviceActive === true &&
    target.joinedByEntry === true &&
    target.memberNow === true &&
    target.messagePresent === true &&
    target.unexpired === true
  );
}

function allowed(post, target) {
  return (
    accessible(post, target) &&
    post.sender !== target.person &&
    target.optedIn === true &&
    target.muted === false &&
    target.onlineHere === false
  );
}

function simulate({ requireHint }) {
  const seen = new Set();
  return function admit(post, target, hint) {
    // A repeat (200) may arrive before the original response. Only the
    // committed append (201) gets a decision, even when it stays quiet.
    if (post.status !== 201 || post.kind !== "application" || post.follows)
      return;
    const { person, device } = target;
    const key = JSON.stringify([post.chat, post.id, person, device]);
    if (seen.has(key)) return;
    seen.add(key);
    if ((requireHint && hint !== true) || !allowed(post, target)) return;

    let pending = true;
    return function dispatch(current) {
      if (!pending) return;
      pending = false;
      if (
        current.person !== person ||
        current.device !== device ||
        !allowed(post, current)
      )
        return;
      return { title: "FamiChat", body: "New message" };
    };
  };
}

// Test-only lookup after a tap. The original destination is kept separate
// from the generic banner. No fallback to the chat currently on screen.
function resolveTap(post, original, current) {
  if (
    current.person !== original.person ||
    current.device !== original.device ||
    current.id !== post.id ||
    !accessible(post, current)
  )
    return;
  return { chat: post.chat, id: post.id };
}

module.exports = { simulate, resolveTap };

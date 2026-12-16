const DRAFT_PREFIX = "famichat:draft:";

// A peer tab can reach sign-in without clicking the sign-out button.
export function clearChatDrafts(prefix = DRAFT_PREFIX) {
  try {
    for (const name of Object.keys(sessionStorage)) {
      if (name.startsWith(prefix)) sessionStorage.removeItem(name);
    }
  } catch {
    // Signing out must still work with blocked storage.
  }
}

// Only move text into this tab's session when leaving the conversation.
// Reading it back consumes the copy. No network or per-keystroke writes.
export function chatDraft(root) {
  const input = root.querySelector("#message-input");
  const { userId, deviceId, conversationId } = root.dataset;
  if (!input || !userId || !deviceId || !conversationId) return;
  const prefix = `${DRAFT_PREFIX}${userId}:${deviceId}:`;
  const key =
    prefix +
    [root.dataset.login, root.dataset.familyId, conversationId].join(":");
  let leaving = false;
  const save = () => {
    if (leaving) return;
    try {
      if (input.value) sessionStorage.setItem(key, input.value);
      else sessionStorage.removeItem(key);
    } catch {
      // The field remains usable with blocked or full storage.
    }
  };
  const restore = () => {
    try {
      const text = sessionStorage.getItem(key);
      if (text !== null) {
        input.value = text;
        sessionStorage.removeItem(key);
      }
    } catch {
      // Browsers can block session storage altogether.
    }
  };
  const clear = () => {
    leaving = true;
    clearChatDrafts(prefix);
  };
  const signOut = (event) => {
    if (event.target.closest('[phx-click="sign-out"]')) clear();
  };
  restore();
  window.addEventListener("pagehide", save);
  root.addEventListener("click", signOut);
  const destroy = () => {
    window.removeEventListener("pagehide", save);
    root.removeEventListener("click", signOut);
  };
  return {
    save,
    clear,
    destroy,
    leave() {
      save();
      input.value = "";
      destroy();
    },
  };
}

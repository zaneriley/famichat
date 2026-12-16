import { openStore } from "../encrypted_chat";

// A tab waiting for the lock sends the cookie that the previous tab installed.
// The browser sends the protected cookie itself. No bearer token enters JS.
async function request(root, check, signal) {
  const response = await fetch(root.dataset.resume, {
    method: "POST",
    mode: "same-origin",
    redirect: "error",
    cache: "no-store",
    headers: {
      "content-type": "application/json",
      "x-csrf-token": document.querySelector('meta[name="csrf-token"]').content,
    },
    body: JSON.stringify({ login: root.dataset.login, check }),
    signal,
  });
  return response.status;
}

export async function resume(root, signal) {
  const store = await openStore();
  let saved;
  try {
    saved = await store.get(`famichat:core:${root.dataset.deviceId}`);
  } finally {
    store.close();
  }
  // Installation may copy Safari's cookies without its local keys. Never
  // consume the credential that the approving browser still needs.
  if (!saved) return "missing";

  return navigator.locks.request("famichat:session", { signal }, async () => {
    if (signal.aborted) return "failed";
    let status;
    try {
      status = await request(root, "renew", signal);
    } catch {
      // A lost response might already have rotated. Only check for a
      // successor. Never automatically retry with a spent credential.
      if (signal.aborted) return "failed";
      status = await request(root, "only", signal);
    }
    if (status === 204) return "resume";
    if (status === 401) return "login";
    return "failed";
  });
}

const SessionResume = {
  mounted() {
    const root = this.el;
    this.controller = new AbortController();
    const signal = this.controller.signal;
    const timer = setTimeout(() => {
      root.dataset.entry = "failed";
      this.controller.abort();
    }, 15000);
    this.timer = timer;
    const finish = (state) => {
      clearTimeout(timer);
      if (signal.aborted || !root.isConnected) return;
      if (state === "login") location.replace(root.dataset.signIn);
      else if (state === "resume") {
        // Bound reloads even when the browser refuses to save a new cookie.
        history.replaceState({ ...history.state, renewing: true }, "");
        location.reload();
      } else root.dataset.entry = state;
    };
    if (history.state?.renewing) finish("failed");
    else resume(root, signal).then(finish, () => finish("failed"));
  },
  destroyed() {
    clearTimeout(this.timer);
    this.controller.abort();
  },
};

export default SessionResume;

import { afterEach, expect, it, vi } from "vitest";
import { prepare, upload } from "../../js/attachments";
import { startEncryptedChat } from "../../js/encrypted_chat";

vi.mock("../../js/attachments", async (importOriginal) => ({
  ...(await importOriginal()),
  prepare: vi.fn(),
  upload: vi.fn(),
}));
vi.mock("../../js/player", () => ({ playWorker: () => {} }));
vi.mock("../../wasm/core/famichat_mls_core.js", () => ({
  default: async () => {},
}));
// The page seals with WebCrypto under the core's rules (js/seal.js).
vi.mock("../../js/seal", () => ({
  sealFile: async (_core, bytes) => ({
    blob: bytes,
    key: new Uint8Array(32),
    sha256: new Uint8Array(32),
    size: bytes.length,
  }),
}));

afterEach(() => {
  vi.unstubAllGlobals();
  vi.clearAllMocks();
});

// Exercise the page's sender, including saved envelopes and acknowledgement.
// Stand in for the leader tab and count uploads independently of messages.
it.each([
  ["inline", "parent", 0],
  ["inline", "display", 1],
  ["inline", "file", 2],
  ["display", "parent", 1],
  ["display", "file", 2],
  ["single", "parent", 1],
])(
  "retries a %s photo after the %s post fails without reuploading (ATT-03, MSG-02)",
  async (kind, failAt, uploadedBeforeFailure) => {
    const posted = [];
    let fail = true;
    vi.stubGlobal("navigator", {
      locks: { request: () => new Promise(() => {}) },
    });
    vi.stubGlobal("Worker", undefined);
    vi.stubGlobal("indexedDB", undefined);
    vi.stubGlobal(
      "BroadcastChannel",
      class extends EventTarget {
        postMessage(request) {
          if (!request.clientMessageId) return;
          posted.push(request);
          const part = request.attachment
            ? "parent"
            : request.follow.display
              ? "display"
              : "file";
          const reject = fail && part === failAt;
          if (reject) fail = false;
          queueMicrotask(() =>
            this.dispatchEvent(
              new MessageEvent("message", {
                data: {
                  type: reject ? "rejected" : "accepted",
                  reason: "interrupted",
                  clientMessageId: request.clientMessageId,
                  conversationId: request.conversationId,
                },
              }),
            ),
          );
        }
      },
    );
    const photo = {
      name: "photo.jpg",
      mime: "image/jpeg",
      width: 3000,
      height: 2000,
      bytes: new Uint8Array([1, 2, 3]),
      inline: new Uint8Array([9]),
      preview: new Uint8Array([4]),
      display: {
        bytes: new Uint8Array([5, 6]),
        mime: "image/jpeg",
        width: 1200,
        height: 800,
      },
    };
    if (kind !== "inline") photo.inline = new Uint8Array();
    if (kind === "single") photo.display = null;
    prepare.mockResolvedValue(photo);
    let reservations = 0;
    upload.mockImplementation(async () => `blob-${++reservations}`);
    const chat = await startEncryptedChat({
      conversationId: "room",
      deviceId: "phone",
      rejected: vi.fn(),
    });
    const send = () =>
      chat.sendFile("parent", new File([photo.bytes], photo.name), "caption");
    await expect(send()).rejects.toThrow("interrupted");
    const first = posted.splice(0);
    expect(reservations).toBe(uploadedBeforeFailure);
    const announced = vi.fn();
    await chat.sendFile(
      "parent",
      new File([photo.bytes], photo.name),
      "caption",
      announced,
    );
    expect(announced).toHaveBeenCalledOnce();
    expect(posted.slice(0, first.length)).toEqual(first);
    const sizes = upload.mock.calls.map(([, , bytes]) => bytes.length);
    if (kind === "single") {
      expect(posted).toHaveLength(1);
      expect(sizes).toEqual([3]);
    } else {
      expect(posted).toHaveLength(kind === "inline" ? 3 : 2);
      const display =
        kind === "inline"
          ? posted[1].follow.display
          : posted[0].attachment.display;
      expect(display.blob).toBe("blob-1");
      expect(posted.at(-1).follow.file.blob).toBe("blob-2");
      expect(sizes).toEqual([2, 3]);
    }
    if (failAt === "file" || kind === "single")
      expect(prepare).toHaveBeenCalledOnce();
  },
);

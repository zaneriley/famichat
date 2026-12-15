import { describe, expect, it } from "vitest";
import { PhotoGallery, photoRuns } from "../../js/photo_gallery";

function chat(...types) {
  const root = document.createElement("div");
  root.dataset.appearance = "plain";
  root.innerHTML =
    '<div id="attach-status"></div><div id="messages-list"></div>';
  const list = root.lastElementChild;
  for (const type of types) {
    const row = document.createElement("div");
    row.className = "ac-chat-item";
    if (type === "sender" || type === "boundary" || type === "day")
      row.dataset.groupStart = "";
    if (type === "follow" || type === "boundary") row.hidden = true;
    const slot = document.createElement("span");
    slot.dataset.filled = "1";
    if (!["follow", "boundary", "text"].includes(type)) {
      slot.innerHTML =
        '<img data-attachment-picture class="ac-attachment-picture" alt="Photo">';
      if (type === "movie") slot.firstElementChild.dataset.movie = "";
      if (type === "caption")
        slot.insertAdjacentHTML(
          "beforeend",
          '<span data-attachment-caption class="ac-attachment-caption">Words</span>',
        );
      if (type === "day")
        row.innerHTML = '<span class="ac-chat-day">Today</span>';
    }
    row.append(slot);
    list.append(row);
  }
  return { root, list };
}

describe("conversation photos", () => {
  it("preserves media boundaries without presentation classes", () => {
    const { list } = chat(
      "photo",
      "photo",
      "caption",
      "photo",
      "day",
      "photo",
      "movie",
      "photo",
    );
    for (const element of list.querySelectorAll("[class]"))
      element.removeAttribute("class");
    expect(photoRuns(list).map((run) => run.length)).toEqual([2, 2, 2, 1]);
  });

  it("ignores hidden delivery parts within a sender group", () => {
    const { list } = chat("caption", "follow", "photo", "photo");
    expect(photoRuns(list).map((run) => run.length)).toEqual([3]);
  });

  it.each(["sender", "day", "caption", "movie", "text", "boundary"])(
    "starts over at a %s",
    (type) => {
      const { list } = chat("photo", "photo", type, "photo");
      const last = ["movie", "text", "boundary"].includes(type) ? 1 : 2;
      expect(photoRuns(list).map((run) => run.length)).toEqual([2, last]);
    },
  );

  it("appends a photo without replacing a held stack or changing the swipe destination", async () => {
    const { root, list } = chat("photo", "photo");
    document.body.append(root);
    const gallery = new PhotoGallery(root);
    try {
      const held = root.querySelector(".ac-slides");
      const front = held.firstElementChild;
      const event = {
        isPrimary: true,
        pointerId: 2,
        button: 0,
        clientY: 0,
        clientX: 0,
        timeStamp: 0,
      };
      held.setPointerCapture = () => {};
      held.onpointerdown(event);
      held.onpointermove({ ...event, clientX: 80, timeStamp: 120 });
      list.append(chat("photo").list.firstElementChild);
      await Promise.resolve();
      expect(held.firstElementChild).toBe(front);
      expect(root.querySelector(".ac-slides")).toBe(held);
      expect(held.children).toHaveLength(3);
      held.onpointerup({
        ...event,
        clientX: 80,
        timeStamp: 150,
        type: "pointerup",
      });
      expect(held.children[1].dataset.depth).toBe("0");
      expect(root.querySelector(".ac-photo-count").textContent).toBe("2 / 3");
    } finally {
      gallery.destroy();
      root.remove();
    }
  });

  it("splits and rejoins a photo stack as a caption changes", async () => {
    const { root, list } = chat("photo", "photo");
    document.body.append(root);
    const gallery = new PhotoGallery(root);
    try {
      const slot = list.lastElementChild.querySelector("[data-filled]");
      const caption = document.createElement("span");
      caption.dataset.attachmentCaption = "";
      caption.textContent = "Beach";
      slot.append(caption);
      await Promise.resolve();
      expect(root.querySelector(".ac-stack")).toBeNull();
      caption.remove();
      await Promise.resolve();
      expect(root.querySelectorAll(".ac-slide")).toHaveLength(2);
    } finally {
      gallery.destroy();
      root.remove();
    }
  });

  it("restores individual photos after a removal, even across a late follow", async () => {
    const { root, list } = chat("photo", "text", "photo");
    document.body.append(root);
    const gallery = new PhotoGallery(root);
    try {
      expect(root.querySelector(".ac-stack")).toBeNull();
      list.children[1].hidden = true;
      await Promise.resolve();
      expect(root.querySelectorAll(".ac-slide")).toHaveLength(2);
      expect(list.lastElementChild.hasAttribute("data-buried")).toBe(true);
      list.firstElementChild.remove();
      await Promise.resolve();
      expect(list.lastElementChild.hasAttribute("data-buried")).toBe(false);
      expect(root.querySelectorAll(".ac-photo-trigger")).toHaveLength(1);
    } finally {
      gallery.destroy();
      root.remove();
    }
  });

  it("merges two stacks after intervening text disappears and releases rows on teardown", async () => {
    const { root, list } = chat("photo", "photo", "text", "photo", "photo");
    document.body.append(root);
    const gallery = new PhotoGallery(root);
    try {
      expect(root.querySelectorAll(".ac-stack")).toHaveLength(2);
      list.children[2].remove();
      await Promise.resolve();
      expect(root.querySelectorAll(".ac-stack")).toHaveLength(1);
      expect(root.querySelectorAll("[data-buried]")).toHaveLength(3);
    } finally {
      gallery.destroy();
      root.remove();
    }
    expect(root.querySelector("[data-buried]")).toBeNull();
    expect(root.querySelectorAll(".ac-attachment-picture")).toHaveLength(4);
  });
});

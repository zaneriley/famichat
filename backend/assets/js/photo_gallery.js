/*! PhotoSwipe
The MIT License (MIT)

Copyright (c) 2014-2022 Dmitry Semenov, https://dimsemenov.com

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
*/
import PhotoSwipe from "photoswipe";
import { bindStack } from "./photo_stack";

const picture = "img[data-attachment-picture]:not([data-movie])";
const rowSelector = "#messages-list > *";

function create(tag, className) {
  const el = document.createElement(tag);
  el.className = className;
  if (tag === "button") el.type = "button";
  return el;
}

function appendSlide(stack, img) {
  const slide = create("button", "ac-slide");
  slide.setAttribute("aria-haspopup", "dialog");
  const copy = create("img", "ac-snapshot");
  copy.alt = img.alt;
  copy.src = img.src;
  copy.draggable = false;
  stack.copies.push(copy);
  slide.append(copy);
  stack.track.append(slide);
}

// Only adjacent pictures from one sender can share a stack. A caption
// belongs to the first photo. A second caption starts another stack.
export function photoRuns(list) {
  const runs = [];
  let run;
  for (const row of list.children) {
    // LiveView marks sender changes, pauses and day boundaries.
    if (row.hasAttribute("data-group-start")) run = null;
    if (row.hidden) continue;
    const img = row.querySelector(picture);
    if (!img || row.querySelector("[data-attachment-caption]")) run = null;
    if (!img) continue;
    if (!run) {
      run = [];
      runs.push(run);
    }
    run.push(img);
  }
  return runs;
}

function canMove(root) {
  return (
    root.dataset.appearance !== "plain" &&
    window.matchMedia(
      "(prefers-reduced-motion:no-preference) and (forced-colors:none)",
    ).matches
  );
}

// Keep the stream nodes in their original order. A stack is only a view
// over those rows, so an unsend, replacement or follow can dissolve it.
export class PhotoGallery {
  constructor(root) {
    this.root = root;
    this.list = root.querySelector("#messages-list");
    this.labels = root.querySelector("#attach-status").dataset;
    this.stacks = new Map();
    this.onClick = (event) => {
      if (
        event.defaultPrevented ||
        event.altKey ||
        event.metaKey ||
        event.ctrlKey ||
        event.shiftKey
      )
        return;
      const control = event.target.closest(
        ".ac-photo-trigger, .ac-review, .ac-slide",
      );
      const img = control?.querySelector("img");
      if (!img) return;
      event.preventDefault();
      if (!img.naturalWidth) return;
      const group =
        control.closest(".ac-stack") ??
        (control.matches(".ac-review")
          ? root.querySelector("#attach-status")
          : control);
      const images = [...group.querySelectorAll("img")].filter(
        (el) => el.naturalWidth && !el.closest("button:disabled"),
      );
      this.open(images, img);
    };
    root.addEventListener("click", this.onClick);
    this.observer = new MutationObserver((records) => {
      if (
        !records.some(
          (r) =>
            (r.type === "attributes" && r.target.matches(rowSelector)) ||
            r.target.matches?.("[data-attachment-caption]") ||
            (r.target === this.list &&
              (r.removedNodes.length || r.nextSibling)) ||
            [...r.addedNodes, ...r.removedNodes].some(
              (n) =>
                n.nodeType === 1 &&
                (n.matches(picture) ||
                  n.querySelector(picture) ||
                  n.matches("[data-buried], [data-attachment-caption]")),
            ),
        )
      )
        return;
      this.refresh();
    });
    this.observer.observe(this.list, {
      childList: true,
      subtree: true,
      attributeFilter: ["hidden", "data-group-start"],
    });
    this.refresh(false);
  }

  refresh(animate = true) {
    const runs = photoRuns(this.list);
    const retained = new Set(
      runs
        .filter((run) => run.length > 1)
        .map((run) => run[0].closest("[data-filled]")),
    );
    for (const first of this.stacks.keys())
      if (!retained.has(first)) this.removeStack(first);
    for (const images of runs) {
      for (const img of images) {
        if (img.parentElement.matches(".ac-photo-trigger")) continue;
        const slot = img.closest("[data-filled]");
        const side = slot.closest("[data-side]")?.dataset.side;
        const caption = slot.querySelector("[data-attachment-caption]");
        if (caption && side)
          caption.classList.add("ac-chat-bubble", `ac-chat-bubble-${side}`);
        let trigger = img.closest("a");
        if (!trigger) {
          trigger = create("button", "ac-photo-trigger");
          img.replaceWith(trigger);
          trigger.append(img);
        }
        trigger.classList.add("ac-photo-trigger");
        trigger.setAttribute("aria-haspopup", "dialog");
      }
      if (images.length < 2) continue;
      const first = images[0].closest("[data-filled]");

      const old = this.stacks.get(first);
      if (
        old?.el.isConnected &&
        old.images.length <= images.length &&
        old.rows.every((row, i) => row === images[i + 1].closest(rowSelector))
      ) {
        // A download can replace its source image mid-drag. Keep the
        // buttons, animation timelines and pointer capture on the same rows.
        for (const [i, img] of images.entries()) {
          if (old.images[i] === img) continue;
          if (i >= old.images.length) {
            const row = img.closest(rowSelector);
            row.dataset.buried = "";
            old.rows.push(row);
            appendSlide(old, img);
            continue;
          }
          const copy = old.copies[i];
          copy.alt = img.alt;
          copy.src = img.src;
        }
        if (images.length > old.images.length)
          old.grow(
            animate && !this.root.querySelector("[data-reading-history]"),
          );
        old.images = images;
        continue;
      }
      const current = old?.index ?? 0;
      const focused = old?.el.contains(document.activeElement);
      this.removeStack(first);
      this.stack(first, images, Math.min(current, images.length - 1));
      const stack = this.stacks.get(first);
      if (focused)
        stack.el.querySelector('[tabindex="0"]').focus({ preventScroll: true });
      if (
        (!old || images.length > old.images.length) &&
        !this.root.querySelector("[data-reading-history]") &&
        animate
      )
        stack.el.dataset.grew = "";
    }
    if (this.viewer?.options.dataSource.some((item) => !item.slot.isConnected))
      this.viewer.close();
    else this.syncViewer?.();
  }

  removeStack(first) {
    const stack = this.stacks.get(first);
    if (!stack) return;
    for (const row of stack.rows) row.removeAttribute("data-buried");
    stack.cancel();
    stack.el.remove();
    this.stacks.delete(first);
  }

  stack(first, images, index) {
    const rows = images.slice(1).map((img) => img.closest(rowSelector));
    for (const row of rows) row.dataset.buried = "";
    const el = create("span", "ac-stack");
    // The message slot has dir=auto for captions. Gestures follow the UI.
    el.dir = this.root.matches(":dir(rtl)") ? "rtl" : "ltr";
    const track = create("span", "ac-slides");
    const count = create("span", "ac-photo-count");
    count.dir = "ltr";
    count.classList.add("sr-only");
    count.setAttribute("aria-live", "polite");
    el.setAttribute("role", "group");
    el.setAttribute("aria-label", this.labels.photos ?? "");
    const stack = { el, track, images, rows, index, copies: [] };
    this.stacks.set(first, stack);
    for (const img of images) appendSlide(stack, img);
    el.append(track, count);
    first.prepend(el);
    bindStack(stack, track, count, () => canMove(this.root));
  }

  open(thumbs, selected) {
    if (this.viewer) return;
    const rtl = this.root.matches(":dir(rtl)");
    const move = canMove(this.root);
    const labels = this.labels;
    const deck = selected.closest(".ac-stack");
    const stack = deck && this.stacks.get(deck.closest("[data-filled]"));
    const dataSource = thumbs.map((img, i) => {
      const position = stack
        ? Array.prototype.indexOf.call(
            img.closest(".ac-slides").children,
            img.parentElement,
          )
        : i;
      const original = stack?.images[position] ?? img;
      const slot = original.closest("[data-filled],.ac-transfer");
      return {
        src: img.src,
        msrc: img.src,
        alt: img.alt,
        width: img.naturalWidth,
        height: img.naturalHeight,
        thumb: img,
        slot,
        thumbCropped: !!img.closest(".ac-review,.ac-slide"),
        position,
      };
    });
    if (rtl) dataSource.reverse();
    const viewer = new PhotoSwipe({
      dataSource,
      index: dataSource.findIndex((item) => item.thumb === selected),
      loop: false,
      preloader: false,
      counter: false,
      allowPanToNext: false,
      closeTitle: labels.close,
      zoomTitle: labels.zoom,
      errorMsg: labels.error,
      arrowPrevTitle: rtl ? labels.next : labels.prev,
      arrowNextTitle: rtl ? labels.prev : labels.next,
      showHideAnimationType: move ? "zoom" : "none",
      showAnimationDuration: 230,
      hideAnimationDuration: 185,
      zoomAnimationDuration: move ? 210 : false,
      easing: "cubic-bezier(0.2,0,0,1)",
      bgOpacity: 1,
      secondaryZoomLevel: (z) => Math.max(z.fit * 2.5, 1),
      maxZoomLevel: (z) => Math.max(z.fit * 5, 2),
      paddingFn: ({ y }) => ({
        top: y > 460 ? 64 : 0,
        bottom: y > 460 ? 104 : 0,
        left: 0,
        right: 0,
      }),
      returnFocus: false,
    });
    this.viewer = viewer;
    // A higher resolution copy may have replaced the preview while
    // the viewer was open. Close onto the corresponding live element.
    const activeThumb = (item) => {
      if (item.thumb.isConnected) return item.thumb;
      const current = this.stacks.get(
        dataSource[rtl ? dataSource.length - 1 : 0].slot,
      );
      return (
        current?.el.querySelector('[tabindex="0"] img') ??
        item.slot.querySelector("img")
      );
    };
    viewer.addFilter("thumbEl", (_, item) =>
      item.thumb.closest("[inert]") ? null : activeThumb(item),
    );
    viewer.addFilter("thumbBounds", (bounds, item) => {
      if (!bounds || item.thumbCropped) return bounds;
      const r = activeThumb(item).getBoundingClientRect();
      const scale = Math.min(r.width / item.width, r.height / item.height);
      return {
        x: r.left + (r.width - item.width * scale) / 2,
        y: r.top + (r.height - item.height * scale) / 2,
        w: item.width * scale,
      };
    });
    // While zoomed, tapping an edge or pressing an arrow pans within
    // the image. Neither requires dragging or changing slides.
    const magnified = () =>
      viewer.currSlide.currZoomLevel > viewer.currSlide.zoomLevels.initial;
    viewer.on("zoomPanUpdate", () => {
      if (viewer.currSlide) viewer.options.arrowKeys = !magnified();
    });
    const pan = (event) => {
      if (!magnified()) return;
      const { x, y } = viewer.viewportSize;
      const dx = x / 2 - event.point.x;
      const dy = y / 2 - event.point.y;
      if (Math.abs(dx) < x / 6 && Math.abs(dy) < y / 6) return;
      event.preventDefault();
      const slide = viewer.currSlide;
      slide.panTo(slide.pan.x + dx, slide.pan.y + dy);
    };
    viewer.on("tapAction", pan);
    viewer.on("imageClickAction", pan);
    const count = create("span", "ac-view-count");
    const caption = create("p", "ac-view-caption");
    const save = create("a", "ac-view-save");
    save.textContent = labels.save;
    save.rel = "noopener";
    caption.dir = "auto";
    count.setAttribute("aria-live", "polite");
    const strip = create("div", "ac-filmstrip");
    strip.dir = rtl ? "rtl" : "ltr";
    const buttons = thumbs.map((img, i) => {
      const button = create("button", "ac-film-frame");
      const copy = create("img", "");
      copy.alt = img.alt;
      copy.src = img.src;
      copy.draggable = false;
      button.append(copy);
      button.onclick = () => viewer.goTo(rtl ? thumbs.length - i - 1 : i);
      strip.append(button);
      return button;
    });
    viewer.on("afterInit", () => {
      viewer.element.setAttribute("aria-label", labels.photos);
      viewer.element.setAttribute("aria-modal", "true");
      viewer.element.dir = "ltr";
      viewer.element.toggleAttribute("data-motion", move);
      viewer.topBar.prepend(count);
      viewer.topBar.append(save);
      const footer = create("div", "ac-view-footer");
      footer.append(caption);
      if (thumbs.length > 1) footer.append(strip);
      viewer.element.append(footer);
      this.syncViewer();
    });
    this.syncViewer = () => {
      const item = dataSource[viewer.currIndex];
      const index = thumbs.indexOf(item.thumb);
      count.textContent = `${index + 1} / ${thumbs.length}`;
      for (const [i, button] of buttons.entries())
        button.setAttribute("aria-current", String(i === index));
      if (strip.isConnected)
        buttons[index].scrollIntoView({ block: "nearest", inline: "nearest" });
      if (item.thumb.closest(".ac-review") && !item.thumb.closest("[inert]"))
        item.thumb.scrollIntoView({ block: "nearest", inline: "nearest" });
      const link = item.slot.querySelector("a[download]");
      save.hidden = !link;
      if (link) {
        save.href = link.href;
        save.download = link.download;
      }
      caption.textContent =
        item.slot.querySelector("[data-attachment-caption]")?.textContent ?? "";
      const current = this.stacks.get(
        dataSource[rtl ? dataSource.length - 1 : 0].slot,
      );
      current?.go(Math.min(item.position, current.images.length - 1));
    };
    viewer.on("change", this.syncViewer);
    viewer.on("destroy", () => {
      this.viewer = null;
      this.syncViewer = null;
      const item = dataSource[viewer.currIndex];
      const img = activeThumb(item);
      if (!this.closed) {
        const target = img?.closest("[inert]")
          ? this.root.querySelector("[data-file-more]")
          : (img?.closest("button,a") ?? selected.closest("button,a"));
        target?.focus({ preventScroll: true });
      }
    });
    viewer.init();
  }

  destroy() {
    this.closed = true;
    this.observer.disconnect();
    this.root.removeEventListener("click", this.onClick);
    this.viewer?.destroy();
    for (const first of this.stacks.keys()) this.removeStack(first);
  }
}

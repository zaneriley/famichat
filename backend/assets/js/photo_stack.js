// Each photo follows the same loop, one slot apart. Increasing depth moves
// the front into the fan. The last segment brings the previous photo back
// OVER the fan. Playing that same segment backwards sends the front away.
const rest = ["none", "var(--peek-one)", "var(--peek-two)"];
const clamp = (n, min, max) => Math.max(min, Math.min(n, max));

function path(total, rtl) {
  const frame = (slot, transform, zIndex, opacity = 1) => ({
    offset: slot / total,
    transform,
    zIndex,
    opacity,
    visibility: "visible",
  });
  const frames = [frame(0, rest[0], 4), frame(1, rest[1], 2)];
  if (total >= 3) frames.push(frame(2, rest[2], 1));
  if (total >= 4) frames.push(frame(3, rest[2], 0, 0));

  // Small stacks have no hidden slot. Fade the last peek under the other
  // cards before changing sides. No visible photo ever changes layers here.
  const last = total - 1;
  const crossing = last + (total <= 3 ? 0.08 : 0);
  if (total <= 3) frames.push(frame(crossing, rest[last], 0, 0));
  const exit = (x) =>
    `translate(${-rtl * x * 100}%, ${-5 * x}%) rotate(${-rtl * x * 9}deg)`;
  frames.push(
    frame(crossing, exit(total - crossing), 5, 0),
    frame(last + 0.32, exit(0.68), 5),
    frame(total, rest[0], 5),
  );
  return frames;
}

export function bindStack(stack, track, count, canMove) {
  const cards = Array.from(track.children);
  let total = cards.length;
  const wrap = (i) => ((i % total) + total) % total;
  const rtl = stack.el.dir === "rtl" ? -1 : 1;
  let drag;
  let moved = false;
  let cursor = stack.index;
  let target = cursor;
  let frame;
  const motions = new Map();

  let base;
  let timeline;

  // Animate the four slots crossing the fan. A rapid second swipe can
  // advance the resting CSS before the hand catches up. Keep those cards
  // on the same clock too, so no extra peek shows through.
  function bindMotions(first) {
    base = first;
    const active = new Set();
    for (let d = 0; d <= 3; d++) active.add(wrap(first + d));
    for (let d = 0; d < 3; d++) active.add(wrap(stack.index + d));
    for (const [i, motion] of motions) {
      if (!active.has(i)) {
        motion.cancel();
        motions.delete(i);
      }
    }
    timeline ??= path(total, rtl);
    for (const i of active) {
      if (motions.has(i)) continue;
      const motion = cards[i].animate(timeline, {
        duration: total * 1000,
        fill: "both",
      });
      motion.pause();
      motions.set(i, motion);
    }
  }

  function paint(position) {
    cursor = position;
    const first = Math.floor(position);
    if (base !== first) bindMotions(first);
    for (const [i, motion] of motions)
      motion.currentTime = wrap(i - position) * 1000;
  }

  function select(index) {
    const followFocus = track.contains(document.activeElement);
    delete stack.el.dataset.grew;
    base = undefined;
    stack.index = index;
    count.textContent = `${index + 1} / ${total}`;
    for (let i = 0; i < total; i++) {
      const card = cards[i];
      const depth = wrap(i - index);
      if (depth < 3) card.dataset.depth = depth;
      else delete card.dataset.depth;
      card.tabIndex = depth === 0 ? 0 : -1;
      card.setAttribute("aria-hidden", String(depth !== 0));
    }
    if (followFocus) cards[index].focus({ preventScroll: true });
  }

  function flushGrowth() {
    if (!drag && frame === undefined && cards.length > total) {
      total = cards.length;
      timeline = undefined;
      select(stack.index);
    }
  }

  function finish() {
    if (frame !== undefined) cancelAnimationFrame(frame);
    frame = undefined;
    for (const motion of motions.values()) motion.cancel();
    motions.clear();
    base = undefined;
    target = cursor = stack.index;
    flushGrowth();
  }

  // Match the velocity at release, then come to rest at the selected slot.
  // Time is elapsed milliseconds, independent of display refresh rate.
  function settle(destination, velocity = 0) {
    if (frame !== undefined) cancelAnimationFrame(frame);
    drag = null;
    target = destination;
    const start = cursor;
    const distance = target - start;
    if (stack.index !== wrap(target)) select(wrap(target));
    if (!canMove() || Math.abs(distance) < 0.001) {
      finish();
      return;
    }
    const speed = Math.max(0, velocity * Math.sign(distance));
    const duration = clamp(
      (320 * Math.sqrt(Math.abs(distance))) / (1 + 65 * speed),
      140,
      380,
    );
    const slope = Math.min(3, (speed * duration) / Math.abs(distance));
    const at = performance.now();
    function tick(now) {
      const t = clamp((now - at) / duration, 0, 1);
      if (t === 1) {
        finish();
        return;
      }
      const progress = t * t * (3 - 2 * t) + slope * t * (1 - t) * (1 - t);
      paint(start + distance * progress);
      frame = requestAnimationFrame(tick);
    }
    paint(start);
    frame = requestAnimationFrame(tick);
  }

  track.onkeydown = (e) => {
    if (e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return;
    if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
    e.preventDefault();
    settle(target + (e.key === "ArrowRight" ? 1 : -1) * rtl);
  };
  track.onclick = (event) => {
    if (moved && event.detail) {
      event.preventDefault();
      return;
    }
    const card = event.target.closest(".ac-slide");
    if (!card || card.dataset.depth === "0") return;
    event.preventDefault();
    if (card.dataset.depth) settle(target + Number(card.dataset.depth));
  };
  track.onpointerdown = (e) => {
    if (!e.isPrimary || e.button !== 0 || drag?.horizontal) return;
    moved = false;
    drag = {
      id: e.pointerId,
      start: e.clientX,
      top: e.clientY,
      width: Math.max(track.clientWidth, 1),
      last: e.clientX,
      time: e.timeStamp,
      speed: 0,
      x: 0,
      move: canMove(),
    };
  };

  function follow(e) {
    const dt = e.timeStamp - drag.time;
    if (dt > 0) {
      const weight = 1 - Math.exp(-dt / 32);
      drag.speed += weight * ((e.clientX - drag.last) / dt - drag.speed);
      drag.last = e.clientX;
      drag.time = e.timeStamp;
    }
    drag.x = clamp((e.clientX - drag.start) / drag.width, -1, 1);
    if (drag.move) paint(drag.origin - drag.x * rtl);
  }

  track.onpointermove = (e) => {
    if (!drag || e.pointerId !== drag.id) return;
    if (!drag.horizontal) {
      const dx = Math.abs(e.clientX - drag.start);
      const dy = Math.abs(e.clientY - drag.top);
      if (Math.max(dx, dy) < 6) return;
      moved = true;
      globalThis.famichatTrace?.(
        `lock ${dy > dx ? "vertical" : "horizontal"} dx=${dx} dy=${dy}`,
      );
      if (dy > dx) {
        drag = null;
        flushGrowth();
        return;
      }
      track.setPointerCapture(e.pointerId);
      if (frame !== undefined) cancelAnimationFrame(frame);
      frame = undefined;
      drag.origin = cursor;
      drag.horizontal = true;
      delete stack.el.dataset.grew;
    }
    follow(e);
  };

  function release(e) {
    if (!drag || e.pointerId !== drag.id) {
      globalThis.famichatTrace?.(`ignored ${e.type} drag=${!!drag}`);
      return;
    }
    if (!drag.horizontal) {
      drag = null;
      flushGrowth();
      return;
    }
    const lifted = e.type === "pointerup";
    if (lifted && e.clientX !== drag.last) follow(e);
    const { x, width } = drag;
    const direction = Math.sign(x);
    const speed = lifted
      ? drag.speed * Math.exp(-Math.max(0, e.timeStamp - drag.time) / 50)
      : 0;
    const commit =
      lifted &&
      Math.abs(x) > 0.06 &&
      Math.abs(x) + (speed * direction * 84) / width > 0.26;
    globalThis.famichatTrace?.(
      `release ${e.type} target=${e.target?.className} x=${x.toFixed(3)} v=${speed.toFixed(3)} dt=${Math.round(e.timeStamp - drag.time)} commit=${commit}`,
    );
    const step = commit ? -direction * rtl : 0;
    settle(target + step, (-speed * rtl) / width);
  }
  track.onpointerup = track.onpointercancel = release;
  // Pointer events cannot claim a gesture. Under pan-y pinch-zoom, iOS
  // still starts its scroll pan and cancels the pointer at the first
  // vertical point. Only a cancelled touchmove keeps the drag. Until the
  // drag is horizontal, scrolling and zoom stay with the browser.
  track.addEventListener(
    "touchmove",
    (e) => {
      if (!drag?.horizontal) return;
      if (e.touches.length > 1)
        release({ type: "pointercancel", pointerId: drag.id });
      else if (e.cancelable) e.preventDefault();
    },
    { passive: false },
  );
  track.onlostpointercapture = (event) => {
    if (event.target === track) release(event);
  };
  stack.grow = (animate) => {
    const previous = total;
    while (cards.length < track.children.length)
      cards.push(track.children[cards.length]);
    // A new download must not change the wrap point under the hand.
    if (drag || frame !== undefined) {
      for (const card of cards.slice(previous)) {
        card.tabIndex = -1;
        card.setAttribute("aria-hidden", "true");
      }
      return;
    }
    flushGrowth();
    if (!animate || !canMove()) return;
    for (const card of cards.slice(previous)) {
      const depth = card.dataset.depth;
      if (depth)
        card.animate([{ transform: "none" }, { transform: rest[depth] }], {
          duration: 250,
          easing: "ease-out",
        });
    }
  };
  stack.cancel = () => {
    if (drag) globalThis.famichatTrace?.("stack.cancel during drag");
    drag = null;
    finish();
  };
  stack.go = (index) => {
    stack.cancel();
    select(index);
    target = cursor = index;
  };
  select(stack.index);
}

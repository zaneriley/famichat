// The same card owns its motion from contact through release. Only sample
// animated layers at handoff. Never read geometry on successive moves.
const rest = ["none", "var(--peek-one)", "var(--peek-two)"];
const pose = (x) =>
  `translate(${100 * x}%, ${-5 * Math.abs(x)}%) rotate(${x * 9}deg)`;
const smooth = "cubic-bezier(.28,0,.25,1)";
const clamp = (n, min, max) => Math.max(min, Math.min(n, max));

// Speed is in card widths per millisecond. Start with the hand's velocity
// and slow to zero at clearance. Change layers there, away from the stack.
function flight(start, x, direction, speed) {
  const distance = 1.1 - Math.abs(x);
  const outward = Math.max(0, direction * speed);
  const coast = clamp(
    (245 * Math.sqrt(distance)) / (1 + 95 * outward),
    90,
    245,
  );
  const duration = coast + 235;
  const apex = coast / duration;
  const slope = clamp((outward * coast) / distance, 0, 3);
  const edge = pose(1.1 * direction);
  const frame = (transform, zIndex, offset, easing) => ({
    transform,
    zIndex,
    offset,
    easing,
    visibility: "visible",
    pointerEvents: "none",
  });
  return {
    duration,
    frames: [
      frame(start, 5, 0, `cubic-bezier(.33,${slope / 3},.67,1)`),
      frame(edge, 5, apex, "linear"),
      frame(edge, 0, apex, smooth),
      // Let the transform resolve to the current CSS depth. Another
      // flick may have changed the destination while this card was out.
      { offset: 1, zIndex: 0, visibility: "visible", pointerEvents: "none" },
    ],
  };
}

export function bindStack(stack, track, count, canMove) {
  const cards = Array.from(track.children);
  let total = cards.length;
  const wrap = (i) => (i + total) % total;
  const rtl = stack.el.dir === "rtl" ? -1 : 1;

  let drag;
  let moved = false;
  const motions = new Map();
  const flying = (card) => motions.get(card)?.id === "photo-flight";

  function play(card, frames, duration, scrub = false) {
    motions.get(card)?.cancel();
    const animation = card.animate(frames, {
      duration,
      fill: scrub ? "both" : "none",
    });
    if (scrub) animation.pause();
    motions.set(card, animation);
    animation.onfinish = animation.oncancel = () => {
      if (motions.get(card) === animation) motions.delete(card);
    };
    return animation;
  }

  function stop() {
    for (const animation of motions.values()) animation.cancel();
    motions.clear();
    drag = null;
  }

  function position(card) {
    return motions.has(card)
      ? getComputedStyle(card).transform
      : (rest[card.dataset.depth] ?? "none");
  }

  function select(index) {
    const followFocus = track.contains(document.activeElement);
    // The arrival animation belongs to newly added photos only.
    delete stack.el.dataset.grew;
    stack.index = index;
    count.textContent = `${index + 1} / ${total}`;
    for (const [i, card] of cards.entries()) {
      const depth = wrap(i - index);
      if (depth < 3) card.dataset.depth = depth;
      else delete card.dataset.depth;
      card.tabIndex = depth === 0 ? 0 : -1;
      card.setAttribute("aria-hidden", String(depth !== 0));
    }
    if (followFocus) cards[index].focus({ preventScroll: true });
  }

  function turn(index, direction, x = 0, speed = 0) {
    const front = cards[stack.index];
    const returning = index === stack.index;
    drag = null;
    if (!canMove()) {
      stop();
      if (!returning) select(index);
      return;
    }
    // Read active poses together, before any depth or focus changes.
    // A fourth photo begins and ends underneath the deck.
    const start = position(front);
    const changes = [];
    for (const [i, card] of cards.entries()) {
      if (card === front || flying(card)) continue;
      const depth = wrap(i - index);
      if (depth >= 3 && card.dataset.depth === undefined && !motions.has(card))
        continue;
      changes.push({ card, from: position(card), depth });
    }
    if (returning) {
      play(
        front,
        [
          { transform: start, easing: "cubic-bezier(.23,.65,.25,1.08)" },
          { transform: "none" },
        ],
        255,
      );
    } else {
      select(index);
      const { frames, duration } = flight(start, x, direction, speed);
      play(front, frames, duration).id = "photo-flight";
    }
    for (const { card, from, depth } of changes) {
      const to = rest[depth] ?? "none";
      const zIndex = depth === 0 ? 4 : Math.max(0, 3 - depth);
      play(
        card,
        [
          { transform: from, zIndex, visibility: "visible", easing: smooth },
          { transform: to, zIndex, visibility: "visible" },
        ],
        depth === 0 ? 210 : 255,
      );
    }
  }

  // Both directions share one timeline. At its midpoint each photo has
  // its current pose. The two ends are the layouts one turn either way.
  // Only the front, its two peeks and the two possible arrivals can move.
  function takeHold() {
    const front = cards[stack.index];
    const layers = new Map();
    for (const d of [-1, 1, 2, 3]) {
      const i = wrap(stack.index + d);
      const card = cards[i];
      if (card === front || layers.has(card) || flying(card)) continue;
      const peek = (step) => {
        const depth = wrap(i - stack.index - step);
        return {
          transform: rest[depth] ?? "none",
          zIndex: Math.max(0, 3 - depth),
          visibility: "visible",
        };
      };
      const middle = peek(0);
      middle.transform = position(card);
      layers.set(card, [peek(rtl), middle, peek(-rtl)]);
    }
    const atRest = position(front);
    drag.topMotion = play(
      front,
      [{ transform: pose(-1) }, { transform: atRest }, { transform: pose(1) }],
      2000,
      true,
    );
    drag.layers = [];
    for (const [card, frames] of layers) {
      drag.layers.push(play(card, frames, 2000, true));
    }
  }

  function advance(step) {
    turn(wrap(stack.index + step), -step * rtl);
  }

  track.onkeydown = (e) => {
    if (e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return;
    if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
    e.preventDefault();
    advance((e.key === "ArrowRight" ? 1 : -1) * rtl);
  };
  track.onclick = (event) => {
    // Some browsers synthesize a click after a drag. Keyboard activation
    // has no pointer detail and is always available.
    if (moved && event.detail) {
      event.preventDefault();
      return;
    }
    const card = event.target.closest(".ac-slide");
    if (!card || card.dataset.depth === "0") return;
    event.preventDefault();
    turn(cards.indexOf(card), -rtl);
  };
  track.onpointerdown = (e) => {
    if (!e.isPrimary || e.button !== 0) return;
    // A tap or vertical scroll should not cut short an earlier turn.
    if (drag) stop();
    moved = false;
    drag = {
      id: e.pointerId,
      total,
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

  // Lock the axis, not the sign. If the hand crosses the start point,
  // reveal the other neighbor without moving the top photo off the finger.
  function follow(e) {
    const dx = e.clientX - drag.start;
    const dt = e.timeStamp - drag.time;
    if (dt > 0) {
      const weight = 1 - Math.exp(-dt / 32);
      drag.speed += weight * ((e.clientX - drag.last) / dt - drag.speed);
      drag.last = e.clientX;
      drag.time = e.timeStamp;
    }
    drag.x = clamp(dx / drag.width, -1, 1);
    if (!drag.move) return;
    drag.topMotion.currentTime = (1 + drag.x) * 1000;
    const time = 1000 + clamp(drag.x * 1.8, -1, 1) * 1000;
    for (const motion of drag.layers) motion.currentTime = time;
  }

  track.onpointermove = (e) => {
    if (!drag || e.pointerId !== drag.id) return;
    if (!drag.horizontal) {
      const dx = Math.abs(e.clientX - drag.start);
      const dy = Math.abs(e.clientY - drag.top);
      if (Math.max(dx, dy) < 6) return;
      moved = true;
      if (dy > dx) {
        drag = null;
        return;
      }
      track.setPointerCapture(e.pointerId);
      drag.horizontal = true;
      if (drag.move) takeHold();
    }
    follow(e);
  };

  function release(e) {
    if (!drag || e.pointerId !== drag.id) return;
    if (!drag.horizontal) {
      drag = null;
      return;
    }
    const lifted = e.type === "pointerup";
    if (lifted && e.clientX !== drag.last) follow(e);
    const { x, width } = drag;
    const direction = Math.sign(x);
    // A pause dissipates momentum. A deliberate pull back can also undo
    // a turn even after crossing the distance threshold.
    const speed = lifted
      ? drag.speed * Math.exp(-Math.max(0, e.timeStamp - drag.time) / 50)
      : 0;
    if (
      lifted &&
      Math.abs(x) > 0.06 &&
      Math.abs(x) + (speed * direction * 84) / width > 0.26
    ) {
      // Finish on the neighbor that was under the hand at contact,
      // even if another photo arrived in the meantime.
      const next = (stack.index - direction * rtl + drag.total) % drag.total;
      turn(next, direction, x, speed / width);
      return;
    }
    turn(stack.index, 0);
  }
  track.onpointerup = track.onpointercancel = release;
  // Touch initially captures the button. Its loss of capture bubbles
  // here when the track takes over and must not cancel the swipe.
  track.onlostpointercapture = (event) => {
    if (event.target === track) release(event);
  };
  stack.grow = (animate) => {
    const previous = total;
    while (cards.length < track.children.length)
      cards.push(track.children[cards.length]);
    total = cards.length;
    select(stack.index);
    if (!animate || !canMove()) return;
    for (const card of cards.slice(previous)) {
      const depth = card.dataset.depth;
      if (depth)
        play(
          card,
          [{ transform: "none", easing: smooth }, { transform: rest[depth] }],
          250,
        );
    }
  };
  stack.go = (index) => {
    stop();
    select(index);
  };
  stack.cancel = stop;
  select(stack.index);
}

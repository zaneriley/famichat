// All photos occupy the same footprint. The front photo follows the hand,
// while the next one straightens up underneath it. Read geometry only at
// pointer down and scrub paused transform animations until release.
const rest = ["none", "var(--peek-one)", "var(--peek-two)"];
const settle = "cubic-bezier(.2,.85,.22,1)";
const pose = (x) => `translateX(${x * 100}%) rotate(${x * 10}deg)`;

export function bindStack(stack, track, count, canMove) {
  const cards = Array.from(track.children);
  const total = cards.length;
  const wrap = (i) => (i + total) % total;
  const rtl = stack.el.dir === "rtl" ? -1 : 1;
  let drag;
  let moved = false;
  const motions = new Set();

  function play(card, frames, duration) {
    const animation = card.animate(frames, { duration, easing: settle });
    motions.add(animation);
    animation.onfinish = animation.oncancel = () => motions.delete(animation);
    return animation;
  }

  function stop() {
    for (const animation of motions) animation.cancel();
    motions.clear();
    drag = null;
  }

  function select(index) {
    const followFocus = track.contains(document.activeElement);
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

  function turn(index, direction, x = 0) {
    const front = cards[stack.index];
    const next = cards[index];
    const from = next.dataset.depth;
    stop();
    select(index);
    if (!canMove()) return;

    // Once the top print clears the stack it slips behind the others.
    const edge = direction * Math.max(0.97, Math.abs(x));
    const duration = 135 + 75 * (1 - Math.abs(x));
    const leave = play(
      front,
      [
        { transform: pose(x), zIndex: 5, visibility: "visible" },
        { transform: pose(edge), zIndex: 5, visibility: "visible" },
      ],
      duration,
    );
    leave.onfinish = () => {
      motions.delete(leave);
      if (front.dataset.depth) {
        play(
          front,
          [{ transform: pose(edge) }, { transform: rest[front.dataset.depth] }],
          190,
        );
      }
    };
    const start = x ? "var(--peek-one)" : (rest[from] ?? "var(--peek-one)");
    const promote = play(
      next,
      [{ transform: start }, { transform: "none" }],
      260,
    );
    promote.currentTime = Math.abs(x) * 260;
    const behind = cards[wrap(index + 1)];
    if (behind !== front)
      play(
        behind,
        [{ transform: "var(--peek-two)" }, { transform: "var(--peek-one)" }],
        280,
      );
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
    stop();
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
  track.onpointermove = (e) => {
    if (!drag || e.pointerId !== drag.id) return;
    const dx = e.clientX - drag.start;
    if (!drag.step) {
      const dy = e.clientY - drag.top;
      if (Math.max(Math.abs(dx), Math.abs(dy)) < 6) return;
      moved = true;
      if (Math.abs(dy) > Math.abs(dx)) {
        drag = null;
        return;
      }
      // Capture on the track only after intent is clear. A tap still
      // reaches the photo, and the browser owns vertical scrolling.
      track.setPointerCapture(e.pointerId);
      drag.step = -Math.sign(dx) * rtl;
      drag.next = wrap(stack.index + drag.step);
      if (drag.move) {
        const front = cards[stack.index];
        const next = cards[drag.next];
        drag.topMotion = front.animate(
          [{ transform: pose(0) }, { transform: pose(Math.sign(dx)) }],
          { duration: 1000, fill: "both" },
        );
        drag.underMotion = next.animate(
          [
            { transform: "var(--peek-one)", visibility: "visible", zIndex: 3 },
            { transform: "none", visibility: "visible", zIndex: 3 },
          ],
          { duration: 260, easing: settle, fill: "both" },
        );
        for (const a of [drag.topMotion, drag.underMotion]) {
          a.pause();
          motions.add(a);
        }
      }
    }
    const dt = e.timeStamp - drag.time;
    if (dt > 0) drag.speed = (e.clientX - drag.last) / dt;
    drag.last = e.clientX;
    drag.time = e.timeStamp;
    const direction = -drag.step * rtl;
    const distance = Math.max(0, Math.min(1, (dx * direction) / drag.width));
    drag.x = distance * direction;
    if (drag.move) {
      drag.topMotion.currentTime = distance * 1000;
      drag.underMotion.currentTime = distance * 260;
    }
  };

  function release(e) {
    if (!drag || e.pointerId !== drag.id) return;
    const { step, x, speed, time, next, move } = drag;
    if (!step) {
      drag = null;
      return;
    }
    const direction = -step * rtl;
    const flick =
      e.timeStamp - time < 85 && speed * direction > 0.48 && Math.abs(x) > 0.06;
    if (e.type === "pointerup" && (Math.abs(x) > 0.26 || flick)) {
      turn(next, direction, x);
    } else {
      const under = drag.underMotion;
      if (under && x) {
        motions.delete(under);
        under.reverse();
        under.onfinish = () => {
          under.cancel();
          motions.delete(under);
        };
      }
      stop();
      if (under && x) motions.add(under);
      if (move && x)
        play(
          cards[stack.index],
          [{ transform: pose(x) }, { transform: "none" }],
          190,
        );
    }
  }
  track.onpointerup = track.onpointercancel = release;
  // Touch initially captures the button. Its loss of capture bubbles
  // here when the track takes over and must not cancel the swipe.
  track.onlostpointercapture = (event) => {
    if (event.target === track) release(event);
  };
  stack.go = (index) => {
    stop();
    select(index);
  };
  stack.cancel = stop;
  select(stack.index);
}

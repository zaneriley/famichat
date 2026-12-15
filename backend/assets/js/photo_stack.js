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
  const neighbor = (x) => wrap(stack.index - Math.sign(x) * rtl);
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

  function turn(index, direction, x = 0) {
    const backwards = index === wrap(stack.index - 1);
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
    if (!x || from === "1") {
      const start = rest[from] ?? rest[1];
      const promote = play(
        next,
        [{ transform: start }, { transform: "none" }],
        260,
      );
      promote.currentTime = Math.abs(x) * 260;
    }
    // The remaining peek moves in opposite directions on next and back.
    const behind = cards[wrap(index + (backwards ? 2 : 1))];
    if (behind !== front && behind !== next)
      play(
        behind,
        [
          { transform: rest[backwards ? 1 : 2] },
          { transform: rest[backwards ? 2 : 1] },
        ],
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
    // A tap or vertical scroll should not cut short an earlier turn.
    if (drag) stop();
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

  // Lock the axis, not the sign. If the hand crosses the start point,
  // reveal the other neighbor without moving the top photo off the finger.
  function follow(e) {
    const dx = e.clientX - drag.start;
    const dt = e.timeStamp - drag.time;
    if (dt > 0) {
      // A short time-based average keeps the last pixel of a flick from
      // deciding the turn, independent of the pointer sampling rate.
      const weight = 1 - Math.exp(-dt / 32);
      drag.speed += weight * ((e.clientX - drag.last) / dt - drag.speed);
      drag.last = e.clientX;
      drag.time = e.timeStamp;
    }
    drag.x = Math.max(-1, Math.min(1, dx / drag.width));
    if (!drag.move) return;
    drag.topMotion.currentTime = (1 + drag.x) * 1000;
    const next = neighbor(drag.x);
    if (drag.next !== next) {
      if (drag.underMotion) {
        drag.underMotion.cancel();
        motions.delete(drag.underMotion);
        drag.underMotion = null;
      }
      drag.next = next;
      if (!dx) return;
      // Only the first peek straightens. A previous photo can be buried
      // behind the entire deck. Reveal it directly under the front card.
      const card = cards[next];
      const start = card.dataset.depth === "1" ? rest[1] : "none";
      const under = card.animate(
        {
          transform: [start, "none"],
          visibility: ["visible", "visible"],
          zIndex: [3, 3],
        },
        { duration: 260, easing: settle, fill: "both" },
      );
      under.pause();
      motions.add(under);
      drag.underMotion = under;
    }
    if (drag.underMotion) drag.underMotion.currentTime = Math.abs(drag.x) * 260;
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
      // A tap still reaches the photo. The browser owns vertical scroll.
      track.setPointerCapture(e.pointerId);
      drag.horizontal = true;
      if (drag.move) {
        const top = cards[stack.index].animate(
          [{ transform: pose(-1) }, { transform: pose(1) }],
          { duration: 2000, fill: "both" },
        );
        top.pause();
        motions.add(top);
        drag.topMotion = top;
      }
    }
    follow(e);
  };

  function release(e) {
    if (!drag || e.pointerId !== drag.id) return;
    if (!drag.horizontal) {
      drag = null;
      return;
    }
    if (e.type === "pointerup" && e.clientX !== drag.last) follow(e);
    const { x, speed, time, move } = drag;
    const direction = Math.sign(x);
    const flick =
      e.timeStamp - time < 85 && speed * direction > 0.48 && Math.abs(x) > 0.06;
    if (e.type === "pointerup" && (Math.abs(x) > 0.26 || flick)) {
      turn(neighbor(x), direction, x);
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

// Browsers can match :focus-visible after a tap on an editable field or
// when a dialog picks its first control. Track the interaction, not the
// hardware. Navigation keys restore the browser's decision before focus moves.
export function trackFocusInput(doc) {
  const root = doc.documentElement;
  const keyboard = () => root.removeAttribute("data-pointer-input");
  doc.addEventListener(
    "pointerdown",
    () => {
      root.toggleAttribute("data-pointer-input", true);
    },
    true,
  );
  doc.addEventListener(
    "keydown",
    (event) => {
      if (event.isComposing) return;
      if (
        event.key === "Tab" ||
        event.key === "Escape" ||
        !event.target.matches?.("textarea, input:read-write, [contenteditable]")
      ) {
        keyboard();
      }
    },
    true,
  );
  doc.addEventListener(
    "click",
    (event) => {
      // Keyboard and assistive activation may arrive without a keydown.
      if (event.detail === 0) keyboard();
    },
    true,
  );
  doc.addEventListener("visibilitychange", keyboard);
}

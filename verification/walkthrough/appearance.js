// Run on an open test conversation:
// playwright-cli -s=A run-code --filename=verification/walkthrough/appearance.js
// Run on a disposable test account. Restore the original selection after each pass.
async (page) => {
  const chat = page.locator("#kitchen-table-chat");
  const trigger = chat.locator("[aria-controls=appearance-picker]");
  const dialog = chat.locator("#appearance-picker");
  const original = await chat.evaluate((el) => ({
    size: document.documentElement.style.fontSize,
    width: el.style.width,
    height: el.style.height,
    dir: el.getAttribute("dir"),
  }));
  const viewport = page.viewportSize();
  const cases = [];
  try {
    // Hold the window wide while shrinking the pane, then shrink both.
    for (const [windowWidth, width, height, zoom] of [
      [1024, 600, 310, 100],
      [1024, 320, 520, 200],
      [320, 320, 520, 200],
      [390, 390, 740, 100],
    ]) {
      await page.setViewportSize({ width: windowWidth, height });
      for (const dir of ["ltr", "rtl"]) {
        await chat.evaluate((el, { width, height, zoom, dir }) => {
          document.documentElement.style.fontSize = zoom + "%";
          el.style.width = width + "px";
          el.style.height = height + "px";
          el.dir = dir;
        }, { width, height, zoom, dir });
        await trigger.press("Enter");
        await chat.locator("#appearance-picker[open]").waitFor();
        const failures = await chat.evaluate((el) => {
          const failures = [];
          const rect = (selector) => el.querySelector(selector).getBoundingClientRect();
          const contains = (outer, inner) =>
            inner.left >= outer.left - 1 && inner.right <= outer.right + 1 &&
            inner.top >= outer.top - 1 && inner.bottom <= outer.bottom + 1;
          if (!contains(el.getBoundingClientRect(), rect(".ac-composer"))) failures.push("composer");
          if (rect(".ac-chat-scroll").height < 80) failures.push("history");
          const dialog = rect("#appearance-picker");
          const body = el.querySelector(".appearance-body");
          if (body.scrollWidth > body.clientWidth + 1) failures.push("picker overflow");
          const rows = [...body.querySelectorAll(".appearance-options label")];
          const positions = () => rows.map(row => row.getBoundingClientRect().top);
          const before = positions();
          const original = body.querySelector(".appearance-options input:checked");
          for (const row of rows) {
            const radio = row.querySelector("input");
            radio.click();
            const hit = radio.getBoundingClientRect();
            if (!radio.checked || hit.height < 44 || hit.width < 44) failures.push("radio target");
            if (positions().some((top, i) => Math.abs(top - before[i]) > 1)) failures.push("choice moved");
            if (row.scrollWidth > row.clientWidth + 1) failures.push("choice overflow");
          }
          original.click();
          for (const button of el.querySelectorAll(".pref-heading button")) {
            if (!contains(dialog, button.getBoundingClientRect())) failures.push(button.type);
          }
          if (el.querySelector("#appearance-picker").getAnimations({subtree: true}).length) failures.push("keyboard motion");
          return failures;
        });
        await page.keyboard.press("Escape");
        if (!(await trigger.evaluate((el) => el === document.activeElement))) failures.push("focus");
        cases.push({ windowWidth, width, height, zoom, dir, failures });
      }
    }
  } finally {
    if (await dialog.isVisible()) await page.keyboard.press("Escape");
    await chat.evaluate((el, old) => {
      document.documentElement.style.fontSize = old.size;
      el.style.width = old.width;
      el.style.height = old.height;
      if (old.dir === null) el.removeAttribute("dir");
      else el.dir = old.dir;
    }, original);
    if (viewport) await page.setViewportSize(viewport);
  }
  const failed = cases.filter((c) => c.failures.length);
  if (failed.length) throw new Error(JSON.stringify(failed));
  return { passed: cases.length };
}

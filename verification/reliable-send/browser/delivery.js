// Real app, real HTTP responses. The first successful reply is withheld,
// then the duplicate acknowledgement is the only one seen by the sender.
const assert = require("node:assert/strict");
const interruptReceive = require("./interrupt");

function faults() {
  // Joining a chat is not consent to a notification permission prompt.
  window.permissionRequests = 0;
  window.Notification = class {
    static permission = "default";
    static requestPermission() { window.permissionRequests++; return Promise.resolve("default"); }
  };
  // Change appearance between the live push and its asynchronous fill.
  // Restore it before paint so a different font cannot affect the scroll check.
  window.WebSocket = class extends window.WebSocket {
    constructor(...args) {
      super(...args);
      this.addEventListener("open", () => {
        this.addEventListener("message", ({data}) => {
          if (!window.switchOnArrival || typeof data !== "string") return;
          const frame = JSON.parse(data);
          if (frame[3] !== "new_msg" || frame[4]?.kind !== "application") return;
          const chat = document.querySelector("#kitchen-table-chat");
          const previous = chat.dataset.appearance;
          chat.dataset.appearance = previous === "meadow" ? "plain" : "meadow";
          window.switchOnArrival = false;
          queueMicrotask(() => { chat.dataset.appearance = previous; });
        });
      }, {once:true});
    }
  };
  const send = window.fetch.bind(window);
  window.fetch = async (url, options) => {
    if (options?.method === "POST" && typeof url === "string") {
      if (window.testUnsend && url.endsWith("/messages") &&
          JSON.parse(options.body).kind === "application") {
        window.testUnsend = false;
        const response = await send(url, options);
        const { message_seq } = (await response.clone().json()).data.payload;
        window.unsendTestMessage = async () => {
          delete window.unsendTestMessage;
          const removed = await send(url + "/" + message_seq, {
            method: "DELETE", headers: options.headers, credentials: "omit",
          });
          return removed.status;
        };
        return response;
      }
      if (window.pauseText && url.endsWith("/messages") &&
          JSON.parse(options.body).kind === "application") {
        window.pauseText = false;
        await new Promise(resolve => { window.resumeText = resolve; });
      }
      if (window.holdFiles && url.endsWith("/blobs")) {
        window.reservationPaused = true;
        return new Promise(() => {}); // the reload drops this page
      }
      if (window.repeatPost && url.endsWith("/messages") &&
          JSON.parse(options.body).kind === "application") {
        window.repeatPost = false;
        const first = await send(url, options);
        const retry = await send(url, options);
        const original = (await first.json()).data?.payload;
        const repeated = (await retry.clone().json()).data?.payload;
        window.replies = [first.status, retry.status,
          original?.client_message_id === JSON.parse(options.body).client_message_id,
          !!original?.message_id && original.message_id === repeated?.message_id];
        return retry;
      }
    }
    return send(url, options);
  };
}

function compare(stored, visible, texts) {
  assert.ok(texts.length > 0);
  assert.equal(stored.length, texts.length);
  assert.ok(stored.every(row => row.id && Number.isSafeInteger(row.seq)));
  assert.equal(new Set(stored.map(row => row.id)).size, texts.length);
  assert.deepEqual(visible, stored.map((row, i) => ({ ...row, text: texts[i] })));
}

// Inspect the end positions, not frame counts or a particular easing curve.
// A CSS-only RTL preview can look mirrored while the thumb travels off-track.
async function checkSettingsMotion(chat) {
  const page = await chat.context().newPage();
  try {
    await page.emulateMedia({ reducedMotion: "reduce" });
    await page.goto(new URL("/ja/components", chat.url()).href);
    const switches = page.locator(".pref-sample input[name=preview]");
    await switches.first().waitFor();
    for (const direction of ["ltr", "rtl"]) {
      await page.selectOption('select[name="direction"]', direction);
      const correct = await switches.evaluateAll((inputs, dir) => inputs.length > 0 && inputs.every(input => {
        const track = input.nextElementSibling.querySelector(".pref-switch");
        const style = getComputedStyle(track);
        const thumb = getComputedStyle(track, "::before");
        const travel = track.clientWidth - parseFloat(style.paddingLeft) -
          parseFloat(style.paddingRight) - parseFloat(thumb.width);
        const offset = parseFloat(thumb.translate);
        return input.checked && style.direction === dir && travel > 0 &&
          thumb.transitionDuration === "0s" && Math.abs(offset -
            (dir === "rtl" ? -travel : travel)) <= 1;
      }), direction);
      assert.ok(correct, direction + " switch should settle inside the track without motion");
    }
    // Each example is its own form. Changing the parent must neither leak to
    // other themes nor turn a mixed selection into a saved switch value.
    const form = page.locator(".pref-sample").first();
    const input = name => form.locator('input[name="' + name + '"]');
    const mixed = () => input("all").evaluate(el => el.indeterminate);
    await page.locator(".phx-connected").first().waitFor({ state: "attached" });
    assert.ok(await mixed());
    const quality = form.locator("select[name=quality]");
    await quality.selectOption("original");
    await input("all").tap();
    assert.equal(await form.locator("fieldset[name=media] input:checked").count(), 4);
    assert.ok(!await mixed());
    assert.equal(await page.locator(".pref-sample input[name=all]:not(:indeterminate)").count(), 1);
    await input("all").press("Space");
    assert.equal(await form.locator("fieldset[name=media] input:checked").count(), 0);
    assert.ok(await quality.isDisabled());
    await input("photos").tap();
    assert.ok(await quality.isEnabled());
    assert.equal(await quality.inputValue(), "original");
    await input("wifi").tap();
    assert.ok(await quality.isDisabled());
    assert.ok(await input("photos").isDisabled());
    await input("mobile").tap();
    assert.ok(await input("roaming").isEnabled());
    assert.ok(await input("photos").isEnabled());
    await form.locator("button[type=reset]").tap();
    assert.ok(await mixed());
    assert.ok(await input("photos").isChecked());
    assert.ok(await input("roaming").isDisabled());
    assert.ok(await input("wifi").isChecked());
    assert.equal(await quality.inputValue(), "standard");

    await page.emulateMedia({ reducedMotion: "no-preference" });
    const first = switches.first();
    await first.tap();
    assert.ok(!await first.isChecked());
    await first.press("Space");
    assert.ok(await first.isChecked());
    // Let WebKit commit the input change before checking the first paint.
    const settled = await first.evaluate(async input => {
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
      const thumb = input.nextElementSibling.querySelector(".pref-switch");
      return getComputedStyle(thumb, "::before").transitionDuration === "0s" &&
        !thumb.getAnimations({ subtree: true }).length;
    });
    assert.ok(settled, "Space must interrupt a pointer transition");

    // A native select can silently truncate its value without overflowing its row.
    await page.setViewportSize({ width: 320, height: 680 });
    const fits = await page.evaluate(async () => {
      document.documentElement.style.fontSize = "200%";
      await document.fonts.ready;
      const context = document.createElement("canvas").getContext("2d");
      const fields = [...document.querySelectorAll(".pref-field select")];
      return fields.length > 0 && fields.every(field => {
        const style = getComputedStyle(field);
        context.font = [style.fontStyle, style.fontWeight, style.fontSize, style.fontFamily].join(" ");
        const space = field.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
        return [...field.options].every(option => context.measureText(option.text).width <= space + 1);
      });
    });
    assert.ok(fits, "Japanese select values need room beside the arrow at large text sizes");
  } finally {
    await page.close();
  }
}

// Use the same touch-capable browser for taps, mouse clicks and Tab.
// A textarea can match :focus-visible for all three.
async function checkFocus(page) {
  const ring = selector => page.locator(selector).evaluate(el =>
    getComputedStyle(el).outlineStyle !== "none");
  const field = page.locator("#message-input");
  const chromium = page.context().browser()?.browserType().name() === "chromium";
  if (chromium) {
    // WebKit can exclude links from its default Tab order.
    await page.keyboard.press("Tab");
    assert.ok(await page.locator('a[href="#main-content"]').evaluate(el =>
      el === document.activeElement && getComputedStyle(el).clipPath === "none" &&
      el.offsetWidth > 1), "the skip link stayed hidden");
  }
  await field.tap();
  await page.keyboard.type("test");
  assert.ok(!await ring("#message-input"), "typing after a tap drew a ring");
  await field.fill("");
  if (chromium) {
    await page.emulateMedia({ forcedColors: "active" });
    assert.ok(await ring("#message-input"), "forced colors lost visible focus");
    await page.emulateMedia({ forcedColors: "none" });
  }
  await page.locator("#attach-input").focus();
  await page.keyboard.press("Shift+Tab");
  assert.ok(await field.evaluate(el => el === document.activeElement));
  assert.ok(await ring("#message-input"), "Tab needs a visible indicator on touch devices");
  await field.click();
  assert.ok(!await ring("#message-input"), "clicking the focused field kept the keyboard ring");

  const trigger = page.locator('[aria-controls="appearance-picker"]');
  await trigger.tap();
  await page.locator("#appearance-picker[open]").waitFor();
  assert.ok(!await ring("#appearance-picker .pref-choice:has(:checked)"), "opening by touch highlighted the selector");
  await page.keyboard.press("Escape");
  await trigger.press("Enter");
  await page.locator("#appearance-picker[open]").waitFor();
  assert.ok(await ring("#appearance-picker .pref-choice:has(:checked)"), "keyboard focus must reach the visible selector");
  assert.ok(!await ring("#appearance-picker .appearance-options input:checked"), "the hidden control drew a second ring");
  await page.keyboard.press("Escape");
  console.log("ok   touch, keyboard and mouse focus in the composer and appearance dialog");
}

// Exercise the OS preference while the picker stays open. A layout-only
// check cannot distinguish two identical schemes or a nearly invisible well.
async function checkSchemes(page) {
  const chat = page.locator(".ac-chat");
  const trigger = chat.locator('[aria-controls="appearance-picker"]');
  const picker = chat.locator("#appearance-picker[open]");
  const selected = picker.locator("input[name=style]:checked");
  const apply = async theme => {
    await picker.locator('input[name=style][value="' + theme + '"]').check();
    assert.equal(await chat.getAttribute("data-appearance"), theme || await chat.locator("[data-shared]").getAttribute("data-shared"));
    assert.equal(await picker.locator(".appearance-actions").isVisible(), false);
    await page.keyboard.press("Escape");
    await picker.waitFor({state: "detached"});
  };
  await trigger.press("Enter");
  const original = await selected.inputValue();
  const viewport = page.viewportSize();
  try {
    const themes = await chat.locator(".appearance-options input").evaluateAll(inputs =>
      inputs.map(input => input.value).filter(Boolean));
    for (const theme of themes) {
      const separation = [];
      await apply(theme);
      assert.equal(await chat.getAttribute("data-appearance"), theme);
      await trigger.press("Enter");
      assert.equal(await selected.inputValue(), theme, "picker differs from the active chat");
      // Large text may scroll the list, but every row must remain reachable
      // without moving the close control out of the panel.
      await page.setViewportSize({width: 320, height: 420});
      const fits = await picker.evaluate(dialog => {
        const root = document.documentElement;
        const saved = root.style.fontSize;
        try {
          root.style.fontSize = "200%";
          const body = dialog.querySelector(".appearance-body");
          const close = dialog.querySelector("[data-cancel]");
          const reachable = node => {
            node.scrollIntoView({block: "center", behavior: "instant"});
            const rect = node.getBoundingClientRect();
            const hit = document.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
            return rect.height >= 44 && rect.width >= 44 && node.contains(hit);
          };
          return body.scrollWidth <= body.clientWidth + 1 &&
            Array.from(body.querySelectorAll(".appearance-options label")).every(reachable) &&
            reachable(close);
        } finally {
          root.style.fontSize = saved;
        }
      });
      await page.setViewportSize(viewport);
      assert.ok(fits, theme + " clipped the picker or its actions");
      for (const colorScheme of ["light", "dark"]) {
        await page.emulateMedia({ colorScheme });
        await page.waitForFunction(expected =>
          matchMedia("(prefers-color-scheme: dark)").matches === (expected === "dark"), colorScheme);
        const { paper, well, canvas, ink, panels, gutters, texture, art, rounded } = await chat.evaluate(el => {
          const ctx = document.createElement("canvas").getContext("2d");
          const luminance = color => {
            ctx.fillStyle = color;
            ctx.fillRect(0, 0, 1, 1);
            const linear = x => x <= 0.04045 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4;
            const [r, g, b] = Array.from(ctx.getImageData(0, 0, 1, 1).data, x => linear(x / 255));
            return 0.2126 * r + 0.7152 * g + 0.0722 * b;
          };
          const dialog = getComputedStyle(el.querySelector("#appearance-picker"));
          return {
            gutters: getComputedStyle(document.body).backgroundColor === getComputedStyle(el).backgroundColor,
            texture: [el, el.querySelector(".ac-chat-scroll")].map(node => getComputedStyle(node).backgroundImage).join(" "),
            art: getComputedStyle(el.querySelector(".link-heart")).backgroundImage,
            rounded: getComputedStyle(el.querySelector(".ac-composer-input")).fontFamily.includes("ui-rounded"),
            canvas: luminance(getComputedStyle(el).backgroundColor),
            paper: luminance(dialog.backgroundColor),
            well: luminance(getComputedStyle(el.querySelector(".appearance-options")).backgroundColor),
            ink: luminance(dialog.color),
            panels: Array.from(el.querySelectorAll(".ac-compact-dialog"), panel => {
              const style = getComputedStyle(panel);
              return [panel.id, luminance(style.backgroundColor), luminance(style.color)];
            }),
          };
        });
        const name = theme + " " + colorScheme;
        assert.ok(gutters, name + " page and chat disagree");
        assert.equal(texture.includes("grass.svg"), theme === "meadow", name + " grass");
        assert.equal(texture.includes("ink.svg"), theme === "cutout", name + " ink");
        assert.equal(rounded, theme === "meadow", name + " composer face");
        assert.equal(art.includes("heart-homelab.svg"), theme === "homelab", name + " device art");
        const contrast = (a, b) => (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
        for (const surface of [canvas, paper, well]) {
          assert.equal(surface > ink, colorScheme === "light", name + " polarity");
          assert.ok(contrast(surface, ink) >= 4.5, name + " text contrast");
        }
        for (const [id, surface, text] of panels) {
          assert.equal(surface > text, colorScheme === "light", name + " " + id + " polarity");
          assert.ok(contrast(surface, text) >= 4.5, name + " " + id + " contrast");
        }
        // Product targets for the two decorative layers, separate from text contrast.
        separation.push(contrast(paper, well));
        assert.ok(separation.at(-1) >= 1.1, name + " control separation");
      }
      assert.ok(Math.abs(separation[0] - separation[1]) <= 0.1,
        theme + " control separation differs between schemes: " + separation.join(" vs "));
    }
  } finally {
    await page.emulateMedia({ colorScheme: null });
    if (await picker.count()) await apply(original);
  }
  console.log("ok   live color scheme changes and readable picker surfaces");
}

// Keep the chevron in the title layout even when the illustrated header
// limits the space for the label. The entire title opens the same dialog.
async function checkHeading(page) {
  const original = page.viewportSize();
  await page.setViewportSize({ width: 375, height: 760 });
  await page.waitForFunction(() => Math.abs(document.querySelector(".ac-chat").clientHeight - innerHeight) <= 1);
  const themes = await page.locator(".appearance-options input").evaluateAll(inputs =>
    inputs.map(input => input.value).filter(Boolean));
  assert.ok(themes.length > 0, "no themes to check");
  const gaps = await page.locator(".ac-chat").evaluate((chat, themes) => {
    const { appearance } = chat.dataset;
    const dir = chat.dir;
    const gaps = [];
    for (const theme of themes) {
      chat.dataset.appearance = theme;
      for (const direction of ["ltr", "rtl"]) {
        chat.dir = direction;
        const rect = selector => chat.querySelector(selector).getBoundingClientRect();
        const label = rect(".ac-chat-heading");
        const icon = rect(".ac-chat-chevron");
        gaps.push(direction === "ltr" ? icon.left - label.right : label.left - icon.right);
      }
    }
    chat.dataset.appearance = appearance;
    if (dir) chat.dir = dir;
    else chat.removeAttribute("dir");
    return gaps;
  }, themes);
  assert.ok(gaps.every(gap => gap >= 8), "the chevron touches the chat label: " + gaps);
  await checkCompactDialogs(page, themes);
  await page.setViewportSize(original);
}

// UX-14. Measure the same content at the same width. A taller screen should
// not grow a short menu. Each theme gets its own reference measurements.
async function checkCompactDialogs(page, themes) {
  for (const [trigger, id] of [[".ac-chat-details-trigger", "chat-details"], ["#open-profile", "personal-menu"]]) {
    await page.setViewportSize({ width: 375, height: 650 });
    await page.click(trigger);
    const panel = page.locator("#" + id + "[open]");
    const sizes = () => panel.evaluate(async (dialog, themes) => {
      const chat = dialog.closest(".ac-chat");
      const original = chat.dataset.appearance;
      const heights = {};
      try {
        for (const theme of themes) {
          chat.dataset.appearance = theme;
          await document.fonts.ready;
          // Account for intentional divider padding and wrapped titles.
          const header = dialog.querySelector('form[method="dialog"]');
          const style = getComputedStyle(header);
          const content = header.clientHeight - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
          const needed = Math.max(parseFloat(style.minHeight) || 0,
            ...Array.from(header.children, child => child.offsetHeight));
          if (content > needed + 1) throw new Error(theme + " " + dialog.id + " stretched its heading");
          heights[theme] = dialog.offsetHeight;
        }
      } finally {
        chat.dataset.appearance = original;
      }
      return heights;
    }, themes);
    const compact = await sizes();
    const compare = (next, reason) => {
      for (const [theme, height] of Object.entries(compact)) {
        assert.ok(height > 0 && Math.abs(next[theme] - height) <= 1,
          theme + " " + id + " grew from " + height + " to " + next[theme] + " with " + reason);
      }
    };
    await page.setViewportSize({ width: 375, height: 900 });
    compare(await sizes(), "more space");
    // Simulate older WebKit resolving the default dialog height to the
    // available space. Any explicit sizing rule can override this default.
    const fallback = await page.addStyleTag({content: ":where(dialog[open]) { block-size: 100% }"});
    try {
      compare(await sizes(), "a stretching browser default");
    } finally {
      await fallback.evaluate(node => node.remove());
    }
    await panel.locator('form[method="dialog"] button').click();
    await panel.waitFor({state: "detached"});
  }
}

// UX-14. A short viewport leaves the buttons on the last line of the draft.
// Check the mounted LiveView and the actual field sizing in both engines.
async function checkComposer(page) {
  const original = page.viewportSize();
  const size = { width: 375, height: 354 };
  const measure = () => page.evaluate(() => {
    const rect = selector => document.querySelector(selector).getBoundingClientRect();
    const area = rect(".ac-input-area");
    return {
      edges: [area.left, innerWidth - area.right, innerHeight - area.bottom],
      buttons: [rect("#attach-button").bottom, rect("#send-message-button").bottom],
      solid: [".ac-input-area", ".ac-composer"].some(selector => {
        const el = document.querySelector(selector);
        return [null, "::after"].some(pseudo =>
          getComputedStyle(el, pseudo).backgroundColor !== "rgba(0, 0, 0, 0)");
      }),
    };
  });
  await page.setViewportSize(size);
  await page.waitForFunction(() => Math.abs(document.querySelector(".ac-chat").clientHeight - innerHeight) <= 1);
  await page.fill("#message-input", "One");
  const single = await measure();
  await page.fill("#message-input", "One\nTwo\nThree");
  const multi = await measure();
  for (const row of [single, multi]) {
    assert.ok(row.solid && row.edges.every(gap => Math.abs(gap) <= 1), "composer meets the viewport edges");
    assert.ok(row.buttons.every(bottom => bottom > 0 && bottom <= size.height), "controls stay visible");
  }
  assert.deepEqual(multi.buttons, single.buttons, "typing more lines must not move the controls");
  await page.fill("#message-input", "家族と話す\n".repeat(24));
  assert.deepEqual((await measure()).buttons, single.buttons, "long drafts moved Send");
  assert.ok(await page.locator("#message-input").evaluate(field =>
    field.scrollHeight > field.clientHeight && field.clientWidth >= field.scrollWidth - 1),
    "the long draft should scroll inside the field");
  // Model a future secondary action alongside on-device dictation. The
  // app must not need a special width for a particular set of controls.
  for (const [width, height, scale] of [[320, 354, 1], [375, 354, 1.5], [320, 420, 2]]) {
    await page.setViewportSize({width, height});
    await page.waitForFunction(() => Math.abs(document.querySelector(".ac-chat").clientHeight - innerHeight) <= 1);
    const errors = await page.evaluate(scale => {
      const root = document.documentElement;
      const chat = document.querySelector(".ac-chat");
      const input = document.querySelector("#message-input");
      const mic = document.querySelector("#dictation [data-mic]");
      const send = document.querySelector("#send-message-button");
      const extra = document.createElement("button");
      extra.type = "button";
      extra.className = mic.className;
      const original = [root.style.fontSize, chat.dataset.appearance, input.value, mic.hidden];
      const errors = [];
      try {
        root.style.fontSize = scale * 100 + "%";
        input.value = "";
        mic.hidden = false;
        send.before(extra);
        for (const option of chat.querySelectorAll(".appearance-options input")) {
          if (!option.value) continue;
          chat.dataset.appearance = option.value;
          const check = (ok, detail) => { if (!ok) errors.push(option.value + " " + detail); };
          const form = input.form;
          check(input.scrollHeight <= input.clientHeight + 2, "clipped placeholder");
          check(form.scrollWidth <= form.clientWidth + 1, "action overflow");
          check(chat.querySelector(".ac-chat-scroll").clientHeight >= parseFloat(getComputedStyle(input).lineHeight),
            "no room to read");
          for (const button of [form.querySelector("#attach-button"), mic, extra, send]) {
            const r = button.getBoundingClientRect();
            const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
            check(button.contains(hit) && Math.min(r.width, r.height) >= 44, "unreachable action");
          }
        }
      } finally {
        extra.remove();
        [root.style.fontSize, chat.dataset.appearance, input.value, mic.hidden] = original;
      }
      return errors;
    }, scale);
    assert.deepEqual(errors, [], width + " at " + scale + ": " + errors.join(", "));
  }
  await page.fill("#message-input", "");
  let previous;
  for (const width of [1024, 1440, 1920]) {
    await page.setViewportSize({width, height: 900});
    const layout = await page.evaluate(() => {
      const rect = selector => document.querySelector(selector).getBoundingClientRect();
      const area = rect(".ac-input-area");
      const pane = document.querySelector(".ac-chat-scroll");
      const style = getComputedStyle(pane);
      return {
        edges: [".ac-chat", ".ac-chat-header", ".ac-chat-scroll"].flatMap(selector =>
          [rect(selector).left, innerWidth - rect(selector).right]),
        content: pane.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight),
        center: (area.left + area.right - innerWidth) / 2,
        width: area.width / parseFloat(getComputedStyle(document.documentElement).fontSize),
        ordered: rect("#message-input").right <= rect("#attach-button").left &&
          rect("#attach-button").right <= rect("#send-message-button").left,
      };
    });
    assert.ok(layout.edges.every(gap => Math.abs(gap) <= 1), "chat fills the window at " + width);
    assert.ok(Math.abs(layout.center) <= 1 && layout.width <= 40 && layout.ordered,
      "the desktop draft is centered, capped and followed by Attach and Send");
    if (previous) {
      assert.ok(layout.content > previous.content, "the conversation grows with the window");
      assert.equal(layout.width, previous.width, "the composer stays at its cap");
    }
    previous = layout;
  }
  await page.setViewportSize(original);
}

// UX-23. A file interrupts the turn, even when all rows share a sender.
// Check actual painted styles on both sides, including logical corners.
async function checkTurns(page) {
  const results = await page.locator(".ac-chat").evaluate(chat => {
    const { appearance } = chat.dataset;
    const dir = chat.dir;
    const rows = [...chat.querySelectorAll("#messages-list [data-message-body]")];
    const [before, file, first, middle, last] = rows.slice(-5);
    const style = (el, pseudo) => getComputedStyle(el, pseudo);
    const results = [];
    for (const direction of ["ltr", "rtl"]) {
      chat.dir = direction;
      chat.dataset.appearance = "meadow";
      const tails = [before, first, middle, last].map(el => style(el, "::after").content !== "none");
      const fileShadow = style(file).filter;
      const shadow = style(last).filter;
      chat.dataset.appearance = "cutout";
      const cuts = [first, middle, last].map(el => style(el, "::before").clipPath);
      const mirrored = parseFloat(style(last, "::before").scale) < 0;
      chat.dataset.appearance = "homelab";
      const outgoing = first.closest("[data-side]").dataset.side === "outgoing";
      const side = outgoing ? "End" : "Start";
      const corners = [first, middle, last].map(el =>
        ["Start", "End"].map(edge => parseFloat(style(el)["border" + edge + side + "Radius"])));
      results.push({ tails, fileShadow, shadow, cuts, mirrored, outgoing, direction, corners });
    }
    chat.dataset.appearance = appearance;
    if (dir) chat.dir = dir;
    else chat.removeAttribute("dir");
    return results;
  });
  for (const { tails, fileShadow, shadow, cuts, mirrored, outgoing, direction, corners } of results) {
    assert.deepEqual(tails, [true, false, false, true], "only a turn ending gets a wisp");
    assert.equal(fileShadow, "none");
    assert.match(shadow, /drop-shadow/);
    assert.equal(new Set(cuts).size, 3, "each position has a distinct cut");
    const points = cuts.map(cut => cut.split(","));
    assert.deepEqual(points.map(p => p.length), [4, 4, 6], "only the last cut has a notch");
    assert.equal(parseFloat(points[2].at(-2)), 0, "the notch starts on the left before mirroring");
    assert.equal(mirrored, direction === "ltr" ? outgoing : !outgoing, "the notch faces the sender");
    const [[top, join], [above, below], [end, bottom]] = corners;
    assert.ok(top > join && join === above && above === below && below === end && end < bottom,
      "the inner corners meet on the sender side");
  }
}

// Inspect the handoff while it is happening. A final history comparison
// alone cannot detect a missing frame or a second, briefly visible copy.
async function checkFlow(a, b) {
  const pane = a.locator("#messages-scroll-container");
  const input = a.locator("#message-input");
  const original = a.viewportSize();
  await a.setViewportSize({ width: 393, height: 354 });
  const latest = () => a.waitForFunction(() => {
    const el = document.querySelector("#messages-scroll-container");
    return el.scrollHeight > el.clientHeight + 60 &&
      Math.abs(el.scrollHeight - el.clientHeight - el.scrollTop) <= 1;
  });
  await latest();
  const arrow = a.locator("#chat-latest");
  const bounds = () => pane.evaluate(el => [
    el.clientHeight, document.querySelector(".ac-input-area").getBoundingClientRect().top,
  ]);
  const initial = await bounds();
  assert.ok(await arrow.isHidden());
  const readEarlier = async () => {
    await pane.evaluate(el => { el.scrollTop -= 55; });
    await a.waitForFunction(() => {
      const button = document.querySelector("#chat-latest");
      const style = getComputedStyle(button);
      return style.visibility === "visible" && style.opacity === "1" && style.pointerEvents !== "none";
    });
  };
  // Exercise jump focus against the loaded history before send animations.
  await readEarlier();
  await arrow.press("Enter");
  await latest();
  assert.ok(await pane.evaluate(el => el === document.activeElement &&
    getComputedStyle(el).outlineStyle !== "none"), "keyboard jump lost visible focus");
  await a.locator('[aria-controls="appearance-picker"]').focus();
  await readEarlier();
  await arrow.tap();
  await latest();
  assert.ok(await pane.evaluate(el => el !== document.activeElement), "tap focused the transcript");
  await input.fill("Next reply");
  await readEarlier();
  assert.deepEqual(await bounds(), initial, "showing the arrow must not shrink the transcript");
  assert.ok(await arrow.evaluate(button => {
    const rect = el => el.getBoundingClientRect();
    const hit = rect(button);
    const chat = rect(button.closest(".ac-chat"));
    const list = rect(document.querySelector("#messages-scroll-container"));
    const disc = parseFloat(getComputedStyle(button, "::before").width);
    return !button.textContent.trim() && hit.top >= list.top && hit.bottom <= list.bottom &&
      Math.abs(hit.left + hit.right - chat.left - chat.right) <= 1 &&
      hit.width >= 44 && hit.height >= 44 && disc >= 32 && disc <= 36;
  }), "the small centered arrow floats inside the transcript with a full touch target");
  const label = await arrow.getAttribute("aria-label");
  assert.equal(await arrow.getAttribute("data-new"), null);
  const before = await pane.evaluate(el => el.scrollTop);
  await a.evaluate(() => { window.switchOnArrival = true; });
  await b.fill("#message-input", "Still reading");
  await b.press("#message-input", "Enter");
  await a.locator("#messages-list").getByText("Still reading", { exact: true }).waitFor();
  assert.ok(Math.abs(before - await pane.evaluate(el => el.scrollTop)) <= 1, "arrival moved the reader");
  assert.equal(await a.evaluate(() => window.switchOnArrival), false, "no live push exercised the appearance change");
  await a.locator("#chat-latest[data-new]").waitFor();
  assert.notEqual(await arrow.getAttribute("aria-label"), label);
  await arrow.click();
  await latest();
  await arrow.waitFor({ state: "hidden" });
  assert.equal(await arrow.getAttribute("data-new"), null);
  assert.equal(await arrow.getAttribute("aria-label"), label);
  assert.equal(await input.inputValue(), "Next reply");
  assert.ok(await input.evaluate(el => el === document.activeElement), "the jump stole typing focus");
  await readEarlier();
  await a.click("#send-message-button");
  await latest();
  await a.locator("#messages-list").getByText("Next reply", { exact: true }).waitFor();
  assert.ok(await input.evaluate(el => el === document.activeElement), "Send lost typing focus");
  await input.fill("A second reply");
  await pane.evaluate(el => {
    const anchor = el.querySelector("#messages-list").lastElementChild;
    const gaps = [];
    const positions = [];
    window.pauseText = true;
    const sample = () => {
      const nodes = [...el.querySelectorAll("[data-outbox-body], [data-encrypted-seq]")]
        .filter(n => n.textContent === "A second reply" && n.getClientRects().length);
      if (nodes.length !== 1) gaps.push(nodes.length);
    };
    // Resize observers run after the browser lays out the frame. A raw
    // animation-frame callback can see WebKit's temporary scroll clamp.
    const observer = new ResizeObserver(() => positions.push(anchor.getBoundingClientRect().top));
    const frame = () => { sample(); window.flowFrame = requestAnimationFrame(frame); };
    document.addEventListener("submit", () => {
      observer.observe(el.querySelector("#outbox"));
      observer.observe(el.querySelector("#messages-list"));
      window.flowFrame = requestAnimationFrame(frame);
    }, { once: true, capture: true });
    window.finishFlow = () => {
      cancelAnimationFrame(window.flowFrame);
      observer.disconnect();
      sample();
      return { gaps, positions };
    };
  });
  await input.press("Enter");
  await a.waitForFunction(() => !!window.resumeText);
  await a.evaluate(() => new Promise(resolve => requestAnimationFrame(() => {
    window.resumeText();
    resolve();
  })));
  await a.locator("#messages-list").getByText("A second reply", { exact: true }).waitFor();
  await latest();
  const { gaps, positions } = await a.evaluate(() => window.finishFlow());
  assert.deepEqual(gaps, [], "every sampled frame contains one visible reply");
  assert.ok(positions.length > 0 && positions.every((y, i) => !i || y <= positions[i - 1] + 1),
    "earlier messages reversed direction during confirmation: " + positions);
  assert.ok(await input.evaluate(el => el === document.activeElement), "Enter lost typing focus");
  await a.locator(".ac-chat-time:visible").last().click();
  await latest();
  await input.fill("One\nTwo\nThree\nFour\nFive\nSix\nSeven");
  await a.setInputFiles("#attach-input", [1, 2, 3, 4].map(n => ({
    name: "Schedule " + n + ".txt", mimeType: "text/plain", buffer: Buffer.from("plans"),
  })));
  const more = a.locator("[data-file-more]");
  await more.waitFor();
  const count = await a.locator(".ac-transfer:not([inert])").count();
  assert.ok(count > 0 && count < 4);
  assert.equal((await more.innerText()).trim(), "+" + (4 - count));
  assert.ok(await a.locator("[data-file-list]").evaluate(list =>
    list.scrollWidth <= list.clientWidth + 1 && list.scrollHeight <= list.clientHeight + 1),
    "the draft fits on one row without clipped cards");
  await more.click();
  const review = a.locator("[data-file-dialog]");
  await review.waitFor();
  assert.deepEqual(await review.locator("[data-file-name]").allTextContents(),
    [1, 2, 3, 4].map(n => "Schedule " + n + ".txt"));
  await review.locator("[data-file-remove]").first().click();
  await a.keyboard.press("Escape");
  await review.waitFor({state: "hidden"});
  await a.locator('[role="status"] [data-file-list]').waitFor();
  assert.equal(await a.locator("[data-file-remove]").count(), 3);
  assert.equal(await input.inputValue(), "One\nTwo\nThree\nFour\nFive\nSix\nSeven");
  while (await a.locator("[data-file-remove]").count())
    await a.locator(".ac-transfer:not([inert]) [data-file-remove]").last().click();
  await a.setViewportSize(original);
  await input.fill("Private draft");
  for (const type of ["family", "direct"]) {
    await a.click(".ac-chat-details-trigger");
    await a.getByText("Open " + type + " chat", { exact: true }).click();
    await a.waitForSelector('[data-conversation-type="' + type + '"][data-channel-state="joined"]');
    assert.equal(await input.inputValue(), type === "direct" ? "Private draft" : "");
  }
  console.log("ok   typing focus, reading position, handoff, attachment strip and draft isolation");
}

// Exercise the Phoenix composer and delivery with synthetic recognition
// events. No permissions, real microphones or speech services in CI.
async function checkDictation(a, b) {
  await a.addInitScript(() => {
    Object.defineProperty(navigator, "mediaDevices", { configurable: true,
      value: { enumerateDevices: async () => [{ kind: "audioinput" }] } });
    class LocalSpeech {
      static async available(options) { return options.processLocally ? "available" : "unavailable"; }
      start() {
        if (!this.processLocally) throw new Error("Expected local recognition");
        window.speechTest = this;
        this.onstart();
      }
      stop() { this.onend(); }
      abort() {}
    }
    LocalSpeech.prototype.processLocally = false;
    Object.defineProperty(window, "SpeechRecognition", { value: LocalSpeech, configurable: true });
  });
  await a.reload({ waitUntil: "networkidle" });
  await a.waitForSelector('[data-conversation-type="direct"][data-channel-state="joined"]');
  const input = a.locator("#message-input");
  await input.fill("Meet at noon");
  await input.evaluate(el => el.setSelectionRange(8, 12));
  await a.click("[data-mic]");
  await a.evaluate(() => {
    window.speechTest.onresult({ results: [{ 0: { transcript: "tomorrow" }, isFinal: false }] });
    window.speechTest.onend();
  });
  assert.equal(await input.inputValue(), "Meet at noon");
  await a.reload({ waitUntil: "networkidle" });
  await a.waitForSelector('[data-conversation-type="direct"][data-channel-state="joined"]');
  assert.equal(await input.inputValue(), "Meet at noon", "interim speech entered the saved draft");
  await input.evaluate(el => el.setSelectionRange(8, 12));
  await a.click("[data-mic]");
  await a.evaluate(() => window.speechTest.onerror({ error: "not-allowed" }));
  await a.waitForSelector('#dictation-status [data-problem="permission"]:visible');
  assert.ok(await a.locator('#dictation-status [data-problem="permission"] [aria-hidden="true"] svg').isVisible());
  assert.ok(await a.locator("#dictation-status").evaluate(host => {
    const notice = host.querySelector(".ac-recovery");
    const action = notice.querySelector("button");
    const original = host.dir;
    const aligned = ["ltr", "rtl"].every(dir => {
      host.dir = dir;
      const edge = dir === "rtl" ? "right" : "left";
      return Math.abs(host.getBoundingClientRect()[edge] - notice.getBoundingClientRect()[edge]) < 1 &&
        action.getBoundingClientRect().width >= 44;
    });
    if (original) host.dir = original;
    else host.removeAttribute("dir");
    return aligned;
  }), "the mic notice starts at the leading edge and keeps a full dismiss target");
  assert.equal(await input.inputValue(), "Meet at noon");
  await input.evaluate(el => el.setSelectionRange(8, 12));
  await a.click("[data-mic]");
  await a.evaluate(() => {
    window.speechTest.onresult({ results: [
      { 0: { transcript: "the park" }, isFinal: true },
      { 0: { transcript: "tomorrow" }, isFinal: false },
    ] });
    window.speechTest.onerror({ error: "aborted" });
    window.speechTest.onend();
    document.querySelector("#message-form").requestSubmit();
  });
  assert.ok(await a.locator('#dictation-status [data-problem="review"]').isVisible());
  assert.equal(await input.inputValue(), "Meet at noon");
  assert.equal(await a.locator("#dictation [data-stable]").textContent(), "Meet at the park");
  assert.equal(await a.locator("#dictation [data-partial]").textContent(), "");
  assert.ok(await a.locator("#send-message-button").isHidden());
  await a.click("#dictation [data-finish]");
  assert.equal(await input.inputValue(), "Meet at the park");
  await a.click("#dictation [data-undo]");
  assert.equal(await input.inputValue(), "Meet at noon");
  await a.click("[data-mic]");
  await a.evaluate(() => {
    window.speechTest.onresult({ results: [{ 0: { transcript: "ten" }, isFinal: true }] });
    document.querySelector("#message-form").requestSubmit();
  });
  assert.equal(await input.inputValue(), "Meet at noon");
  assert.ok(await a.locator("#send-message-button").isHidden());
  await a.click("#dictation [data-finish]");
  assert.equal(await input.inputValue(), "Meet at ten");
  await input.fill("Meet at ten tomorrow");
  await a.waitForTimeout(450);
  assert.equal(await b.locator("#messages-list").getByText(/^Meet at/).count(), 0);
  // Fail the pending bubble once. Check the actual receiving client as
  // well as the fault, so a missing renderer cannot make this test pass.
  await a.evaluate(() => {
    const template = document.querySelector("#outbox-entry-template").content.firstElementChild;
    window.testUnsend = true;
    window.failedPendingBubble = false;
    template.cloneNode = () => {
      delete template.cloneNode;
      window.failedPendingBubble = true;
      throw new Error("test pending bubble failure");
    };
  });
  await a.click("#send-message-button");
  assert.ok(await a.evaluate(() => window.failedPendingBubble));
  await b.locator("#messages-list").getByText("Meet at ten tomorrow", { exact: true }).waitFor();
  assert.equal(await input.inputValue(), "");
  console.log("ok   the message arrived despite a failed pending bubble");
  console.log("ok   denied mic kept the draft and only the edited, explicitly sent message arrived");
}

// A second tab cannot check the device until the first releases its lock.
// Stall the real enrollment read, without blocking LiveView or the other tab.
async function checkDeviceHandoff(page) {
  const endpoint = "**/me/key_packages";
  const device = await page.locator("#kitchen-table-chat").getAttribute("data-device-id");
  let reads = 0;
  const stall = route => {
    if (route.request().method() === "GET") reads++;
    else return route.continue();
  };
  const peer = await page.context().newPage();
  // Hold the next owner's response until we have inspected both screens.
  // Its verified roster can immediately admit both tabs.
  const gate = Promise.withResolvers();
  await peer.route(endpoint, async route => {
    await gate.promise;
    await route.continue();
  });
  try {
    await page.route(endpoint, stall);
    await Promise.all([
      page.waitForRequest(endpoint),
      page.reload({ waitUntil: "commit" }),
    ]);
    await peer.goto(new URL("/ja/", page.url()).href);
    await peer.waitForSelector("[data-busy-tab]:visible");
    for (const tab of [peer, page]) {
      assert.equal(await tab.locator("#message-input:visible, #entry-actions a[href$='/logout']:visible").count(), 0);
    }
    await page.waitForSelector("#entry-error");
    assert.equal(reads, 2, "retry just the stalled device read once");
    assert.equal(await peer.locator("#message-input:visible").count(), 0);
    await page.unroute(endpoint, stall);
    await page.click("#entry-actions a:first-child");
    await page.waitForSelector("#entry-check");
    gate.resolve();
    await peer.waitForSelector("#message-input");
    assert.equal(await peer.locator("#kitchen-table-chat").getAttribute("data-device-id"), device);
    await page.waitForSelector("#message-input");
    assert.equal(await page.locator("#kitchen-table-chat").getAttribute("data-device-id"), device);
  } finally {
    gate.resolve();
    await page.unroute(endpoint, stall);
    await peer.close();
  }
  console.log("ok   a stalled device check released the other tab and retry kept the same device");
}

async function run(a, b, sql, checkDelivery) {
  await checkSettingsMotion(a);
  const verifyAlerts = require("../../notifications/browser").observe(a, b);
  await a.addInitScript(faults);
  await checkDeviceHandoff(a);
  for (const page of [a, b]) {
    await page.locator(".phx-connected").first().waitFor({ state: "attached" });
  }
  const send = async (page, text, peer) => {
    await page.fill("#message-input", text);
    await page.click("#send-message-button");
    if (peer) await peer.locator("#messages-list").getByText(text, { exact: true }).waitFor();
  };
  await a.locator("#empty-state .ac-chat-emblem").waitFor();
  assert.equal((await a.locator("#empty-state").innerText()).trim(), "");
  await checkFocus(a);
  await checkHeading(a);
  await checkSchemes(a);
  await checkComposer(a);
  const positions = require("./progress");
  const ann = await positions(a, sql);
  const ben = await positions(b, sql);
  await ben.hide();
  await send(a, "hi from ann", b);
  await ben.deliveredInBackground();
  for (const page of [a, b]) {
    await page.locator("#messages-list .ac-chat-day time").first().waitFor();
    assert.equal(await page.locator("#empty-state").count(), 0);
  }
  await a.click(".ac-chat-details-trigger");
  await a.waitForSelector("#chat-details[open]");
  await send(b, "hi from ben", a);
  await ann.markBehindDialog();
  assert.equal(await a.evaluate(() => window.permissionRequests), 0);
  await a.evaluate(() => { window.repeatPost = true; });
  await send(a, "one reply", b);
  await a.waitForFunction(() => !!window.replies);
  assert.deepEqual(await a.evaluate(() => window.replies), [201, 200, true, true]);
  console.log("ok   repeated POST acknowledged the same message");

  await ben.pauseDownloadsOnReload();
  await b.evaluate(interruptReceive);
  await send(a, "across a restart");
  await b.waitForFunction(() => window.receiveAborted === true);
  await b.reload({ waitUntil: "networkidle" });
  await b.locator("#messages-list").getByText("across a restart", { exact: true }).waitFor();
  await ben.caughtUp();
  console.log("ok   recovered the interrupted receive");

  await ben.holdOriginal(() => checkDelivery(a, b));
  await verifyAlerts({ retry: true });
  const texts = ["hi from ann", "hi from ben", "one reply", "across a restart",
    "the file first", "then this text", "small text after refusal"];
  const stored = JSON.parse(sql("select json_agg(json_build_object('seq',message_seq,'id',client_message_id) order by message_seq) from messages where kind='application'"));
  for (const page of [a, b]) {
    await page.reload({ waitUntil: "networkidle" });
    const slots = page.locator("#messages-list [data-encrypted-seq]");
    await slots.filter({ hasText: texts.at(-1) }).waitFor();
    await page.waitForFunction(() => [...document.querySelectorAll("#messages-list [data-encrypted-seq]")]
      .every(s => s.textContent.trim().length > 0));
    const visible = await slots.evaluateAll(nodes => nodes.map(slot => ({
      seq: Number(slot.dataset.encryptedSeq),
      id: slot.closest("[data-client-id]")?.dataset.clientId,
      text: (slot.querySelector(".ac-attachment-caption") ?? slot).textContent.trim(),
    })));
    compare(stored, visible, texts);
    assert.equal(await page.locator("#outbox [data-client-id]").count(), 0);
  }
  console.log("ok   both reloaded histories match all seven stored rows");
  await send(a, "third in a row", b);
  await a.locator("#messages-list").getByText("third in a row", { exact: true }).waitFor();
  for (const page of [a, b]) await checkTurns(page);
  console.log("ok   text turns on each side of a file, LTR and RTL");
  await checkFlow(a, b);
  await checkDictation(a, b);

  // MSG-09. Check the original node too: replacing the Phoenix row alone
  // can hide stale text while a pending read still holds the old slot.
  const last = b.locator("#messages-list [data-encrypted-seq]").filter({ hasText: "Meet at ten tomorrow" });
  const original = await last.elementHandle();
  await a.waitForFunction(() => !!window.unsendTestMessage);
  assert.equal(await a.evaluate(() => window.unsendTestMessage()), 200);
  for (const page of [a, b]) {
    await page.locator("#messages-list").getByText("Message removed", { exact: true }).waitFor();
    assert.equal(await page.locator("#messages-list").getByText("Meet at ten tomorrow").count(), 0);
  }
  assert.equal(await original.textContent(), "");
  await b.reload({ waitUntil: "networkidle" });
  await b.locator("#messages-list").getByText("Message removed", { exact: true }).waitFor();
  assert.equal(await last.count(), 0);
  console.log("ok   unsend clears the original slot and survives reload");
}

module.exports = { run, faults };
if (require.main === module) {
  const rows = [{ seq: 1, id: "a" }, { seq: 2, id: "b" }];
  const view = rows.map(row => ({ ...row, text: row.id }));
  const texts = ["a", "b"];
  compare(rows, view, texts);
  for (const broken of [[view[0]], [view[0], view[0]], [...view].reverse()]) {
    assert.throws(() => compare(rows, broken, texts), assert.AssertionError);
  }
  console.log("ok   rejected missing, duplicate and reordered rows");
}

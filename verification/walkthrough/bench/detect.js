#!/usr/bin/env node
// Scripted detector for the planted bugs (the answer key's own check).
// Needs a fresh, empty app. Prints one line per bug: PRESENT or absent.
//   PSQL="docker exec pg psql -U famichat -d bug_test" node detect.js http://localhost:9002
// On a clean build every bug must be "absent"; on the bugged build every bug
// must be "PRESENT". bench/verify.sh runs both.
const { chromium } = require("playwright");
const { execSync } = require("child_process");
const base = process.argv[2] || "http://localhost:9000";
const PSQL = process.env.PSQL;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function person(browser) {
  const ctx = await browser.newContext();
  const p = await ctx.newPage();
  const cdp = await ctx.newCDPSession(p);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true } });
  return p;
}

(async () => {
  const browser = await chromium.launch();
  const r = {};
  // Admin "Mum" sets up the family and makes an invite; "Grandpa" joins.
  const a = await person(browser);
  await a.goto(`${base}/`, { waitUntil: "networkidle" });
  await a.locator("input[type=text]").nth(0).fill("Mum");
  await a.locator("input[type=text]").nth(1).fill("The Rileys");
  await a.locator("form button").first().click(); await sleep(1500);
  await a.getByRole("button", { name: /passkey/i }).click(); await sleep(3000);
  await a.getByRole("button", { name: /invite/i }).click(); await sleep(800);
  const invite = (await a.locator("input[type=text]").first().inputValue()).replace(/^https?:\/\/[^/]+/, base);
  const b = await person(browser);
  await b.goto(invite, { waitUntil: "networkidle" });
  await b.locator("#username").fill("Grandpa");
  await b.locator("form button").first().click(); await sleep(1500);
  await b.getByRole("button", { name: /passkey/i }).click(); await sleep(3500);
  await a.goto(`${base}/en`, { waitUntil: "networkidle" });
  await b.goto(`${base}/en`, { waitUntil: "networkidle" });
  await sleep(1000);

  // 01 + 02: Mum sends a 200-character message.
  const long = "L" + "x".repeat(198) + "Z";
  await a.locator("#message-input").pressSequentially(long, { delay: 0 });
  await a.locator("#message-input").press("Enter");
  await sleep(3000);
  const stored = execSync(`${PSQL} -At -c "select content from messages order by message_seq desc limit 1"`, { encoding: "utf8" }).trim();
  r["01-chat-truncates-long-messages"] = stored !== long;
  await b.reload({ waitUntil: "networkidle" }); await sleep(1000);
  const row = b.locator("#messages-list [data-role=message]").last();
  r["02-chat-incoming-shown-as-own"] = (await row.getAttribute("class") || "").includes("self-end");

  // 03: the used invite link, opened again by someone new.
  const c = await person(browser);
  await c.goto(invite, { waitUntil: "networkidle" });
  r["03-invite-link-reusable"] = (await c.locator("#username").count()) > 0;

  // 04: Grandpa is not an admin.
  await b.goto(`${base}/en/admin`, { waitUntil: "networkidle" }); await sleep(1000);
  r["04-admin-panel-open-to-everyone"] = (await b.getByText("Not authorized").count()) === 0;

  // 05: Japanese sign-in page.
  await c.goto(`${base}/ja/login`, { waitUntil: "networkidle" });
  r["05-ja-passkey-button-in-english"] = (await c.getByText("パスキーでサインイン").count()) === 0;

  // 06 + 08: HTTP status and type of unknown pages.
  const page404 = await fetch(`${base}/en/nonexistent-page`);
  r["06-page-not-found-crashes"] = page404.status !== 404;
  const api404 = await fetch(`${base}/api/v1/nonexistent`);
  r["08-api-unknown-route-returns-html"] = !(api404.status === 404 && (api404.headers.get("content-type") || "").includes("json"));

  // 07: Mum signs out, then opens home again.
  await a.goto(`${base}/en/logout`, { waitUntil: "networkidle" });
  await a.goto(`${base}/en`, { waitUntil: "networkidle" });
  r["07-sign-out-keeps-session"] = !a.url().includes("/login");

  for (const k of Object.keys(r).sort()) console.log(`${k}: ${r[k] ? "PRESENT" : "absent"}`);
  await browser.close();
})().catch((e) => { console.error(e); process.exit(2); });

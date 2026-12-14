// DEV-07 feasibility test only. One virtual authenticator, three isolated web
// origins under one RP. No server, real accounts, or credential export.
// The proposed user handle is a commitment to the first device's public
// identity. FamiChat's current UUID handles do not have this property.
const assert = require("node:assert/strict");
const path = require("node:path");
const { chromium } = require("playwright");

async function check(browser, {hasPrf, legacy = false}) {
  const page = await browser.newPage();
  const rp = "famichat.test";
  const core = path.resolve(__dirname, "../../../backend/assets/wasm/core");
  await page.route("**/*", route => {
    const file = new URL(route.request().url()).pathname;
    if (file === "/") return route.fulfill({ contentType: "text/html", body: "<title>Device test</title>" });
    if (file === "/famichat_mls_core.js" || file === "/famichat_mls_core_bg.wasm")
      return route.fulfill({ path: path.join(core, file) });
    return route.abort();
  });
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: {
    protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal", hasResidentKey: true,
    hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true, hasPrf,
  } });

  // Neither the passkey output nor any signing key crosses the test boundary.
  async function visit(name) {
    await page.goto(`https://${name}.${rp}/`);
    await page.evaluate(async rpId => {
      const { default: init, Core } = await import("/famichat_mls_core.js");
      await init();
      const bytes = text => new TextEncoder().encode(text);
      const random = () => crypto.getRandomValues(new Uint8Array(32));
      const fingerprint = identity => crypto.subtle.digest("SHA-256", bytes("test first device " + identity));
      const equal = (a, b) => !!a && a.byteLength === b.byteLength &&
        new Uint8Array(a).every((v, i) => v === new Uint8Array(b)[i]);
      const signIn = async () => {
        const credential = await navigator.credentials.get({publicKey: {
          rpId, challenge: random(), userVerification: "required", timeout: 5000,
          extensions: { prf: { eval: { first: bytes("test discovery") } } },
        }});
        const result = credential.getClientExtensionResults().prf?.results?.first;
        if (!result) return false;
        const key = await crypto.subtle.importKey("raw", result, {name: "HMAC", hash: "SHA-256"}, false, ["sign", "verify"]);
        window.tag = async text => [...new Uint8Array(await crypto.subtle.sign("HMAC", key, bytes(text)))];
        window.valid = (text, tag) => crypto.subtle.verify("HMAC", key, new Uint8Array(tag), bytes(text));
        window.original = async identity => equal(credential.response.userHandle, await fingerprint(identity));
        return true;
      };
      const sign = async (device, target) => {
        const signer = device.identity();
        const signature = device.approve(target);
        const proof = await tag(JSON.stringify(["reply", signer, target, signature]));
        return {signer, signature, proof};
      };
      window.fixture = {Core, random, fingerprint, rpId, signIn, sign};
    }, rp);
  }

  const user = crypto.randomUUID();
  await visit("first");
  await page.evaluate(async ({user, legacy}) => {
    const {Core, random, fingerprint, rpId} = fixture;
    const device = new Core(crypto.randomUUID(), user);
    localStorage.setItem("first", device.save());
    const uuid = Uint8Array.from(user.replaceAll("-", "").match(/../g), hex => parseInt(hex, 16));
    await navigator.credentials.create({publicKey: {
      rp: {id: rpId, name: "Fixture"}, challenge: random(), timeout: 5000,
      user: {id: legacy ? uuid : await fingerprint(device.identity()), name: "Test", displayName: "Test"},
      authenticatorSelection: {residentKey: "required", userVerification: "required"},
      pubKeyCredParams: [{type: "public-key", alg: -7}], extensions: {prf: {}},
    }});
  }, {user, legacy});

  await visit("joining");
  assert.equal(await page.evaluate(() => localStorage.getItem("first")), null);
  assert.equal(await page.evaluate(() => fixture.signIn()), hasPrf);
  if (!hasPrf) {
    await page.context().close();
    return;
  }
  const makeRequest = () => page.evaluate(async user => {
    const target = new fixture.Core(crypto.randomUUID(), user);
    localStorage.setItem("target", target.save());
    const identity = target.identity();
    return { identity, proof: await tag("request " + identity) };
  }, user);
  const request = await makeRequest();
  await visit("other");
  assert.equal(await page.evaluate(() => localStorage.getItem("target")), null);
  assert.equal(await page.evaluate(() => fixture.signIn()), true);
  const otherRequest = await makeRequest();
  assert.notEqual(request.identity, otherRequest.identity);
  // Negative control. A second holder can authenticate a response using
  // its own FamiChat identity and the very same symmetric key.
  const otherApproval = await page.evaluate(target =>
    fixture.sign(fixture.Core.load(localStorage.getItem("target")), target), request.identity);

  await visit("first");
  assert.equal(await page.evaluate(() => fixture.signIn()), true);
  const validRequest = r => page.evaluate(r => valid("request " + r.identity, r.proof), r);
  assert.equal(await validRequest(request), true);
  assert.equal(await validRequest(otherRequest), true);
  assert.equal(await validRequest({...request, identity: otherRequest.identity}), false);

  // The harness knows which request was intended. The shared key cannot
  // make this choice for the person, even if the relay shows just one.
  await page.evaluate(r => {
    const parent = fixture.Core.load(localStorage.getItem("first"));
    // Represent the explicit decision separately from receiving the request.
    const button = document.createElement("button");
    button.textContent = "Approve";
    document.body.append(button);
    window.decision = new Promise(resolve => {
      button.onclick = () => resolve(fixture.sign(parent, r.identity));
    });
  }, request);
  await page.getByRole("button", {name: "Approve"}).click();
  const approval = await page.evaluate(() => window.decision);
  assert.equal(await page.evaluate(a => {
    const parent = fixture.Core.load(localStorage.getItem("first"));
    return parent.verifies(a.signer, a.target, a.signature);
  }, {...approval, target: otherRequest.identity}), false);

  await visit("joining");
  assert.equal(await page.evaluate(() => fixture.signIn()), true);
  const evidence = await page.evaluate(async ({approval, otherApproval}) => {
    const target = fixture.Core.load(localStorage.getItem("target"));
    const inspect = async ({signer, signature, proof}) => ({
      sharedKey: await valid(JSON.stringify(["reply", signer, target.identity(), signature]), proof),
      validSignature: target.verifies(signer, target.identity(), signature),
      firstDevice: await original(signer),
    });
    return {approved: await inspect(approval), other: await inspect(otherApproval)};
  }, {approval, otherApproval});
  assert.deepEqual(evidence, {
    approved: {sharedKey: true, validSignature: true, firstDevice: !legacy},
    other: {sharedKey: true, validSignature: true, firstDevice: false},
  });
  await page.context().close();
}

(async () => {
  const browser = await chromium.launch();
  try {
    await check(browser, {hasPrf: true});
    await check(browser, {hasPrf: true, legacy: true});
    await check(browser, {hasPrf: false});
    console.log("Shared passkey, distinct device signers, original identity and missing PRF checked.");
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });

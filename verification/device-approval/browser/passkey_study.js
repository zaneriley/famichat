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
      const sign = async (device, attempt, target) => {
        const signer = device.identity();
        const signature = device.approve(target);
        const proof = await tag(JSON.stringify(["reply", attempt, signer, target, signature]));
        return {attempt, signer, signature, proof};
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

  // The first device initiates. Its challenge is fresh and public. The
  // service can forward it to both browsers, even if it shows only one reply.
  const attempt = await page.evaluate(() => {
    const id = crypto.randomUUID();
    localStorage.setItem("attempt", id);
    return id;
  });
  await visit("joining");
  assert.equal(await page.evaluate(() => localStorage.getItem("first")), null);
  assert.equal(await page.evaluate(() => fixture.signIn()), hasPrf);
  if (!hasPrf) {
    await page.context().close();
    return;
  }
  const makeRequest = () => page.evaluate(async ({user, attempt}) => {
    const target = new fixture.Core(crypto.randomUUID(), user);
    localStorage.setItem("target", target.save());
    const identity = target.identity();
    return { attempt, identity, proof: await tag(JSON.stringify(["request", attempt, identity])) };
  }, {user, attempt});
  const request = await makeRequest();
  // Test oracle only. Read the intended key directly from this device's
  // private store BEFORE the relay presents either of the signed-in peers.
  const intended = await page.evaluate(attempt => ({
    attempt,
    identity: fixture.Core.load(localStorage.getItem("target")).identity(),
  }), attempt);
  await visit("other");
  assert.equal(await page.evaluate(() => localStorage.getItem("target")), null);
  assert.equal(await page.evaluate(() => fixture.signIn()), true);
  const otherRequest = await makeRequest();
  assert.notEqual(request.identity, otherRequest.identity);
  // Negative control. A second holder can authenticate a response using
  // its own FamiChat identity and the very same symmetric key.
  const otherApproval = await page.evaluate(r =>
    fixture.sign(fixture.Core.load(localStorage.getItem("target")), r.attempt, r.identity), request);

  await visit("first");
  assert.equal(await page.evaluate(() => fixture.signIn()), true);
  const validRequest = r => page.evaluate(r =>
    valid(JSON.stringify(["request", r.attempt, r.identity]), r.proof), r);
  assert.equal(await validRequest(request), true);
  assert.equal(await validRequest(otherRequest), true);
  assert.equal(await validRequest({...request, identity: otherRequest.identity}), false);
  assert.equal(await validRequest({...request, attempt: crypto.randomUUID()}), false);

  // Test the additional assumption in TrustedStart.tla. The test supplies
  // the intended device independently. There is no such platform input yet.
  await page.evaluate(() => {
    const parent = fixture.Core.load(localStorage.getItem("first"));
    const button = document.createElement("button");
    button.disabled = true;
    button.textContent = "Approve";
    document.body.append(button);
    let reviewed;
    window.present = async (r, evidence) => {
      if (reviewed || r.attempt !== localStorage.getItem("attempt")) return;
      if (r.attempt !== evidence?.attempt || r.identity !== evidence.identity) return;
      if (!(await valid(JSON.stringify(["request", r.attempt, r.identity]), r.proof))) return;
      if (reviewed || r.attempt !== localStorage.getItem("attempt")) return;
      reviewed = r;
      button.disabled = false;
    };
    window.decision = new Promise(resolve => {
      button.onclick = () => {
        if (!reviewed || reviewed.attempt !== localStorage.getItem("attempt")) return;
        button.disabled = true;
        resolve(fixture.sign(parent, reviewed.attempt, reviewed.identity));
      };
    });
  });
  const approve = page.getByRole("button", {name: "Approve"});
  const present = (r, evidence) => page.evaluate(([r, e]) => window.present(r, e), [r, evidence]);
  await present(otherRequest); // Only the unintended request arrives.
  assert.equal(await approve.isEnabled(), false);
  await present(request, {...intended, attempt: crypto.randomUUID()});
  assert.equal(await approve.isEnabled(), false);
  await present(otherRequest, intended);
  assert.equal(await approve.isEnabled(), false);
  await present({...request, proof: otherRequest.proof}, intended);
  assert.equal(await approve.isEnabled(), false);
  await present(request, intended);
  assert.equal(await approve.isEnabled(), true);
  // Even a later valid review input cannot retarget an enabled button.
  await present(otherRequest, {attempt, identity: otherRequest.identity});
  await approve.click();
  assert.equal(await approve.isEnabled(), false);
  const approval = await page.evaluate(() => window.decision);
  assert.equal(await page.evaluate(a => {
    const parent = fixture.Core.load(localStorage.getItem("first"));
    return parent.verifies(a.signer, a.target, a.signature);
  }, {...approval, target: otherRequest.identity}), false);

  await visit("joining");
  assert.equal(await page.evaluate(() => fixture.signIn()), true);
  const evidence = await page.evaluate(async ({approval, otherApproval}) => {
    const target = fixture.Core.load(localStorage.getItem("target"));
    const inspect = async ({attempt, signer, signature, proof}) => ({
      sharedKey: await valid(JSON.stringify(["reply", attempt, signer, target.identity(), signature]), proof),
      validSignature: target.verifies(signer, target.identity(), signature),
      firstDevice: await original(signer),
    });
    return {
      approved: await inspect(approval),
      other: await inspect(otherApproval),
      retry: await inspect({...approval, attempt: crypto.randomUUID()}),
    };
  }, {approval, otherApproval});
  assert.deepEqual(evidence, {
    approved: {sharedKey: true, validSignature: true, firstDevice: !legacy},
    other: {sharedKey: true, validSignature: true, firstDevice: false},
    // v1 signs the two identities. It says nothing about a retry. The
    // symmetric tag detects editing but either passkey holder can make it.
    retry: {sharedKey: false, validSignature: true, firstDevice: !legacy},
  });
  await page.context().close();
}

(async () => {
  const browser = await chromium.launch();
  try {
    await check(browser, {hasPrf: true});
    await check(browser, {hasPrf: true, legacy: true});
    await check(browser, {hasPrf: false});
    console.log("Trusted start, competing replies, target binding, retry, legacy handle and missing PRF checked.");
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });

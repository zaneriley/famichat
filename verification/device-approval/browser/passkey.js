const assert = require("node:assert/strict");

module.exports = async function open(browser, passkey, options = {}) {
  const context = await browser.newContext({ ...options, viewport: { width: 390, height: 760 } });
  const page = await context.newPage();
  page.setDefaultTimeout(30000);
  const cdp = await context.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", {
    options: { protocol: "ctap2", transport: "internal", hasResidentKey: true,
      hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true },
  });
  if (passkey) await cdp.send("WebAuthn.addCredential", { authenticatorId, credential: passkey });
  async function readPasskey() {
    const { credentials } = await cdp.send("WebAuthn.getCredentials", { authenticatorId });
    assert.equal(credentials.length, 1);
    return credentials[0];
  }
  async function passkeyCount() {
    return (await cdp.send("WebAuthn.getCredentials", { authenticatorId })).credentials.length;
  }
  // Playwright has no Bluetooth or system camera. Simulate just the OS
  // transport between two disposable Chromium profiles. The first prompt
  // is cancelled. The original virtual authenticator signs the retry.
  async function useTestPhone(phone) {
    assert.equal(await passkeyCount(), 0);
    assert.equal(new URL(page.url()).origin, new URL(phone.url()).origin);
    await page.exposeFunction("testPhone", async (options) => {
      assert.deepEqual(options.hints, ["hybrid"]);
      await phone.bringToFront();
      try {
        return await phone.evaluate(async (options) => {
          const publicKey = PublicKeyCredential.parseRequestOptionsFromJSON(options);
          const response = await navigator.credentials.get({ publicKey });
          return response.toJSON();
        }, options);
      } finally {
        await page.bringToFront();
      }
    });
    await page.evaluate(() => {
      let cancelled = false;
      navigator.credentials.get = async ({ publicKey }) => {
        if (!cancelled) {
          cancelled = true;
          throw new DOMException("Cancelled", "NotAllowedError");
        }
        const encode = data => new Uint8Array(data).toBase64({ alphabet: "base64url", omitPadding: true });
        const decode = data => Uint8Array.fromBase64(data, { alphabet: "base64url" }).buffer;
        const signed = await window.testPhone({
          ...publicKey,
          challenge: encode(publicKey.challenge),
          allowCredentials: publicKey.allowCredentials.map(key => ({...key, id: encode(key.id)})),
        });
        const response = {};
        for (const field of ["authenticatorData", "clientDataJSON", "signature", "userHandle"])
          response[field] = signed.response[field] ? decode(signed.response[field]) : null;
        return {rawId: decode(signed.rawId), response};
      };
    });
  }
  return { page, readPasskey, passkeyCount, useTestPhone };
};

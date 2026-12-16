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
  return { page, readPasskey };
};

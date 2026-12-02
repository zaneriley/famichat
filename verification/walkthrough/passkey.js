// Adds a CDP virtual passkey authenticator to the current page, so passkey
// sign-up and sign-in work without a person. Run once per playwright-cli
// session (each session is one person, with its own passkeys):
//   playwright-cli -s=A run-code --filename=verification/walkthrough/passkey.js
// Run it again after tab-new: the authenticator belongs to one page.
async (page) => {
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", {
    options: { protocol: "ctap2", transport: "internal", hasResidentKey: true,
      hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true },
  });
  return { authenticatorId };
}

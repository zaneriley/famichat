/**
 * PasskeyLoginHook — Phoenix LiveView hook for WebAuthn assertion (login).
 *
 * Flow:
 * 1. On button click, push "passkey-loading" to LiveView
 * 2. POST /api/v1/auth/passkeys/assert/challenge (with CSRF token)
 * 3. Decode challenge options, call navigator.credentials.get(options)
 * 4. POST /api/v1/auth/passkeys/assert with the credential
 * 5. On success: navigate using the authenticated session cookie
 * 6. On error:  pushEvent("passkey-error",  { code: "ErrorName", message: "..." })
 */

import { clearChatDrafts } from "../chat_draft";
import {
  base64urlToBuffer,
  bufferToBase64url,
  getCsrfToken,
  withWebAuthnTimeout,
} from "./webauthn_helpers.js";

// ── Debug configuration ────────────────────────────────────────────────────────

const DEBUG = document.documentElement.dataset.debug === "true";

// ── Hook ───────────────────────────────────────────────────────────────────────

const PasskeyLoginHook = {
  mounted() {
    DEBUG && console.log("[PasskeyLogin] Hook mounted", { el: this.el.id });

    // The linking button also mounts during silent session recovery.
    if (!this.el.hasAttribute("data-link-new")) clearChatDrafts();
    this.onSignIn = (event) => {
      const button = event.target.closest("button");
      if (button && !this.inFlight)
        this._startFlow(button.id === "phone-login-btn");
    };
    this.el.addEventListener("click", this.onSignIn);
  },

  destroyed() {
    this.el.removeEventListener("click", this.onSignIn);
    this.attempt?.abort();
  },

  // ── Error helpers ──────────────────────────────────────────────────────────

  /**
   * Returns a structured { code, message } for a WebAuthn browser error.
   * The code is the raw DOMException name (e.g. "NotAllowedError") so the
   * Elixir side can normalize it. The message is a fallback for logging.
   */
  _errorPayload(err) {
    const code = err?.name || "UnknownError";
    return { code, message: err?.message || "unknown" };
  },

  /**
   * Returns a structured { code, message } for a server-side error.
   */
  _serverErrorPayload(code) {
    return { code: code || "server_error", message: code || "server_error" };
  },

  _report(event, data) {
    if (
      !this.el.hasAttribute("data-link-new") &&
      !this.el.hasAttribute("data-resume-family")
    )
      return this.pushEvent(event, data);
    if (event === "passkey-result") {
      window.location.reload();
      return;
    }
    const busy = event === "passkey-loading";
    this.el.disabled = busy;
    this.el.setAttribute("aria-busy", String(busy));
    this.el.parentElement.querySelector('[role="alert"]').hidden = busy;
  },

  // ── Main flow ──────────────────────────────────────────────────────────────

  async _startFlow(phone = false) {
    // Guard: WebAuthn requires a secure context (HTTPS or localhost)
    if (
      typeof navigator === "undefined" ||
      typeof navigator.credentials === "undefined" ||
      typeof navigator.credentials.get !== "function"
    ) {
      this._report("passkey-error", {
        code: "NotSupportedError",
        message: "WebAuthn API not available",
      });
      return;
    }

    this.inFlight = true;
    this.attempt = new AbortController();
    this._report("passkey-loading", { phone });

    try {
      // Step 1: obtain an assertion challenge from the server
      const challengeResponse = await this._fetchAssertionChallenge();
      if (!challengeResponse.ok) {
        const body = await challengeResponse.json().catch(() => ({}));
        const code = body?.error?.code ?? "challenge_failed";
        this._report("passkey-error", this._serverErrorPayload(code));
        return;
      }

      const challengeData = await challengeResponse.json();

      // The server wraps options under the "public_key_options" key.
      const publicKeyOptions = challengeData.public_key_options;
      const challengeHandle = challengeData.challenge_handle;

      if (!publicKeyOptions || !challengeHandle) {
        this._report(
          "passkey-error",
          this._serverErrorPayload("challenge_failed"),
        );
        return;
      }

      // Step 2: decode binary fields for the WebAuthn API
      // The OS owns the nearby authenticator transport, including any QR.
      // A hint never changes verification requirements or chat enrollment.
      const getOptions = {
        signal: this.attempt.signal,
        publicKey: {
          ...publicKeyOptions,
          ...(phone ? { hints: ["hybrid"] } : {}),
          // challenge must be an ArrayBuffer
          challenge: base64urlToBuffer(publicKeyOptions.challenge),
          // allowCredentials[].id must be ArrayBuffer
          allowCredentials: (publicKeyOptions.allowCredentials ?? []).map(
            (cred) => ({
              ...cred,
              id: base64urlToBuffer(cred.id),
            }),
          ),
        },
      };

      // Step 3: ask the browser / authenticator for a credential assertion
      let credential;
      try {
        credential = await withWebAuthnTimeout(
          navigator.credentials.get(getOptions),
        );
      } catch (err) {
        this._report("passkey-error", this._errorPayload(err));
        return;
      }

      if (!credential) {
        this._report("passkey-error", {
          code: "UnknownError",
          message: "navigator.credentials.get returned null",
        });
        return;
      }

      // Step 4: encode binary fields back to base64url for JSON transport
      const assertionPayload = {
        credential_id: bufferToBase64url(credential.rawId),
        challenge_handle: challengeHandle,
        authenticator_data: bufferToBase64url(
          credential.response.authenticatorData,
        ),
        client_data_json: bufferToBase64url(credential.response.clientDataJSON),
        signature: bufferToBase64url(credential.response.signature),
      };

      // Include userHandle for discoverable credential flow — the authenticator
      // returns the user.id set during registration so the server can identify
      // who is logging in without a prior username lookup.
      if (credential.response.userHandle) {
        assertionPayload.user_handle = bufferToBase64url(
          credential.response.userHandle,
        );
      }

      // Step 5: verify the assertion on the server
      if (this.el.hasAttribute("data-link-new"))
        assertionPayload.link_new_device = true;
      const assertResponse = await this._postAssert(assertionPayload);
      if (!assertResponse.ok) {
        const body = await assertResponse.json().catch(() => ({}));
        const code = body?.error?.code ?? "assert_failed";
        this._report("passkey-error", this._serverErrorPayload(code));
        return;
      }

      const sessionData = await assertResponse.json();
      const token = sessionData.access_token;

      if (!token) {
        this._report(
          "passkey-error",
          this._serverErrorPayload("assert_failed"),
        );
        return;
      }

      // Step 6: notify the LiveView — it will navigate to HomeLive
      this._report("passkey-result", {});
    } catch (err) {
      DEBUG && console.error("[PasskeyLogin] Error during flow:", err);
      this._report("passkey-error", this._errorPayload(err));
    } finally {
      this.attempt.abort();
      this.inFlight = false;
    }
  },

  // ── API calls ──────────────────────────────────────────────────────────────

  _fetchAssertionChallenge() {
    return fetch("/api/v1/auth/passkeys/assert/challenge", {
      method: "POST",
      credentials: "include",
      signal: this.attempt.signal,
      headers: {
        "Content-Type": "application/json",
        "x-csrf-token": getCsrfToken(),
      },
      // The server accepts an optional identifier; omit for device-resident keys.
      body: JSON.stringify({}),
    });
  },

  _postAssert(payload) {
    return fetch("/api/v1/auth/passkeys/assert", {
      method: "POST",
      credentials: "include",
      signal: this.attempt.signal,
      headers: {
        "Content-Type": "application/json",
        "x-csrf-token": getCsrfToken(),
      },
      body: JSON.stringify(payload),
    });
  },
};

export default PasskeyLoginHook;

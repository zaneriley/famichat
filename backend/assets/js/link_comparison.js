// Private preview only. This is a FamiChat protocol, not Matrix SAS.
// One opening per commitment, one fixed answer before opening. The relay
// never learns the secret behind the display or the signed MLS approval.
import { identity } from "./device_trust";

const version = "famichat-link-v1";
const bytes = (value) => new TextEncoder().encode(JSON.stringify(value));
const encode = (value) => btoa(String.fromCharCode(...new Uint8Array(value)));
function decode(value) {
  const raw = Uint8Array.from(atob(value), (c) => c.charCodeAt(0));
  check(encode(raw) === value);
  return raw;
}
function check(ok) {
  if (!ok) throw new Error("Device comparison failed");
}
const curve = { name: "ECDH", namedCurve: "P-256" };

export async function ephemeral(me) {
  const { publicKey, privateKey } = await crypto.subtle.generateKey(
    curve,
    false,
    ["deriveBits"],
  );
  const key = encode(await crypto.subtle.exportKey("raw", publicKey));
  return { privateKey, data: [identity(me), key] };
}

async function commitment(id, data) {
  return encode(
    await crypto.subtle.digest("SHA-256", bytes([version, "commit", id, data])),
  );
}

// The camera path assumes a private, authentic scan of the intended
// display. The relay sees the id and commitment but never this secret.
const scanVersion = "famichat-scan-v1";

function readScan(text, id, expected) {
  check(typeof text === "string" && text.length < 160);
  const fields = text.split(":");
  check(fields.length === 4 && fields[0] === scanVersion);
  check(fields[1] === id && fields[2] === expected);
  const secret = decode(fields[3]);
  check(secret.length === 32);
  return secret;
}

export async function establish(id, local, remote, joining, secret) {
  const [peer, key] = remote;
  const other = [identity(peer), key];
  const [me] = local.data;
  check(
    me.user_id === peer.user_id &&
      me.device_id !== peer.device_id &&
      me.signature_key !== peer.signature_key &&
      local.data[1] !== key,
  );
  const raw = decode(key);
  check(raw.length === 65 && raw[0] === 4);
  const api = crypto.subtle;
  const publicKey = await api.importKey("raw", raw, curve, false, []);
  const shared = await api.deriveBits(
    { name: "ECDH", public: publicKey },
    local.privateKey,
    256,
  );
  // Fixed-length inputs. Neither the SAS transcript nor a relay-provided
  // method flag alone can produce a camera-mode proof or reply.
  const input = secret
    ? new Uint8Array([...new Uint8Array(shared), ...secret])
    : shared;
  const material = await api.importKey("raw", input, "HKDF", false, [
    "deriveBits",
    "deriveKey",
  ]);
  const [target, signer] = joining ? [local.data, other] : [other, local.data];
  const transcript = bytes([
    secret ? scanVersion : version,
    id,
    target,
    signer,
  ]);
  const salt = await api.digest("SHA-256", transcript);
  const derive = (purpose) => ({
    name: "HKDF",
    hash: "SHA-256",
    salt,
    info: bytes([version, purpose]),
  });
  let digits;
  if (!secret || id.startsWith("signin-v1/")) {
    const random = new DataView(
      await api.deriveBits(derive("display"), material, 256),
    );
    // Reject the incomplete top range instead of biasing low numbers.
    for (let i = 0; i < 32; i += 4) {
      const n = random.getUint32(i);
      if (n < 4294000000) {
        digits = String(n % 1000000).padStart(6, "0");
        break;
      }
    }
    check(digits);
  }
  const proof = await api.deriveKey(
    derive("new-device"),
    material,
    { name: "HMAC", hash: "SHA-256" },
    false,
    [joining ? "sign" : "verify"],
  );
  const grant = await api.deriveKey(
    derive("trusted-device"),
    material,
    { name: "AES-GCM", length: 256 },
    false,
    [joining ? "decrypt" : "encrypt"],
  );
  const cipher = (iv) => ({ name: "AES-GCM", iv, additionalData: transcript });
  function validate(text) {
    const { signer: parent } = JSON.parse(text);
    check(JSON.stringify(identity(parent)) === JSON.stringify(signer[0]));
    return text;
  }
  if (joining)
    return {
      digits,
      reveal: JSON.stringify([
        target,
        encode(await api.sign("HMAC", proof, transcript)),
      ]),
      async open(text) {
        const data = decode(text);
        const result = await api.decrypt(
          cipher(data.slice(0, 12)),
          grant,
          data.slice(12),
        );
        return validate(new TextDecoder().decode(result));
      },
    };
  return {
    digits,
    verify: (mac) => api.verify("HMAC", proof, decode(mac), transcript),
    async seal(approve) {
      const signed = validate(await approve(JSON.stringify(target[0])));
      const iv = crypto.getRandomValues(new Uint8Array(12));
      const encrypted = await api.encrypt(
        cipher(iv),
        grant,
        new TextEncoder().encode(signed),
      );
      return encode([...iv, ...new Uint8Array(encrypted)]);
    },
  };
}

export async function startComparison(me) {
  const id = crypto.randomUUID().replaceAll("-", "");
  const local = await ephemeral(me);
  let opened = false;
  let secret;
  const digest = await commitment(id, local.data);
  return {
    id,
    commitment: digest,
    forCamera() {
      check(!opened && !secret);
      secret = crypto.getRandomValues(new Uint8Array(32));
      return [scanVersion, id, digest, encode(secret)].join(":");
    },
    answer(text) {
      check(!opened);
      opened = true;
      return establish(id, local, JSON.parse(text), true, secret);
    },
  };
}

export async function answerComparison(
  me,
  { id, commitment: expected, camera = false },
  scan,
) {
  check(camera === (scan !== undefined));
  const secret = camera ? readScan(scan, id, expected) : null;
  const local = await ephemeral(me);
  let opened = false;
  return {
    answer: JSON.stringify(local.data),
    async reveal(text) {
      check(!opened);
      opened = true;
      const [data, mac] = JSON.parse(text);
      check((await commitment(id, data)) === expected);
      const result = await establish(id, local, data, false, secret);
      check(await result.verify(mac));
      return result;
    },
  };
}

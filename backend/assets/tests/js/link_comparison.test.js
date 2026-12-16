// @vitest-environment node
import { expect, it } from "vitest";
import { answerComparison, startComparison } from "../../js/link_comparison";

const user_id = crypto.randomUUID();
const device = () => ({
  user_id,
  device_id: crypto.randomUUID(),
  signature_key: btoa(
    String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32))),
  ),
});
async function setup() {
  const target = device(),
    signer = device();
  const start = await startComparison(target);
  const answer = await answerComparison(signer, start);
  const join = await start.answer(answer.answer);
  return { target, signer, start, answer, join };
}

it("binds the compared identities to a private reply and accepts only one opening", async () => {
  const { target, signer, start, answer, join } = await setup();
  const trusted = await answer.reveal(join.reveal);
  expect(join.digits).toMatch(/^\d{6}$/);
  expect(join.digits).toBe(trusted.digits);
  const signature = "example";
  const response = JSON.stringify({ signer, signature });
  const grant = await trusted.seal((request) => {
    expect(JSON.parse(request)).toEqual(target);
    return response;
  });
  expect(await join.open(grant)).toBe(response);
  expect(() => start.answer(answer.answer)).toThrow();
  await expect(answer.reveal(join.reveal)).rejects.toThrow();
  await expect((await setup()).join.open(grant)).rejects.toThrow();
  await expect(
    join.open(`${grant.slice(0, 8)}AAAA${grant.slice(16)}`),
  ).rejects.toThrow();
});

it("rejects a changed signing key, a substituted opening and a failed key confirmation", async () => {
  const { join, answer } = await setup();
  const trusted = await answer.reveal(join.reveal);
  await expect(
    trusted.seal(() => JSON.stringify({ signer: device() })),
  ).rejects.toThrow();
  const next = await setup();
  await expect(next.answer.reveal(join.reveal)).rejects.toThrow();
  const last = await setup();
  const [data] = JSON.parse(last.join.reveal);
  await expect(
    last.answer.reveal(JSON.stringify([data, btoa("wrong")])),
  ).rejects.toThrow();
});

it("refuses a reflected device, another account, and a swapped answer", async () => {
  const target = device();
  for (const signer of [
    target,
    { ...device(), user_id: crypto.randomUUID() },
  ]) {
    const request = await startComparison(target);
    const response = await answerComparison(signer, request);
    await expect(request.answer(response.answer)).rejects.toThrow();
  }
  const request = await startComparison(target);
  const answer = await answerComparison(device(), request);
  const substituted = await answerComparison(device(), request);
  const joined = await request.answer(substituted.answer);
  await expect(answer.reveal(joined.reveal)).rejects.toThrow();
});

it("requires the exact private scan and delivers the grant to that browser", async () => {
  const target = device(),
    signer = device();
  const request = await startComparison(target);
  const code = request.forCamera();
  const offer = {
    id: request.id,
    commitment: request.commitment,
    camera: true,
  };
  expect(() => request.forCamera()).toThrow();
  await expect(answerComparison(signer, offer)).rejects.toThrow();
  await expect(answerComparison(signer, request, code)).rejects.toThrow();
  for (const input of [
    `${code}:`,
    code.replace(request.id, "other"),
    code.replace(request.commitment, "other"),
    "",
  ]) {
    await expect(answerComparison(signer, offer, input)).rejects.toThrow();
  }
  const answer = await answerComparison(signer, offer, code);
  const join = await request.answer(answer.answer);
  const trusted = await answer.reveal(join.reveal);
  expect(join.digits).toBeUndefined();
  expect(trusted.digits).toBeUndefined();
  const response = JSON.stringify({ signer, signature: "example" });
  const grant = await trusted.seal((text) => {
    expect(JSON.parse(text)).toEqual(target);
    return response;
  });
  expect(await join.open(grant)).toBe(response);
  const secret = code.split(":").at(-1);
  for (const data of [offer, answer.answer, join.reveal, grant])
    expect(JSON.stringify(data)).not.toContain(secret);
  await expect((await setup()).join.open(grant)).rejects.toThrow();
});

it("fails before approval if a peer lacks the scan secret or substitutes numbers", async () => {
  for (const camera of [true, false]) {
    const request = await startComparison(device());
    const code = request.forCamera();
    const other = (await startComparison(device())).forCamera();
    const changed = code.replace(
      code.split(":").at(-1),
      other.split(":").at(-1),
    );
    const answer = await answerComparison(
      device(),
      { ...request, camera },
      camera ? changed : undefined,
    );
    const join = await request.answer(answer.answer);
    await expect(answer.reveal(join.reveal)).rejects.toThrow();
  }
});

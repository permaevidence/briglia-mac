import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { authenticateEnvelope, parseState, STATE_CHANNEL, ANSWER_CHANNEL, PROOF_CHANNEL } from "../../authority/src/authority.js";
import { bundle } from "./config.mjs";
import { signedState } from "./documents.mjs";

export function authority(ctx, send = fetch) {
  const { base, product, keys } = ctx;
  const path = base + "/v1/state/" + product;
  const request = (url, method, data) => send(url, {
    method, redirect: "error", signal: AbortSignal.timeout(10000),
    headers: { "content-type": "application/json" }, body: JSON.stringify(data),
  });

  async function read() {
    const res = await request(path, "GET");
    const envelope = await res.text();
    if (res.status === 404 && JSON.parse(envelope).error === "no_state") return null;
    assert.equal(res.status, 200, "state read failed");
    const auth = await authenticateEnvelope(envelope, STATE_CHANNEL, keys);
    assert(!auth.error, auth.error);
    const parsed = parseState(auth.payload, product);
    assert(!parsed.error, parsed.error);
    return { state: parsed.state, envelope };
  }

  async function commit(signer, build) {
    for (let attempt = 0; attempt < 5; attempt++) {
      const current = await read();
      const previous = current?.state ?? null;
      const next = await build(previous);
      if (!next) return current;
      const envelope = await signedState(ctx, signer, previous, next);
      const data = { expected_sequence: previous?.sequence ?? null, envelope };
      let res, result;
      try {
        res = await request(path, "PUT", data);
        result = await res.json();
      } catch {
        // The write might have landed. Reconcile from a fresh signed GET.
        continue;
      }
      if (res.status === 409 && ["expected_sequence_mismatch", "same_sequence_different_contents"].includes(result.error)) continue;
      assert(res.status === 200 && result.committed === next.sequence, result.error || "unexpected authority reply");
      if (result.capacity_warning) console.warn("Plan authority rollover. Bytes remaining", result.room_bytes);
      return { state: next, envelope };
    }
    throw new Error("CAS retry limit reached. Reconcile committed state before continuing.");
  }

  // Verify a fresh challenge before a first state can pin the wrong key.
  async function checkProof() {
    const nonce = randomBytes(32).toString("base64url");
    const { key_id, public_key } = ctx.answer;
    const res = await request(base + "/v1/answer-proof/" + product + "?nonce=" + nonce, "GET");
    assert.equal(res.status, 200);
    const auth = await authenticateEnvelope(await res.text(), PROOF_CHANNEL, [{ key_id, public_key_hex: public_key }]);
    assert(!auth.error, auth.error);
    assert.deepEqual(JSON.parse(Buffer.from(auth.payload)), { product, nonce });
  }

  // A fresh negative eligibility answer proves the deployed private key
  // matches both the reviewed public half and what the app would accept.
  async function checkAnswer(state) {
    const nonce = randomBytes(32).toString("base64url");
    const data = { product, nonce, kind: "update", manifest_sha256: "0".repeat(64), sequence: 1,
      version: "0.0.0", client: { bundle_id: bundle, version: "0.0.0" } };
    const res = await request(base + "/v1/eligibility?product=" + product, "POST", data);
    if (!state) {
      assert(res.status === 503 && (await res.json()).error === "no_state");
      return false;
    }
    const { key_id, public_key } = ctx.answer;
    assert(state.authority_keys.some(k => k.key_id === key_id && k.public_key === public_key && k.status === "active"));
    assert.equal(res.status, 200);
    const auth = await authenticateEnvelope(await res.text(), ANSWER_CHANNEL, [{ key_id, public_key_hex: public_key }]);
    assert(!auth.error, auth.error);
    const answer = JSON.parse(Buffer.from(auth.payload));
    for (const key of ["nonce", "kind", "product", "manifest_sha256", "sequence", "version"]) assert.equal(answer[key], data[key]);
    assert.equal(answer.state_sequence, state.sequence);
    assert.equal(answer.client_bundle_id, bundle);
    assert.equal(answer.eligible, false);
    return true;
  }
  return { read, commit, checkProof, checkAnswer };
}

import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import worker from "../src/worker.js";
import { setup, PRODUCT } from "./helpers.js";
import { authenticateEnvelope, ANSWER_CHANNEL, PROOF_CHANNEL } from "../src/authority.js";

test("a fresh deployment proof works before bootstrap but never as eligibility", async () => {
  const { env, answer } = await setup();
  const nonce = randomBytes(32).toString("base64url");
  const request = n => worker.fetch(new Request(`https://authority.test/v1/answer-proof/${PRODUCT}?nonce=${n}`), env);
  assert.equal((await request("bad")).status, 400);
  const proof = await (await request(nonce)).text();
  const keys = [{ key_id: answer.keyId, public_key_hex: answer.publicHex }];
  const auth = await authenticateEnvelope(proof, PROOF_CHANNEL, keys);
  assert.deepEqual(JSON.parse(Buffer.from(auth.payload)), { product: PRODUCT, nonce });
  assert.equal((await authenticateEnvelope(proof, ANSWER_CHANNEL, keys)).error, "wrong_channel");
  env.IP_LIMITER.allow = false;
  assert.equal((await request(nonce)).status, 429);
});

// Test doubles and builders: Ed25519 keys, signed states, a fake Durable Object namespace, fake rate limiters.
import { webcrypto } from "node:crypto";
import { ProductState, signEnvelope, STATE_CHANNEL, authenticateEnvelope, ANSWER_CHANNEL, resetIsolateStateForTests } from "../src/authority.js";
import worker from "../src/worker.js";

export const PRODUCT = "briglia-mac";
export const SUCCESSOR = "briglia-mac-g2";
export const BUNDLE_ID = "com.permaevidence.briglia.mac";
export const DELAY_SECONDS = 4 * 3600;
export const H = 3600 * 1000;
// One publication time per test file run, so a carried-forward `current` can never change across a second boundary.
export const T_PUBLISHED = Math.floor((Date.now() - 5 * H) / 1000) * 1000;

const hex = (bytes) => Buffer.from(bytes).toString("hex");

export async function ed25519Pair() {
  const pair = await webcrypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
  const raw = new Uint8Array(await webcrypto.subtle.exportKey("raw", pair.publicKey));
  const jwk = await webcrypto.subtle.exportKey("jwk", pair.privateKey);
  return { privateKey: pair.privateKey, publicKey: pair.publicKey, publicHex: hex(raw), jwk };
}

export function keyIdFor(prefix, publicHex) {
  return `${prefix}-${publicHex.slice(0, 16)}`;
}

// Distinct, well-formed values for any n (digests must be unique across promotions).
export function digest(n) {
  return n.toString(16).padStart(64, "0");
}

export function cdhash(n) {
  return n.toString(16).padStart(40, "0");
}

// A public key that no test pair has (for padding states with retired keys).
export function fakeKey(n) {
  return { key_id: `padding-${n}`, public_key: (0xabc000000 + n).toString(16).padStart(64, "f"), status: "retired" };
}

export function iso(ms) {
  return new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(".000Z", "Z");
}

// A promotion: the four fields of design §8.2.
export function promoted(sequence, { digestOf = sequence } = {}) {
  return { sequence, manifest_sha256: digest(digestOf), app_cdhash: cdhash(sequence), starter_cdhash: cdhash(sequence + 100) };
}

// `current` for a promotion: its version and publication time live here, not in the promotion.
// The default version is "1.0.<sequence>" (its last part kept to five digits, as versions are).
export const versionFor = (sequence) => `1.0.${sequence % 100000}`;

export function currentOf(p, publishedMs = T_PUBLISHED, version = versionFor(p.sequence)) {
  return { manifest_sha256: p.manifest_sha256, sequence: p.sequence, version, published: iso(publishedMs) };
}

export function withdrawalOf(p, version = versionFor(p.sequence), reason = "bad build") {
  return { version, sequence: p.sequence, manifest_sha256: p.manifest_sha256, reason };
}

// A state; `current` defaults to the newest promotion, published at T_PUBLISHED.
export function makeState({ sequence, promotedList = [], current = undefined, withdrawn = [], keys, extra = {}, highest, issued,
                            product = PRODUCT, previous = null, next = null }) {
  const last = promotedList.length ? promotedList[promotedList.length - 1] : null;
  return {
    schema: 1, product, sequence, issued: issued || iso(T_PUBLISHED),
    current: current === undefined ? (last ? currentOf(last) : null) : current,
    highest_promoted_sequence: highest === undefined ? (last ? last.sequence : 0) : highest,
    promoted: promotedList, withdrawn, authority_keys: keys, previous_product: previous, next_product: next, ...extra,
  };
}

export async function signRaw(release, text, channel = STATE_CHANNEL) {
  return signEnvelope(channel, release.keyId, release.privateKey, new TextEncoder().encode(text));
}

export async function signState(release, state) {
  return signRaw(release, JSON.stringify(state));
}

export class FakeStorage {
  constructor() { this.map = new Map(); this.puts = 0; }
  async get(key) { const v = this.map.get(key); return v === undefined ? undefined : structuredClone(v); }
  async put(key, value) { this.puts++; this.map.set(key, structuredClone(value)); }
}

export class FakeNamespace {
  constructor(env) { this.env = env; this.objects = new Map(); this.failing = new Map(); }
  idFromName(name) { return name; }
  // `failing` makes a product's Durable Object unreachable from another one: "500" answers an error, "throw" fails the
  // request itself. Requests from the Worker (the test's own commits and reads) are not affected.
  get(id) {
    if (!this.objects.has(id)) this.objects.set(id, new ProductState({ storage: new FakeStorage() }, this.env));
    const object = this.objects.get(id);
    return {
      fetch: async (request) => {
        const mode = new URL(request.url).pathname.startsWith("/internal/") ? this.failing.get(id) : undefined;
        if (mode === "throw") throw new Error("Durable Object unreachable");
        if (mode === "500") return new Response(JSON.stringify({ error: "internal" }), { status: 500 });
        return object.fetch(request);
      },
    };
  }
}

export class FakeLimiter {
  constructor() { this.allow = true; this.fail = false; this.calls = 0; }
  async limit() { this.calls++; if (this.fail) throw new Error("limiter down"); return { success: this.allow }; }
}

// One authority under test: a release key, an answer key, and an env with every binding. The products (the
// production one and its successor generation, bound to it, plus any `more`: name → predecessor or null) are
// configured with the same release key.
export async function setup({ delaySeconds = DELAY_SECONDS, more = {} } = {}) {
  resetIsolateStateForTests();
  const releasePair = await ed25519Pair();
  const release = { ...releasePair, keyId: keyIdFor("briglia-mac-release-v1", releasePair.publicHex) };
  const answerPair = await ed25519Pair();
  const answer = { ...answerPair, keyId: keyIdFor("briglia-update-authority-v1", answerPair.publicHex) };
  const config = {};
  const products = { [PRODUCT]: null, [SUCCESSOR]: PRODUCT, ...more };
  for (const [name, predecessor] of Object.entries(products)) {
    config[name] = { release_keys: [{ key_id: release.keyId, public_key_hex: release.publicHex }], delay_seconds: delaySeconds, bundle_id: BUNDLE_ID };
    if (predecessor !== null) config[name].predecessor = predecessor;
  }
  const env = {
    PRODUCTS: JSON.stringify(config),
    ANSWER_KEY: JSON.stringify(answer.jwk),
    ANSWER_KEY_ID: answer.keyId,
    IP_LIMITER: new FakeLimiter(),
    PUT_LIMITER: new FakeLimiter(),
  };
  env.STATE = new FakeNamespace(env);
  const activeKeys = [{ key_id: answer.keyId, public_key: answer.publicHex, status: "active" }];
  return { env, release, answer, activeKeys };
}

export async function putRaw(env, bodyText, product = PRODUCT) {
  const response = await worker.fetch(new Request(`https://authority.test/v1/state/${product}`, {
    method: "PUT", headers: { "content-type": "application/json", "cf-connecting-ip": "192.0.2.10" }, body: bodyText,
  }), env);
  return { status: response.status, body: await response.json() };
}

export async function put(env, envelope, expected_sequence, product = PRODUCT) {
  return putRaw(env, JSON.stringify({ envelope, expected_sequence }), product);
}

export async function getState(env, product = PRODUCT) {
  const response = await worker.fetch(new Request(`https://authority.test/v1/state/${product}`, { headers: { "cf-connecting-ip": "192.0.2.10" } }), env);
  return { status: response.status, text: await response.text(), cache: response.headers.get("cache-control") };
}

export function nonce() {
  return Buffer.from(webcrypto.getRandomValues(new Uint8Array(32))).toString("base64url");
}

export async function askRaw(env, bodyText, product = PRODUCT) {
  const response = await worker.fetch(new Request(`https://authority.test/v1/eligibility?product=${product}`, {
    method: "POST", headers: { "content-type": "application/json", "cf-connecting-ip": "192.0.2.10" }, body: bodyText,
  }), env);
  return { status: response.status, text: await response.text() };
}

export async function ask(env, fields = {}, product = PRODUCT) {
  const body = { product, kind: "update", manifest_sha256: digest(1), sequence: 1, version: "1.0.1", nonce: nonce(), client: { bundle_id: BUNDLE_ID, version: "1.0.0" }, ...fields };
  const r = await askRaw(env, JSON.stringify(body), product);
  return { ...r, request: body };
}

// What the app does with an answer: authenticate with the answer key, then parse.
export async function openAnswer(answer, text) {
  const auth = await authenticateEnvelope(text, ANSWER_CHANNEL, [{ key_id: answer.keyId, public_key_hex: answer.publicHex }]);
  if (auth.error) return { error: auth.error };
  return { payload: JSON.parse(new TextDecoder().decode(auth.payload)) };
}

// A product's life through real commits, as CI makes it: the first state (its keys and numbering start), then one
// commit per promotion (each becoming current), then one commit per withdrawal, then closing if asked. Every commit
// must be accepted. Returns the last state and every reply.
export async function commitHistory(s, { promotions = [], withdraw = [], keys = s.activeKeys, product = PRODUCT, start = 0, previous = null,
                                         published = T_PUBLISHED, versionOf = (p) => versionFor(p.sequence), reasonOf = () => "bad build",
                                         close = null } = {}) {
  const replies = [];
  let sequence = 1;
  const commit = async (state) => {
    const r = await put(s.env, await signState(s.release, state), sequence === 1 ? null : sequence - 1, product);
    if (r.status !== 200) throw new Error(`commit ${state.sequence} refused: ${JSON.stringify(r.body)}`);
    replies.push(r.body);
  };
  let state = makeState({ sequence, keys, highest: start, product, previous });
  await commit(state);
  const list = [];
  let current = null;
  for (const p of promotions) {
    list.push(p);
    current = currentOf(p, published, versionOf(p));
    sequence++;
    state = makeState({ sequence, promotedList: [...list], current, keys, product, previous });
    await commit(state);
  }
  const withdrawn = [];
  for (const p of withdraw) {
    withdrawn.push(withdrawalOf(p, current && current.manifest_sha256 === p.manifest_sha256 ? current.version : versionOf(p), reasonOf(p)));
    if (current && current.manifest_sha256 === p.manifest_sha256) current = null;
    sequence++;
    state = makeState({ sequence, promotedList: [...list], withdrawn: [...withdrawn], current, keys, product, previous });
    await commit(state);
  }
  if (close) {
    sequence++;
    state = makeState({ sequence, promotedList: [...list], withdrawn: [...withdrawn], current, keys, product, previous, next: close });
    await commit(state);
  }
  return { state, replies, sequence, list, withdrawn, current };
}

// The next state after `state`: the same content with the given changes, one sequence higher.
export function successorOf(state, changes = {}) {
  return { ...structuredClone(state), sequence: state.sequence + 1, ...changes };
}

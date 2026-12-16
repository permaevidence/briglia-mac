import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createPrivateKey, createPublicKey } from "node:crypto";
import { signEnvelope, authenticateEnvelope, parseState, transitionError, firstStateError,
         STATE_CHANNEL } from "../../authority/src/authority.js";
import { sha256, expectedFiles, publicURL, production, staging, repo, releaseTag, bundle, starter, team, versionPattern } from "./config.mjs";

export const iso = (ms = Date.now()) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
const bytes = value => Buffer.from(JSON.stringify(value));

function hostAPIMax() {
  const source = readFileSync(new URL("../../App/Sources/HostKit/Flavor.swift", import.meta.url), "utf8");
  const matches = [...source.matchAll(/^\s*public static let hostAPIMax = ([1-9]\d*)\s*$/gm)];
  assert.equal(matches.length, 1, "expected one Flavor.hostAPIMax");
  const value = Number(matches[0][1]);
  assert(Number.isSafeInteger(value));
  return value;
}

// The protected step receives just the selected PKCS#8 PEM. Derive and
// compare its public half before signing anything, including a first state.
export function releaseKey({ keys: [pin], product }, env = process.env) {
  assert.equal(pin.key_id, product + "-release-v1");
  assert(Boolean(env.RELEASE_KEY) !== Boolean(env.RELEASE_KEY_FILE), "supply one key source");
  let privateKey;
  try {
    privateKey = createPrivateKey(env.RELEASE_KEY || readFileSync(env.RELEASE_KEY_FILE));
  } catch { throw new Error("cannot import the selected release key"); }
  assert.equal(privateKey.asymmetricKeyType, "ed25519");
  const { x } = createPublicKey(privateKey).export({ format: "jwk" });
  assert(Buffer.from(x, "base64url").toString("hex") === pin.public_key_hex, "wrong release key for product");
  return { product, id: pin.key_id, key: privateKey.toCryptoKey("Ed25519", false, ["sign"]) };
}

export async function signedManifest(ctx, signer, evidence, published = iso()) {
  const { version, sequence, product } = ctx;
  assert.equal(product, signer.product);
  assert.equal(evidence.product, product);
  assert.equal(evidence.version, version);
  assert.equal(evidence.sequence, sequence);
  assert(Number.isSafeInteger(sequence) && sequence > 0 && sequence < 1e15);
  assert.equal(iso(Date.parse(published)), published);
  const { app_cdhash, starter_cdhash } = evidence;
  for (const hash of [app_cdhash, starter_cdhash]) assert.match(hash, /^[a-f0-9]{40}$/);
  const platforms = {};
  for (const name of expectedFiles(version, product)) {
    const { sha256: hash, size } = evidence.files[name];
    assert.match(hash, /^[a-f0-9]{64}$/);
    assert(Number.isSafeInteger(size) && size > 0 && size <= 2 ** 31);
    const url = product === staging ? `https://github.com/${repo}/releases/download/${releaseTag(product, version)}/${name}`
      : publicURL(version, name);
    platforms["macos-arm64-" + name.slice(-3)] = { url, sha256: hash, size };
  }
  const manifest = { schema: 1, channel: production, sequence, version, published,
    expires: iso(Date.parse(published) + 365 * 86400000), platforms, team_id: team, bundle_id: bundle,
    starter_id: starter, app_cdhash, starter_cdhash, min_macos: "15.0", host_api: hostAPIMax() };
  const payload = bytes(manifest);
  const envelope = await signEnvelope(production, signer.id, signer.key, payload);
  return { envelope, manifest, digest: sha256(payload) };
}

export async function manifestIdentity(ctx, envelope, version) {
  const auth = await authenticateEnvelope(envelope, production, ctx.keys);
  assert(!auth.error, auth.error);
  const m = JSON.parse(Buffer.from(auth.payload));
  assert(versionPattern.test(version) && m.version === version && m.channel === production && m.schema === 1);
  return { version, sequence: m.sequence, manifest_sha256: sha256(auth.payload) };
}

export function initial(ctx) {
  assert(ctx.answer, "missing reviewed public answer key");
  return { schema: 1, product: ctx.product, sequence: 1, issued: iso(), current: null, highest_promoted_sequence: 0,
    promoted: [], withdrawn: [], authority_keys: [{ ...ctx.answer, status: "active" }], previous_product: null, next_product: null };
}

export function advance(state, change) {
  const next = structuredClone(state);
  next.issued = iso();
  next.sequence++;
  change(next);
  return next;
}

export function promote(state, { manifest, digest }) {
  const { version, published, sequence, app_cdhash, starter_cdhash } = manifest;
  if (state.current?.manifest_sha256 === digest) return null; // retry after commit
  assert(!state.next_product && sequence > state.highest_promoted_sequence, "already superseded or withdrawn");
  assert(!state.withdrawn.some(w => w.version === version));
  return advance(state, next => {
    next.promoted.push({ sequence, manifest_sha256: digest, app_cdhash, starter_cdhash });
    next.current = { manifest_sha256: digest, sequence, version, published };
    next.highest_promoted_sequence = sequence;
  });
}

export function withdraw(state, identity, reason) {
  assert(typeof reason === "string" && reason.trim(), "reason required");
  const { version, sequence, manifest_sha256 } = identity;
  const prior = state.withdrawn.find(w => w.manifest_sha256 === manifest_sha256);
  if (prior) {
    assert.deepEqual(prior, { version, sequence, manifest_sha256, reason });
    return null;
  }
  return advance(state, next => {
    next.withdrawn.push({ version, sequence, manifest_sha256, reason });
    if (next.current?.manifest_sha256 === manifest_sha256) next.current = null;
  });
}

// B8 writes only the two independent root products. No rollover or closing
// by this client. The Worker's own checks include all history and reserves.
export async function signedState(ctx, signer, previous, next) {
  assert.equal(signer.product, ctx.product);
  assert.equal(next.previous_product, null);
  assert.equal(next.next_product, previous?.next_product ?? null);
  if (previous) assert.equal(previous.product, ctx.product);
  const payload = bytes(next);
  const parsed = parseState(payload, ctx.product);
  assert(!parsed.error, parsed.error);
  const why = previous ? transitionError(previous, next) : firstStateError(next, {});
  assert(!why, why);
  return signEnvelope(STATE_CHANNEL, signer.id, signer.key, payload);
}

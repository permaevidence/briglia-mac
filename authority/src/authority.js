// Briglia update authority, the library: envelopes, the state rules, the Durable Object. The Worker's main module
// (src/worker.js) may export only its handler and the Durable Object class, so everything else lives here.
// Owner: Perma Evidence SA. Design: BRIGLIA_MAC_APP_BETA_B_DESIGN.md §8.2–§8.3, §18 N5–N7 and §19 (private docs).
//
//   GET  /v1/state/<product>   the committed, release-key-signed state, exactly as committed (no caching).
//   PUT  /v1/state/<product>   commit a new release-key-signed state: compare-and-swap on the sequence and the
//                              carry-forward rules; only protected CI holds the release key.
//   POST /v1/eligibility       a nonce-bound answer, signed with this authority's own answer key, saying whether one
//                              release (by manifest digest) is current, not withdrawn, and at least `delay` old by the
//                              Durable Object's clock.
// It holds one secret (ANSWER_KEY, an Ed25519 JWK) and never signs or withdraws a release itself.

export const FORMAT = "ada-release-envelope-v1";
export const STATE_CHANNEL = "briglia-update-authority-state";
export const ANSWER_CHANNEL = "briglia-update-authority";
export const PROOF_CHANNEL = "briglia-update-authority-deploy";
// The app authenticates the state with the CLI's shared verifier: at most 128 KiB per envelope, 64 KiB per payload.
export const MAX_ENVELOPE_BYTES = 128 * 1024;
export const MAX_PAYLOAD_BYTES = 64 * 1024;
export const MAX_REQUEST_BYTES = 4 * 1024;
export const ANSWER_VALIDITY_MS = 5 * 60 * 1000;

// Every number in every document here is a plain JSON integer of at most 15 digits, so JSON.parse reads it exactly.
export const MAX_INTEGER = 999_999_999_999_999;

// Capacity, with exact accounting (see `roomOf`). Every accepted state keeps free the bytes that its mandatory
// successors need: one withdrawal for each promotion not withdrawn yet, and closing the product. So from any accepted
// state, withdrawing any release and closing are always committable; when anything else no longer fits, the product
// is closed and continues in its successor (§19).
export const STATE_CAPACITY_BYTES = MAX_PAYLOAD_BYTES;
// The largest withdrawal entry in compact JSON (255 bytes: a 17-character version, a 15-digit sequence, a digest and a
// 100-character reason) and the comma before it.
export const WITHDRAWAL_RESERVE_BYTES = 256;
// Closing turns `"next_product":null` into the longest product id: 40 characters and two quotes, minus "null".
export const CLOSE_RESERVE_BYTES = 40;
// The commit reply warns while less room than this is left: about 34 more promotions.
export const ROOM_WARNING_BYTES = 16 * 1024;

// Sequences. A commit raises the state sequence by at most STATE_STEP_MAX, and every commit must change the content,
// which only grows inside the capacity: a product can never take its state sequence near MAX_INTEGER.
export const STATE_STEP_MAX = 1_000_000_000;
// A promotion raises the release numbering by at most PROMOTION_STEP_MAX (a failed candidate leaves a gap). A product
// without a predecessor starts its numbering at most at NUMBERING_START_MAX; a successor continues its predecessor's
// numbering; and every product keeps NUMBERING_ROOM, more than its capacity can use (about 139 promotions × 1000).
export const PROMOTION_STEP_MAX = 1000;
export const NUMBERING_START_MAX = 1_000_000_000_000;
export const NUMBERING_ROOM = 1_000_000;
// The chain of products: a product has at most LINEAGE_MAX ancestors, so the product with that many cannot close.
// With about 175 releases per product at most, that is some 5,700 releases.
export const LINEAGE_MAX = 32;

const HEX64 = /^[0-9a-f]{64}$/;
const HEX40 = /^[0-9a-f]{40}$/;
const VERSION = /^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$/;
const ISO = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$/;
const NONCE = /^[A-Za-z0-9_-]{43}$/; // 32 bytes, base64url without padding
const KEY_ID = /^[a-z0-9-]{1,80}$/;
// Printable ASCII without '"' and '\', so a reason is the same length in compact JSON as in text.
const REASON = /^[\x20\x21\x23-\x5b\x5d-\x7e]{0,100}$/;
const INTEGER_TOKEN = /^(0|-?[1-9][0-9]{0,14})$/;
export const PRODUCT = /^[a-z0-9-]{1,40}$/;

// ---------------------------------------------------------------- small helpers

const encoder = new TextEncoder();
// ignoreBOM: a byte-order mark stays in the text, so it is refused (as not canonical, or as invalid JSON).
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function bytesToBase64(bytes) {
  let s = "";
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
  return btoa(s);
}

// Strict, canonical base64: decodes and re-encodes to the identical string (as the CLI's strictBase64).
export function strictBase64(text) {
  if (typeof text !== "string" || text.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(text)) return null;
  let binary;
  try { binary = atob(text); } catch { return null; }
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytesToBase64(bytes) === text ? bytes : null;
}

// A canonical 32-byte base64url nonce (no padding): decodes to 32 bytes and re-encodes to the same text.
export function canonicalNonce(text) {
  if (typeof text !== "string" || !NONCE.test(text)) return false;
  const std = text.replace(/-/g, "+").replace(/_/g, "/") + "=";
  const bytes = strictBase64(std);
  return bytes !== null && bytes.length === 32;
}

export function hexToBytes(hex) {
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(2 * i, 2 * i + 2), 16);
  return out;
}

export function domainInput(channel, keyId, payloadBytes) {
  const head = encoder.encode(`${FORMAT}\0${channel}\0${keyId}\0`);
  const out = new Uint8Array(head.length + payloadBytes.length);
  out.set(head, 0);
  out.set(payloadBytes, head.length);
  return out;
}

function isoSeconds(ms) {
  return new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(".000Z", "Z");
}

// A UTC timestamp to the second, which must round-trip exactly (no normalized impossible dates).
function parseISO(text) {
  if (typeof text !== "string" || !ISO.test(text)) return null;
  const ms = Date.parse(text);
  if (!Number.isFinite(ms) || isoSeconds(ms) !== text) return null;
  return ms;
}

const isString = (v, re) => typeof v === "string" && re.test(v);

function isInt(n, min = 0) {
  return typeof n === "number" && Number.isSafeInteger(n) && n >= min && n <= MAX_INTEGER;
}

const isProductOrNull = (v, own) => v === null || (isString(v, PRODUCT) && v !== own);

function onlyKeys(object, allowed) {
  return object !== null && typeof object === "object" && !Array.isArray(object) &&
    Object.keys(object).every((k) => allowed.includes(k));
}

function exactKeys(object, keys) {
  return onlyKeys(object, keys) && keys.every((k) => k in object);
}

// What every document here must be beyond valid JSON: no object repeats a member name (parsers disagree on which
// occurrence wins, so the Worker and the Swift client could read the same bytes differently), and every number is a
// plain integer of at most 15 digits (so JSON.parse reads exactly the digits that were signed or sent). Returns null,
// "duplicate_member" or "number_form". It reads valid JSON only: JSON.parse runs on the same text.
export function jsonShapeError(text) {
  const stack = []; // per open object: { keys: Set, expectKey: bool }; arrays push null
  let i = 0;
  const n = text.length;
  while (i < n) {
    const ch = text[i];
    if (ch === '"') {
      let j = i + 1, s = "";
      while (j < n && text[j] !== '"') {
        if (text[j] === "\\") { s += text.slice(j, j + 2); j += 2; } else { s += text[j]; j++; }
      }
      const top = stack[stack.length - 1];
      if (top && top.expectKey) {
        let key;
        try { key = JSON.parse('"' + s + '"'); } catch { return "duplicate_member"; }
        if (top.keys.has(key)) return "duplicate_member";
        top.keys.add(key);
        top.expectKey = false;
      }
      i = j + 1;
      continue;
    }
    if (ch === "-" || (ch >= "0" && ch <= "9")) {
      let j = i + 1;
      while (j < n && "0123456789+-.eE".includes(text[j])) j++;
      if (!INTEGER_TOKEN.test(text.slice(i, j))) return "number_form";
      i = j;
      continue;
    }
    if (ch === "{") stack.push({ keys: new Set(), expectKey: true });
    else if (ch === "[") stack.push(null);
    else if (ch === "}" || ch === "]") stack.pop();
    else if (ch === ",") { const top = stack[stack.length - 1]; if (top) top.expectKey = true; }
    i++;
  }
  return null;
}

export function json(status, body, extra = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store", ...extra },
  });
}

// ---------------------------------------------------------------- envelopes

async function importVerifyKey(publicKeyHex) {
  return crypto.subtle.importKey("raw", hexToBytes(publicKeyHex), { name: "Ed25519" }, false, ["verify"]);
}

// Authenticates an envelope against a set of {key_id, public_key_hex}; returns {keyId, payload, signature} or {error}.
export async function authenticateEnvelope(text, channel, keys) {
  if (typeof text !== "string" || encoder.encode(text).length > MAX_ENVELOPE_BYTES) return { error: "envelope_too_large" };
  if (jsonShapeError(text)) return { error: "malformed_envelope" };
  let envelope;
  try { envelope = JSON.parse(text); } catch { return { error: "malformed_envelope" }; }
  if (!exactKeys(envelope, ["format", "channel", "keyId", "payload", "signature"])) return { error: "malformed_envelope" };
  if (envelope.format !== FORMAT) return { error: "unsupported_format" };
  if (envelope.channel !== channel) return { error: "wrong_channel" };
  const key = keys.find((k) => k.key_id === envelope.keyId);
  if (!key) return { error: "unknown_key" };
  const signature = strictBase64(envelope.signature);
  if (!signature || signature.length !== 64) return { error: "malformed_signature" };
  const payload = strictBase64(envelope.payload);
  if (!payload) return { error: "malformed_payload" };
  if (payload.length > MAX_PAYLOAD_BYTES) return { error: "payload_too_large" };
  const ok = await crypto.subtle.verify({ name: "Ed25519" }, await importVerifyKey(key.public_key_hex), signature,
    domainInput(channel, envelope.keyId, payload));
  if (!ok) return { error: "bad_signature" };
  return { keyId: envelope.keyId, payload, signature: envelope.signature };
}

export async function signEnvelope(channel, keyId, privateKey, payloadBytes) {
  const signature = new Uint8Array(await crypto.subtle.sign({ name: "Ed25519" }, privateKey,
    domainInput(channel, keyId, payloadBytes)));
  return JSON.stringify({ format: FORMAT, channel, keyId, payload: bytesToBase64(payloadBytes), signature: bytesToBase64(signature) });
}

// ---------------------------------------------------------------- the state document (§8.2, §18 N5, §19)

export const STATE_FIELDS = ["schema", "product", "sequence", "issued", "current", "highest_promoted_sequence", "promoted",
  "withdrawn", "authority_keys", "previous_product", "next_product"];

const outstanding = (state) => state.promoted.filter((p) => !state.withdrawn.some((w) => w.manifest_sha256 === p.manifest_sha256)).length;

// The room left after the state and its reserve, in bytes. The payload is compact JSON, so its length is exact; the
// state sequence is counted at its full 15 digits, so a successor that gains a digit takes no room from the reserve.
export function roomOf(state, payloadLength) {
  const accounted = payloadLength + (15 - String(state.sequence).length);
  const reserve = outstanding(state) * WITHDRAWAL_RESERVE_BYTES + (state.next_product === null ? CLOSE_RESERVE_BYTES : 0);
  return STATE_CAPACITY_BYTES - accounted - reserve;
}

// Strict parse of an authenticated state payload. Returns {state, room} or {error}. The payload must be exactly the
// compact JSON of what it says (JSON.stringify of its own parse): one byte form per state, and no number that
// JSON.parse could round. Every field is type-checked before any format check; every timestamp must round-trip.
export function parseState(payloadBytes, product) {
  let text;
  try { text = decoder.decode(payloadBytes); } catch { return { error: "state_not_utf8" }; }
  const shape = jsonShapeError(text);
  if (shape === "duplicate_member") return { error: "state_duplicate_keys" };
  if (shape === "number_form") return { error: "state_number_form" };
  let state;
  try { state = JSON.parse(text); } catch { return { error: "state_not_json" }; }
  if (!exactKeys(state, STATE_FIELDS)) return { error: "state_fields" };
  const canonical = encoder.encode(JSON.stringify(state));
  if (canonical.length !== payloadBytes.length || canonical.some((b, i) => b !== payloadBytes[i])) return { error: "state_not_canonical" };
  if (state.schema !== 1) return { error: "state_schema" };
  if (state.product !== product) return { error: "state_product" };
  if (!isInt(state.sequence, 1)) return { error: "state_sequence" };
  if (parseISO(state.issued) === null) return { error: "state_issued" };
  if (!isInt(state.highest_promoted_sequence, 0)) return { error: "state_highest" };
  if (!isProductOrNull(state.previous_product, product) || !isProductOrNull(state.next_product, product)) return { error: "state_chain" };
  if (!Array.isArray(state.promoted) || !Array.isArray(state.withdrawn) || !Array.isArray(state.authority_keys)) return { error: "state_lists" };
  // Promotions: the four fields of §8.2; strictly increasing sequences; one promotion per manifest digest.
  let last = 0;
  const digests = new Set();
  for (const p of state.promoted) {
    if (!exactKeys(p, ["sequence", "manifest_sha256", "app_cdhash", "starter_cdhash"]) || !isInt(p.sequence, 1) ||
        !isString(p.manifest_sha256, HEX64) || !isString(p.app_cdhash, HEX40) || !isString(p.starter_cdhash, HEX40)) return { error: "state_promoted_entry" };
    if (p.sequence <= last) return { error: "state_promoted_order" };
    if (digests.has(p.manifest_sha256)) return { error: "state_promoted_digest_repeated" };
    digests.add(p.manifest_sha256);
    last = p.sequence;
  }
  // With promotions, the numbering is the newest one's; without, it is where the product's numbering starts.
  if (state.promoted.length > 0 && state.highest_promoted_sequence !== last) return { error: "state_highest_mismatch" };
  // Withdrawals: each names a promotion by sequence and digest; a digest is withdrawn at most once.
  const withdrawnDigests = new Set();
  for (const w of state.withdrawn) {
    if (!exactKeys(w, ["version", "sequence", "manifest_sha256", "reason"]) || !isString(w.version, VERSION) || !isInt(w.sequence, 1) ||
        !isString(w.manifest_sha256, HEX64) || !isString(w.reason, REASON)) return { error: "state_withdrawn_entry" };
    if (!state.promoted.some((p) => p.sequence === w.sequence && p.manifest_sha256 === w.manifest_sha256)) return { error: "state_withdrawn_not_promoted" };
    if (withdrawnDigests.has(w.manifest_sha256)) return { error: "state_withdrawn_duplicate" };
    withdrawnDigests.add(w.manifest_sha256);
  }
  // Current: the newest promotion, with its version and publication time; never a withdrawn digest.
  if (state.current !== null) {
    const c = state.current;
    if (!exactKeys(c, ["manifest_sha256", "sequence", "version", "published"]) || !isString(c.manifest_sha256, HEX64) ||
        !isInt(c.sequence, 1) || !isString(c.version, VERSION) || parseISO(c.published) === null) return { error: "state_current" };
    const p = state.promoted.find((e) => e.sequence === c.sequence);
    if (!p || p.manifest_sha256 !== c.manifest_sha256) return { error: "state_current_not_promoted" };
    if (c.sequence !== state.highest_promoted_sequence) return { error: "state_current_not_newest" };
    if (withdrawnDigests.has(c.manifest_sha256)) return { error: "state_current_withdrawn" };
  }
  // Authority keys: unique ids AND unique public material, so a retired key can never come back under another id.
  const ids = new Set();
  const material = new Set();
  let active = 0;
  for (const k of state.authority_keys) {
    if (!exactKeys(k, ["key_id", "public_key", "status"]) || !isString(k.key_id, KEY_ID) ||
        !isString(k.public_key, HEX64) || (k.status !== "active" && k.status !== "retired")) return { error: "state_key_entry" };
    if (ids.has(k.key_id)) return { error: "state_key_duplicate" };
    if (material.has(k.public_key)) return { error: "state_key_material_repeated" };
    ids.add(k.key_id);
    material.add(k.public_key);
    if (k.status === "active") active++;
  }
  if (active === 0) return { error: "state_no_active_key" };
  // The state and the reserve of its mandatory successors must fit.
  const room = roomOf(state, payloadBytes.length);
  if (room < 0) return { error: "state_over_capacity" };
  return { state, room };
}

const samePromotion = (a, b) => a.sequence === b.sequence && a.manifest_sha256 === b.manifest_sha256 &&
  a.app_cdhash === b.app_cdhash && a.starter_cdhash === b.starter_cdhash;
const sameWithdrawal = (a, b) => a.version === b.version && a.sequence === b.sequence &&
  a.manifest_sha256 === b.manifest_sha256 && a.reason === b.reason;
const sameCurrent = (a, b) => a.manifest_sha256 === b.manifest_sha256 && a.sequence === b.sequence &&
  a.version === b.version && a.published === b.published;
const sameKey = (a, b) => b !== undefined && a.key_id === b.key_id && a.public_key === b.public_key && a.status === b.status;

// The first state introduces a product: its keys and where its release numbering starts. It carries no history (a
// promotion is always its own later commit, under the ordinary rules) and is not closed. It names exactly the
// predecessor the configuration binds this product to, or none.
export function firstStateError(N, config) {
  if (N.sequence > STATE_STEP_MAX) return "first_state_sequence";
  if (N.promoted.length !== 0 || N.withdrawn.length !== 0 || N.current !== null) return "first_state_history";
  if (N.next_product !== null) return "first_state_closed";
  const predecessor = config.predecessor ?? null;
  if (N.previous_product !== predecessor) return "first_state_predecessor";
  if (predecessor === null && N.highest_promoted_sequence > NUMBERING_START_MAX) return "first_state_numbering";
  return null;
}

// A successor's first state, against its lineage (its ancestors' committed states, nearest first, each closed in
// favour of the next): it continues the predecessor's numbering, with room to spare, and its keys fit the lineage.
export function successorStartError(N, lineage) {
  if (lineage.error) return lineage.error;
  const predecessor = lineage.list[0];
  if (N.highest_promoted_sequence !== predecessor.highest_promoted_sequence) return "predecessor_numbering";
  if (N.highest_promoted_sequence > MAX_INTEGER - NUMBERING_ROOM) return "numbering_exhausted";
  return lineageError(N, lineage.list);
}

// What a product's state must respect of every ancestor, whose promotions and keys are frozen (a closed product
// promotes nothing and changes no key):
// - a key id and its public material belong together across the whole lineage, and a key an ancestor retired is
//   never active again;
// - a manifest digest an ancestor promoted is never promoted again, so a release withdrawn anywhere in the lineage
//   (before or after) can never become current further down.
export function lineageError(N, ancestors) {
  for (const a of ancestors) {
    for (const k of N.authority_keys) {
      for (const r of a.authority_keys) {
        if ((r.key_id === k.key_id) !== (r.public_key === k.public_key)) return "lineage_key_mismatch";
        if (r.key_id === k.key_id && r.status === "retired" && k.status === "active") return "lineage_key_retired";
      }
    }
    const digests = new Set(a.promoted.map((p) => p.manifest_sha256));
    if (N.promoted.some((p) => digests.has(p.manifest_sha256))) return "lineage_digest_repeated";
  }
  return null;
}

// Closing in favour of `target`: the configuration binds the target to this product as its predecessor; the target's
// own Durable Object answered that it has no committed state (it cannot start before this commit, which closes this
// product in its favour); and the target would not have more than LINEAGE_MAX ancestors. `lookup` is what
// `lookupCommitted` returned for the target: only an explicit "no state" counts as not started.
export function closingError(product, targetConfig, lookup, ancestorCount) {
  if (!targetConfig || (targetConfig.predecessor ?? null) !== product) return "successor_not_bound";
  if (lookup.error) return "successor_unreadable";
  if (!lookup.none) return "successor_already_started";
  if (ancestorCount + 1 > LINEAGE_MAX) return "lineage_too_deep";
  return null;
}

// Whether a commit adds what the lineage governs: a promotion or a key.
export const addsPromotionOrKey = (C, N) => N.promoted.length > C.promoted.length || N.authority_keys.length > C.authority_keys.length;

// The transition rules between the committed state C and a new state N (both parsed). Returns null or an error code.
export function transitionError(C, N) {
  if (N.sequence <= C.sequence) return "not_higher";
  if (N.sequence > C.sequence + STATE_STEP_MAX) return "sequence_step";
  if (N.previous_product !== C.previous_product) return "previous_product_changed";
  if (C.next_product !== null && N.next_product !== C.next_product) return "next_product_changed";
  // History is carried forward by value.
  for (const p of C.promoted) {
    const q = N.promoted.find((e) => e.sequence === p.sequence);
    if (!q || !samePromotion(p, q)) return "promoted_dropped";
  }
  for (const w of C.withdrawn) {
    const v = N.withdrawn.find((e) => e.manifest_sha256 === w.manifest_sha256);
    if (!v || !sameWithdrawal(w, v)) return "withdrawal_dropped";
  }
  for (const k of C.authority_keys) {
    const m = N.authority_keys.find((e) => e.key_id === k.key_id);
    if (!m || m.public_key !== k.public_key) return "key_dropped";
    if (k.status === "retired" && m.status !== "retired") return "key_unretired";
  }
  // A new withdrawal of the release that is current now must carry its version.
  for (const w of N.withdrawn) {
    if (C.current !== null && w.manifest_sha256 === C.current.manifest_sha256 && w.version !== C.current.version) return "withdrawal_version_mismatch";
  }
  const added = N.promoted.filter((e) => !C.promoted.some((p) => p.sequence === e.sequence));
  const keysChanged = N.authority_keys.length !== C.authority_keys.length ||
    C.authority_keys.some((k) => !sameKey(k, N.authority_keys.find((e) => e.key_id === k.key_id)));
  // A closed product is final: it only withdraws its own releases.
  if (C.next_product !== null && (added.length > 0 || keysChanged)) return "closed";
  // A promotion is exactly one new entry, newer than all history by at most PROMOTION_STEP_MAX, and it becomes current
  // in the same commit. Without one, the numbering stays where it is.
  if (added.length > 1) return "more_than_one_promotion";
  if (added.length === 1) {
    const a = added[0];
    if (a.sequence <= C.highest_promoted_sequence) return "promotion_not_new";
    if (a.sequence > C.highest_promoted_sequence + PROMOTION_STEP_MAX) return "promotion_step";
    if (N.current === null || N.current.sequence !== a.sequence) return "promotion_not_current";
  } else if (N.highest_promoted_sequence !== C.highest_promoted_sequence) {
    return "highest_changed";
  }
  // Current moves only to that new promotion, or to null in the same commit that withdraws it.
  if (C.current !== null) {
    if (N.current === null) {
      if (!N.withdrawn.some((e) => e.manifest_sha256 === C.current.manifest_sha256)) return "current_cleared_without_withdrawal";
    } else if (N.current.sequence === C.current.sequence) {
      if (!sameCurrent(N.current, C.current)) return "current_changed";
    } else if (added.length !== 1) {
      return "current_moved_without_promotion";
    }
  } else if (N.current !== null && added.length !== 1) {
    return "current_moved_without_promotion";
  }
  // Every commit changes the content: a promotion, a withdrawal, a key added or retired, or closing. Content only
  // grows inside the capacity, so the number of commits in a product is bounded, and with it the state sequence.
  const closing = C.next_product === null && N.next_product !== null;
  if (added.length === 0 && N.withdrawn.length === C.withdrawn.length && !keysChanged && !closing) return "no_change";
  return null;
}

// ---------------------------------------------------------------- configuration

// A product is enabled only when every release key in its configuration is well formed.
export function productConfig(env, product) {
  if (typeof product !== "string" || !PRODUCT.test(product)) return null;
  let all;
  try { all = JSON.parse(env.PRODUCTS || "{}"); } catch { return null; }
  const c = all && Object.prototype.hasOwnProperty.call(all, product) ? all[product] : null;
  if (!c || !Array.isArray(c.release_keys) || c.release_keys.length === 0 || !isInt(c.delay_seconds, 0) ||
      typeof c.bundle_id !== "string" || c.bundle_id.length === 0) return null;
  for (const k of c.release_keys) {
    if (!exactKeys(k, ["key_id", "public_key_hex"]) || !isString(k.key_id, KEY_ID) || !isString(k.public_key_hex, HEX64)) return null;
  }
  // A successor generation is bound to its one predecessor here; a product without `predecessor` starts a chain.
  if (c.predecessor !== undefined && c.predecessor !== null && (!isString(c.predecessor, PRODUCT) || c.predecessor === product)) return null;
  return c;
}

export function clockNow(env) {
  // A settable clock exists only for the local lab runtime (LOCAL_ONLY); deploy.sh refuses a config that has it.
  if (env.DEV_CLOCK_OFFSET_SECONDS !== undefined) {
    if (env.LOCAL_ONLY !== "1") throw new Error("DEV_CLOCK_OFFSET_SECONDS outside the local runtime");
    return Date.now() + Number(env.DEV_CLOCK_OFFSET_SECONDS) * 1000;
  }
  return Date.now();
}

let answerKeyCache = null; // {text, key, x}
export function resetIsolateStateForTests() { answerKeyCache = null; }

async function answerKey(env) {
  if (!env.ANSWER_KEY || !env.ANSWER_KEY_ID) return null;
  if (answerKeyCache && answerKeyCache.text === env.ANSWER_KEY) return answerKeyCache;
  let jwk;
  try { jwk = JSON.parse(env.ANSWER_KEY); } catch { return null; }
  if (jwk.kty !== "OKP" || jwk.crv !== "Ed25519" || typeof jwk.d !== "string" || typeof jwk.x !== "string") return null;
  // Only the key material: runtimes disagree on "alg" for Ed25519 JWKs ("Ed25519" in Node, "EdDSA" in workerd).
  const key = await crypto.subtle.importKey("jwk", { kty: "OKP", crv: "Ed25519", d: jwk.d, x: jwk.x }, { name: "Ed25519" }, false, ["sign"]);
  answerKeyCache = { text: env.ANSWER_KEY, key, publicHex: b64urlToHex(jwk.x) };
  return answerKeyCache;
}

// Before a first state there can be no eligibility answers. Prove possession
// on a separate domain with a fixed shape, never by signing arbitrary bytes.
export async function deploymentProof(env, product, nonce) {
  if (!canonicalNonce(nonce)) return json(400, { error: "malformed_request" });
  const mine = await answerKey(env);
  if (!mine) return json(503, { error: "no_answer_key" });
  const payload = encoder.encode(JSON.stringify({ product, nonce }));
  const proof = await signEnvelope(PROOF_CHANNEL, env.ANSWER_KEY_ID, mine.key, payload);
  return new Response(proof, { headers: { "content-type": "application/json", "cache-control": "no-store" } });
}

function b64urlToHex(text) {
  const b = atob(text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4));
  return Array.from(b, (ch) => ch.charCodeAt(0).toString(16).padStart(2, "0")).join("");
}

// ---------------------------------------------------------------- the Durable Object (one per product)

export class ProductState {
  constructor(ctx, env) {
    this.storage = ctx.storage;
    this.env = env;
  }

  async fetch(request) {
    const url = new URL(request.url);
    const product = url.searchParams.get("product");
    const config = productConfig(this.env, product);
    if (!config) return json(404, { error: "unknown_product" });
    if (request.method === "GET" && url.pathname === "/state") return this.getState();
    if (request.method === "PUT" && url.pathname === "/state") return this.putState(request, product, config);
    if (request.method === "POST" && url.pathname === "/eligibility") return this.eligibility(request, product, config);
    // Only from another product's Durable Object (a successor's first commit); the Worker never routes here.
    if (request.method === "GET" && url.pathname === "/internal/committed") {
      const c = await this.committed();
      return c ? json(200, { state: c.state }) : json(404, { error: "no_state" });
    }
    return json(404, { error: "not_found" });
  }

  async committed() {
    return (await this.storage.get("committed")) || null; // {sequence, envelope, payload_b64, key_id, state}
  }

  // Another configured product's committed state, as its own Durable Object reads it: {state}; {none} only for an
  // explicit "no state" answer; {error} for anything else (not configured, another answer, a failed request).
  async lookupCommitted(name) {
    if (!productConfig(this.env, name)) return { error: "unknown_product" };
    let r;
    try {
      const stub = this.env.STATE.get(this.env.STATE.idFromName(name));
      r = await stub.fetch(new Request(`https://do/internal/committed?product=${name}`));
    } catch {
      return { error: "lookup_failed" };
    }
    let body;
    try { body = await r.json(); } catch { return { error: "lookup_failed" }; }
    if (r.status === 200 && body && body.state && typeof body.state === "object") return { state: body.state };
    if (r.status === 404 && body && body.error === "no_state") return { none: true };
    return { error: "lookup_failed" };
  }

  // The lineage of a product whose predecessor is `first`: the ancestors' committed states, nearest first, each
  // closed in favour of the one after it. {list} or {error}.
  async ancestors(first, child) {
    const list = [];
    let name = first, next = child;
    while (name !== null) {
      if (list.length >= LINEAGE_MAX) return { error: "lineage_too_deep" };
      const found = await this.lookupCommitted(name);
      if (found.error) return { error: "lineage_unreadable" };
      if (found.none || found.state.next_product !== next) return { error: list.length === 0 ? "predecessor_not_closed_here" : "lineage_broken" };
      list.push(found.state);
      next = name;
      name = found.state.previous_product;
    }
    return { list };
  }

  async getState() {
    const c = await this.committed();
    if (!c) return json(404, { error: "no_state" });
    return new Response(c.envelope, { status: 200, headers: { "content-type": "application/json", "cache-control": "no-store" } });
  }

  async putState(request, product, config) {
    const body = await readBody(request, MAX_ENVELOPE_BYTES + 1024);
    if (body === null) return json(413, { error: "too_large" });
    if (jsonShapeError(body)) return json(400, { error: "malformed_request" });
    let req;
    try { req = JSON.parse(body); } catch { return json(400, { error: "malformed_request" }); }
    if (!exactKeys(req, ["envelope", "expected_sequence"]) || typeof req.envelope !== "string" ||
        !(req.expected_sequence === null || isInt(req.expected_sequence, 0))) return json(400, { error: "malformed_request" });
    const auth = await authenticateEnvelope(req.envelope, STATE_CHANNEL, config.release_keys);
    if (auth.error) return json(403, { error: auth.error });
    const parsed = parseState(auth.payload, product);
    if (parsed.error) return json(400, { error: parsed.error });
    const N = parsed.state;
    const payloadB64 = bytesToBase64(auth.payload);
    let C = await this.committed();
    if (C && N.sequence === C.sequence) {
      // An idempotent retry: the same authenticated payload under the same key counts as "already committed",
      // however the outer envelope was formatted. Anything else is a conflict, never a silent overwrite.
      return C.payload_b64 === payloadB64 && C.key_id === auth.keyId
        ? json(200, { committed: C.sequence, idempotent: true })
        : json(409, { error: "same_sequence_different_contents", committed: C.sequence });
    }
    const committedSeq = C ? C.sequence : null;
    if (req.expected_sequence !== committedSeq) return json(409, { error: "expected_sequence_mismatch", committed: committedSeq });
    // Other products are read only when this commit needs them: a successor's start, a promotion or a key it adds, or
    // closing (its lineage, and the target). A withdrawal reads nothing outside this product. What is read cannot change
    // meanwhile: ancestors are closed (frozen in promotions and keys), and a target cannot start before this product
    // closes in its favour. The committed state is read again after those reads, and must not have moved.
    const closing = C !== null && C.state.next_product === null && N.next_product !== null;
    const needLineage = N.previous_product !== null && (C === null || closing || addsPromotionOrKey(C.state, N));
    let lineage = null, target = null;
    if (needLineage || closing) {
      if (needLineage) lineage = await this.ancestors(N.previous_product, product);
      if (closing) target = await this.lookupCommitted(N.next_product);
      C = await this.committed();
      if ((C ? C.sequence : null) !== committedSeq) return json(409, { error: "expected_sequence_mismatch", committed: C ? C.sequence : null });
    }
    let why = C ? transitionError(C.state, N) : firstStateError(N, config);
    if (!why && needLineage) why = C ? (lineage.error || lineageError(N, lineage.list)) : successorStartError(N, lineage);
    if (!why && closing) {
      why = (lineage && lineage.error) || closingError(product, productConfig(this.env, N.next_product), target, lineage ? lineage.list.length : 0);
    }
    if (why) return json(409, { error: why, committed: committedSeq });
    await this.storage.put("committed", { sequence: N.sequence, envelope: req.envelope, payload_b64: payloadB64, key_id: auth.keyId, state: N });
    const reply = { committed: N.sequence, room_bytes: parsed.room };
    if (parsed.room < ROOM_WARNING_BYTES) reply.capacity_warning = true;
    return json(200, reply);
  }

  async eligibility(request, product, config) {
    const body = await readBody(request, MAX_REQUEST_BYTES);
    if (body === null) return json(413, { error: "too_large" });
    if (jsonShapeError(body)) return json(400, { error: "malformed_request" });
    let req;
    try { req = JSON.parse(body); } catch { return json(400, { error: "malformed_request" }); }
    if (!exactKeys(req, ["product", "kind", "manifest_sha256", "sequence", "version", "nonce", "client"]) ||
        req.product !== product || req.kind !== "update" || !isString(req.manifest_sha256, HEX64) || !isInt(req.sequence, 1) ||
        !isString(req.version, VERSION) || !canonicalNonce(req.nonce) ||
        !exactKeys(req.client, ["bundle_id", "version"]) || typeof req.client.bundle_id !== "string" || req.client.bundle_id.length > 200 ||
        typeof req.client.version !== "string" || req.client.version.length > 50) return json(400, { error: "malformed_request" });
    const C = await this.committed();
    if (!C) return json(503, { error: "no_state" });
    const mine = await answerKey(this.env);
    if (!mine) return json(503, { error: "no_answer_key" });
    // Never answer with a key the committed state does not list as active with this very public material.
    const listed = C.state.authority_keys.find((k) => k.key_id === this.env.ANSWER_KEY_ID);
    if (!listed || listed.status !== "active" || listed.public_key !== mine.publicHex) return json(503, { error: "answer_key_not_active" });
    const now = clockNow(this.env);
    const s = C.state;
    const promoted = s.promoted.find((p) => p.sequence === req.sequence && p.manifest_sha256 === req.manifest_sha256);
    // A withdrawn digest is refused whatever sequence it is asked with.
    const withdrawn = s.withdrawn.some((w) => w.manifest_sha256 === req.manifest_sha256);
    const isCurrent = s.current !== null && s.current.manifest_sha256 === req.manifest_sha256 &&
      s.current.sequence === req.sequence && s.current.version === req.version;
    let reason, published = null, eligibleAt = null;
    if (withdrawn) reason = "withdrawn";
    else if (!promoted) reason = "unknown_release";
    else if (!isCurrent) reason = "not_current";
    else {
      published = parseISO(s.current.published);
      eligibleAt = published + config.delay_seconds * 1000;
      reason = now >= eligibleAt ? "ok" : "too_new";
    }
    // A closed product answers for nothing: the app follows `next_product` (§19).
    if (s.next_product !== null) reason = "closed";
    if (req.client.bundle_id !== config.bundle_id) reason = "wrong_client";
    const eligible = reason === "ok";
    const answer = {
      schema: 1, product, kind: req.kind, manifest_sha256: req.manifest_sha256, sequence: req.sequence, version: req.version,
      nonce: req.nonce, client_bundle_id: req.client.bundle_id, state_sequence: C.sequence, eligible, reason,
      published: published === null ? null : isoSeconds(published),
      eligible_at: eligibleAt === null ? null : isoSeconds(eligibleAt),
      issued_at: isoSeconds(now), expires_at: isoSeconds(now + ANSWER_VALIDITY_MS),
    };
    const envelope = await signEnvelope(ANSWER_CHANNEL, this.env.ANSWER_KEY_ID, mine.key, encoder.encode(JSON.stringify(answer)));
    return new Response(envelope, { status: 200, headers: { "content-type": "application/json", "cache-control": "no-store" } });
  }
}

// Reads a request body with a hard cap while streaming: a declared length over the cap is refused before reading,
// and an undeclared stream is cut off at the cap.
export async function readBody(request, limit) {
  const declared = request.headers.get("content-length");
  if (declared !== null && Number(declared) > limit) return null;
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > limit) {
      try { await reader.cancel(); } catch { /* already closed */ }
      return null;
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) { bytes.set(c, offset); offset += c.byteLength; }
  try { return decoder.decode(bytes); } catch { return null; }
}

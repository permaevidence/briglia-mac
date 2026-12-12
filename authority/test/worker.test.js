// The update authority's contract (design §8.2–§8.3, §18 N5–N7, §19). Run with: npm test (node --test test/*.test.js)
import { test } from "node:test";
import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import worker from "../src/worker.js";
import {
  signEnvelope, STATE_CHANNEL, strictBase64, bytesToBase64, jsonShapeError, roomOf, successorStartError, MAX_INTEGER, NUMBERING_ROOM, STATE_STEP_MAX, LINEAGE_MAX,
  PROMOTION_STEP_MAX, NUMBERING_START_MAX, WITHDRAWAL_RESERVE_BYTES, CLOSE_RESERVE_BYTES, ROOM_WARNING_BYTES, STATE_CAPACITY_BYTES,
} from "../src/authority.js";
import {
  setup, makeState, signState, signRaw, promoted, currentOf, withdrawalOf, put, putRaw, getState, ask, askRaw, openAnswer,
  digest, ed25519Pair, keyIdFor, fakeKey, commitHistory, successorOf, versionFor, PRODUCT, SUCCESSOR, BUNDLE_ID, H, T_PUBLISHED,
} from "./helpers.js";

const answerOf = async (s, fields, product) => (await openAnswer(s.answer, (await ask(s.env, fields, product)).text)).payload;
const askFor = (p, version = versionFor(p.sequence)) => ({ manifest_sha256: p.manifest_sha256, sequence: p.sequence, version });
const firstState = (s, fields = {}) => makeState({ sequence: 1, keys: s.activeKeys, ...fields });
// Commits `state` on top of committed sequence `expected`, and returns the reply.
const commitOn = async (s, state, expected, product) => put(s.env, await signState(s.release, state), expected, product);

// ------------------------------------------------------------ committing state

test("commit: the first state commits, and GET returns exactly the committed envelope, never cached", async () => {
  const s = await setup();
  const envelope = await signState(s.release, firstState(s));
  const r = await put(s.env, envelope, null);
  assert.equal(r.status, 200);
  assert.equal(r.body.committed, 1);
  assert.equal(typeof r.body.room_bytes, "number");
  const g = await getState(s.env);
  assert.equal(g.status, 200);
  assert.equal(g.text, envelope);
  assert.equal(g.cache, "no-store");
});

test("commit: GET with nothing committed is 404 (the app: couldn't check)", async () => {
  const s = await setup();
  assert.equal((await getState(s.env)).status, 404);
});

test("commit: a forged signature, another channel, an unknown key or non-canonical base64 is refused", async () => {
  const s = await setup();
  const state = firstState(s);
  const stranger = await ed25519Pair();
  const forged = await signEnvelope(STATE_CHANNEL, s.release.keyId, stranger.privateKey, new TextEncoder().encode(JSON.stringify(state)));
  assert.deepEqual((await put(s.env, forged, null)).body, { error: "bad_signature" });
  const other = await signEnvelope("briglia-mac", s.release.keyId, s.release.privateKey, new TextEncoder().encode(JSON.stringify(state)));
  assert.deepEqual((await put(s.env, other, null)).body, { error: "wrong_channel" });
  const good = JSON.parse(await signState(s.release, state));
  assert.deepEqual((await put(s.env, JSON.stringify({ ...good, keyId: "someone-else" }), null)).body, { error: "unknown_key" });
  assert.equal((await put(s.env, JSON.stringify({ ...good, payload: good.payload + "\n" }), null)).status, 403);
});

test("encoding: strict base64 re-encodes to the same text; member names repeat nowhere; numbers are plain integers", () => {
  assert.deepEqual(Array.from(strictBase64(bytesToBase64(new Uint8Array([1, 2, 3])))), [1, 2, 3]);
  assert.deepEqual(Array.from(strictBase64("AQI=")), [1, 2]);
  assert.equal(strictBase64("AQJ="), null); // non-canonical trailing bits
  assert.equal(strictBase64("AQID\n"), null);
  assert.equal(jsonShapeError('{"a":1,"b":{"a":2}}'), null);
  assert.equal(jsonShapeError('{"a":1,"a":2}'), "duplicate_member");
  assert.equal(jsonShapeError('{"x":[{"k":1,"k":2}]}'), "duplicate_member");
  assert.equal(jsonShapeError('{"a\\u0062":1,"ab":2}'), "duplicate_member"); // the same name, escaped differently
  assert.equal(jsonShapeError('{"s":"a,\\"a\\":1"}'), null);
  for (const n of ["0", "7", "-5", "999999999999999", "-999999999999999"]) assert.equal(jsonShapeError(`{"n":${n}}`), null, n);
  for (const n of ["1.0", "1e2", "1E2", "-0", "01", "1.0000000000000001", "1000000000000000", "9007199254740993", "0.5"]) {
    assert.equal(jsonShapeError(`{"n":${n}}`), "number_form", n);
  }
  assert.equal(jsonShapeError("[1,2.5]"), "number_form");
  assert.equal(jsonShapeError('{"s":"1.5e3"}'), null); // digits inside a string are text
});

test("state rules: a state that breaks its own rules is refused", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const cases = [
    [{ extra: { urgent: true } }, "state_fields"],
    [{ promotedList: [{ ...p1, version: "1.0.1" }] }, "state_promoted_entry"],
    [{ promotedList: [p1], current: { ...currentOf(p1), manifest_sha256: digest(9) } }, "state_current_not_promoted"],
    [{ promotedList: [p1], withdrawn: [withdrawalOf(p1)] }, "state_current_withdrawn"],
    [{ promotedList: [p1], current: null, withdrawn: [withdrawalOf(promoted(7))] }, "state_withdrawn_not_promoted"],
    [{ promotedList: [p1], highest: 5 }, "state_highest_mismatch"],
    [{ keys: [{ ...s.activeKeys[0], status: "retired" }] }, "state_no_active_key"],
    [{ promotedList: [promoted(2), promoted(1)] }, "state_promoted_order"],
    [{ sequence: 0 }, "state_sequence"],
    [{ next: PRODUCT }, "state_chain"],
    [{ previous: "Briglia" }, "state_chain"],
  ];
  for (const [fields, error] of cases) {
    const r = await put(s.env, await signState(s.release, firstState(s, fields)), null);
    assert.deepEqual(r, { status: 400, body: { error } }, error);
  }
});

test("state rules: every field has its JSON type before any format check, and timestamps must round-trip", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const cases = [
    [{ keys: [{ ...s.activeKeys[0], public_key: [s.activeKeys[0].public_key] }] }, "state_key_entry"],
    [{ promotedList: [{ ...p1, manifest_sha256: [p1.manifest_sha256] }], current: null }, "state_promoted_entry"],
    [{ promotedList: [p1], current: { ...currentOf(p1), version: ["1.0.1"] } }, "state_current"],
    [{ promotedList: [p1], current: { ...currentOf(p1), published: "2026-02-30T00:00:00Z" } }, "state_current"],
    [{ issued: "2026-13-01T00:00:00Z" }, "state_issued"],
    [{ sequence: "1" }, "state_sequence"],
    [{ promotedList: [p1], current: null, withdrawn: [withdrawalOf(p1, "1.0.1", 'quote " inside')] }, "state_withdrawn_entry"],
    [{ promotedList: [p1], current: null, withdrawn: [withdrawalOf(p1, "1.0.1", "x".repeat(101))] }, "state_withdrawn_entry"],
    [{ promotedList: [p1], current: null, withdrawn: [withdrawalOf(p1, "123456.0.1")] }, "state_withdrawn_entry"],
  ];
  for (const [fields, error] of cases) {
    assert.deepEqual((await put(s.env, await signState(s.release, firstState(s, fields)), null)).body, { error }, error);
  }
});

test("state rules: the payload is the compact JSON of what it says: other spacing, escapes, a byte-order mark or a rounded number are refused", async () => {
  const s = await setup();
  const state = firstState(s);
  const text = JSON.stringify(state);
  const tries = [
    [JSON.stringify(state, null, 1), "state_not_canonical"],
    [text.replace('"briglia-mac"', '"\\u0062riglia-mac"'), "state_not_canonical"],
    [text.replace('"sequence":1,', '"sequence":1.0,'), "state_number_form"],
    [text.replace('"sequence":1,', '"sequence":1e0,'), "state_number_form"],
    [text.replace('"sequence":1,', '"sequence":1.0000000000000001,'), "state_number_form"],
    [text.replace('"highest_promoted_sequence":0', '"highest_promoted_sequence":9007199254740993'), "state_number_form"],
  ];
  for (const [payload, error] of tries) {
    assert.deepEqual((await put(s.env, await signRaw(s.release, payload), null)).body, { error }, error);
  }
  assert.equal((await put(s.env, await signRaw(s.release, "﻿" + text), null)).status, 400); // a byte-order mark
  assert.equal((await put(s.env, await signState(s.release, state), null)).status, 200);
});

test("state rules: a request's numbers are plain integers too", async () => {
  const s = await setup();
  const envelope = JSON.stringify(await signState(s.release, firstState(s)));
  for (const n of ["1.0000000000000001", "0e0", "-0", "1.0"]) {
    assert.deepEqual((await putRaw(s.env, `{"envelope":${envelope},"expected_sequence":${n}}`)).body, { error: "malformed_request" }, n);
  }
  assert.equal((await putRaw(s.env, `{"envelope":${envelope},"expected_sequence":null}`)).status, 200);
  const body = (n) => `{"product":"${PRODUCT}","kind":"update","manifest_sha256":"${digest(1)}","sequence":${n},"version":"1.0.1","nonce":"${Buffer.alloc(32).toString("base64url")}","client":{"bundle_id":"${BUNDLE_ID}","version":"1"}}`;
  assert.equal((await askRaw(s.env, body("1.0"))).status, 400);
  assert.equal((await askRaw(s.env, body("1e0"))).status, 400);
  assert.equal((await askRaw(s.env, body("1"))).status, 200);
});

test("state rules: one promotion per digest, so a withdrawn digest can never come back at a higher sequence", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const h = await commitHistory(s, { promotions: [p1], withdraw: [p1] });
  const again = promoted(2, { digestOf: 1 }); // the withdrawn digest under a new sequence
  const sneak = makeState({ sequence: h.sequence + 1, promotedList: [p1, again], withdrawn: h.withdrawn, keys: s.activeKeys });
  assert.deepEqual((await commitOn(s, sneak, h.sequence)).body, { error: "state_promoted_digest_repeated" });
});

test("state rules: retirement is by key material, so a retired key cannot return under another id", async () => {
  const s = await setup();
  const retired = await ed25519Pair();
  const retiredEntry = { key_id: keyIdFor("briglia-update-authority-v0", retired.publicHex), public_key: retired.publicHex, status: "retired" };
  const alias = { key_id: "briglia-update-authority-alias", public_key: retired.publicHex, status: "active" };
  const within = firstState(s, { keys: [...s.activeKeys, retiredEntry, alias] });
  assert.deepEqual((await put(s.env, await signState(s.release, within), null)).body, { error: "state_key_material_repeated" });
  const first = firstState(s, { keys: [...s.activeKeys, retiredEntry] });
  assert.equal((await put(s.env, await signState(s.release, first), null)).status, 200);
  const later = successorOf(first, { authority_keys: [...s.activeKeys, retiredEntry, alias] });
  assert.deepEqual((await commitOn(s, later, 1)).body, { error: "state_key_material_repeated" });
});

test("state rules: duplicate member names in a state, an envelope or a request are refused", async () => {
  const s = await setup();
  const text = JSON.stringify(firstState(s)).replace('"schema":1,', '"schema":1,"schema":1,');
  assert.deepEqual((await put(s.env, await signRaw(s.release, text), null)).body, { error: "state_duplicate_keys" });
  const good = await signState(s.release, firstState(s));
  const dupEnvelope = good.replace('"format":', '"format":"x","format":');
  assert.equal((await put(s.env, dupEnvelope, null)).status, 403);
  const dupRequest = `{"envelope":${JSON.stringify(good)},"expected_sequence":null,"expected_sequence":null}`;
  assert.deepEqual((await putRaw(s.env, dupRequest)).body, { error: "malformed_request" });
});

test("state rules: the first state introduces a product: no history, not closed, its numbering and sequence within bounds", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const tries = [
    [{ promotedList: [p1] }, "first_state_history"],
    [{ promotedList: [p1], current: null, withdrawn: [withdrawalOf(p1)] }, "first_state_history"],
    [{ next: SUCCESSOR }, "first_state_closed"],
    [{ highest: NUMBERING_START_MAX + 1 }, "first_state_numbering"],
    [{ sequence: STATE_STEP_MAX + 1 }, "first_state_sequence"],
  ];
  for (const [fields, error] of tries) {
    assert.deepEqual((await put(s.env, await signState(s.release, firstState(s, fields)), null)).body, { error, committed: null }, error);
  }
  const start = firstState(s, { sequence: STATE_STEP_MAX, highest: NUMBERING_START_MAX });
  assert.equal((await put(s.env, await signState(s.release, start), null)).status, 200);
  // Its first promotion is the next commit, under the ordinary rules.
  const p = promoted(NUMBERING_START_MAX + 1);
  const promoting = successorOf(start, { promoted: [p], current: currentOf(p), highest_promoted_sequence: p.sequence });
  assert.equal((await commitOn(s, promoting, STATE_STEP_MAX)).status, 200);
});

test("compare-and-swap: a stale writer loses, an identical retry is idempotent however it is formatted", async () => {
  const s = await setup();
  const p1 = promoted(1), p2 = promoted(2);
  const h = await commitHistory(s, { promotions: [p1] });
  const two = await signState(s.release, makeState({ sequence: 3, promotedList: [p1, p2], keys: s.activeKeys }));
  assert.deepEqual((await put(s.env, two, null)).body, { error: "expected_sequence_mismatch", committed: 2 });
  assert.equal((await put(s.env, two, h.sequence)).body.committed, 3);
  assert.deepEqual((await put(s.env, two, 2)).body, { committed: 3, idempotent: true });
  const reformatted = JSON.stringify(JSON.parse(two), null, 2);
  assert.deepEqual((await put(s.env, reformatted, 2)).body, { committed: 3, idempotent: true });
  const twoElse = await signState(s.release, makeState({ sequence: 3, promotedList: [p1, p2], keys: s.activeKeys, current: currentOf(p2, T_PUBLISHED - H) }));
  assert.deepEqual((await put(s.env, twoElse, 3)).body, { error: "same_sequence_different_contents", committed: 3 });
  assert.equal((await put(s.env, await signState(s.release, h.state), 3)).status, 409);
});

test("transitions: withdrawing current is legal, also for the only release, and the next promotion must be newer (N5)", async () => {
  const s = await setup();
  const p1 = promoted(1), p2 = promoted(2);
  const h = await commitHistory(s, { promotions: [p1], withdraw: [p1] });
  assert.equal(h.state.current, null);
  const next = makeState({ sequence: h.sequence + 1, promotedList: [p1, p2], withdrawn: h.withdrawn, keys: s.activeKeys });
  assert.equal((await commitOn(s, next, h.sequence)).body.committed, h.sequence + 1);
});

test("transitions: history is carried forward by value, and current never clears without a withdrawal", async () => {
  const s = await setup();
  const p1 = promoted(1), p2 = promoted(2);
  const retired = await ed25519Pair();
  const keys = [...s.activeKeys, { key_id: keyIdFor("briglia-update-authority-v0", retired.publicHex), public_key: retired.publicHex, status: "retired" }];
  const h = await commitHistory(s, { promotions: [p1, p2], withdraw: [p1], keys });
  const [w1] = h.withdrawn;
  const base = { sequence: h.sequence + 1, promotedList: [p1, p2], withdrawn: [w1], keys };
  const tries = [
    [{ withdrawn: [] }, "withdrawal_dropped"],
    [{ withdrawn: [{ ...w1, reason: "changed" }] }, "withdrawal_dropped"],
    [{ withdrawn: [{ ...w1, version: "1.0.9" }] }, "withdrawal_dropped"],
    [{ promotedList: [p2], withdrawn: [] }, "promoted_dropped"],
    [{ promotedList: [{ ...p1, app_cdhash: "cc".repeat(20) }, p2] }, "promoted_dropped"],
    [{ keys: [keys[0], { ...keys[1], status: "active" }] }, "key_unretired"],
    [{ keys: [keys[0]] }, "key_dropped"],
    [{ current: null }, "current_cleared_without_withdrawal"],
    [{ current: currentOf(p2, T_PUBLISHED - H) }, "current_changed"],
  ];
  for (const [fields, error] of tries) {
    assert.deepEqual((await commitOn(s, makeState({ ...base, ...fields }), h.sequence)).body, { error, committed: h.sequence }, error);
  }
});

test("transitions: a promotion is one new, newest entry that becomes current in the same commit", async () => {
  const s = await setup();
  const p1 = promoted(1), p3 = promoted(3), p4 = promoted(4), p5 = promoted(5);
  const h = await commitHistory(s, { promotions: [p1, p3] });
  const at = (fields) => makeState({ sequence: h.sequence + 1, keys: s.activeKeys, ...fields });
  const inserted = promoted(2); // an earlier sequence slipped into history
  const tries = [
    [at({ promotedList: [p1, inserted, p3], current: currentOf(p3) }), "promotion_not_new"],
    [at({ promotedList: [p1, p3, p4, p5] }), "more_than_one_promotion"],
    [at({ promotedList: [p1, p3, p4], current: currentOf(p3) }), "state_current_not_newest"],
  ];
  for (const [state, error] of tries) {
    const r = await commitOn(s, state, h.sequence);
    assert.ok(r.status === 400 || r.status === 409, error);
    assert.equal(r.body.error, error);
  }
});

test("transitions: a new withdrawal of the current release must carry its version", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const h = await commitHistory(s, { promotions: [p1] });
  const wrong = makeState({ sequence: h.sequence + 1, promotedList: [p1], current: null, withdrawn: [withdrawalOf(p1, "9.9.9")], keys: s.activeKeys });
  assert.deepEqual((await commitOn(s, wrong, h.sequence)).body, { error: "withdrawal_version_mismatch", committed: h.sequence });
});

test("transitions: steps are bounded, the numbering moves only with a promotion, and every commit changes something", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const h = await commitHistory(s, { promotions: [p1] });
  const far = promoted(1 + PROMOTION_STEP_MAX + 1), near = promoted(1 + PROMOTION_STEP_MAX);
  const jump = makeState({ sequence: h.sequence + STATE_STEP_MAX + 1, promotedList: [p1, near], keys: s.activeKeys });
  assert.deepEqual((await commitOn(s, jump, h.sequence)).body, { error: "sequence_step", committed: h.sequence });
  const tooFar = makeState({ sequence: h.sequence + 1, promotedList: [p1, far], keys: s.activeKeys });
  assert.deepEqual((await commitOn(s, tooFar, h.sequence)).body, { error: "promotion_step", committed: h.sequence });
  const ok = makeState({ sequence: h.sequence + STATE_STEP_MAX, promotedList: [p1, near], keys: s.activeKeys });
  assert.equal((await commitOn(s, ok, h.sequence)).status, 200);
  const same = successorOf(ok, { issued: "2026-12-09T00:00:00Z" });
  assert.deepEqual((await commitOn(s, same, ok.sequence)).body, { error: "no_change", committed: ok.sequence });
  // A product with no promotions keeps its numbering start until its first promotion.
  const t = await setup();
  const start = firstState(t, { highest: 40 });
  assert.equal((await put(t.env, await signState(t.release, start), null)).status, 200);
  const other = await ed25519Pair();
  const moved = successorOf(start, { highest_promoted_sequence: 45, authority_keys: [...t.activeKeys, { key_id: "briglia-update-authority-v2", public_key: other.publicHex, status: "active" }] });
  assert.deepEqual((await commitOn(t, moved, 1)).body, { error: "highest_changed", committed: 1 });
});

test("transitions: a closed product only withdraws: no promotion, no key change, and its pointer never moves", async () => {
  const s = await setup();
  const second = await ed25519Pair();
  const keys = [...s.activeKeys, { key_id: "briglia-update-authority-v2", public_key: second.publicHex, status: "active" }];
  const p1 = promoted(1), p2 = promoted(2), p3 = promoted(3);
  const h = await commitHistory(s, { promotions: [p1, p2], keys, close: SUCCESSOR });
  assert.equal(h.state.next_product, SUCCESSOR);
  // Its eligibility answers "closed", even for its current release past its wait: the app follows next_product.
  const a = await answerOf(s, askFor(p2));
  assert.equal(a.eligible, false);
  assert.equal(a.reason, "closed");
  const at = (changes) => successorOf(h.state, changes);
  const third = await ed25519Pair();
  const tries = [
    [at({ promoted: [p1, p2, p3], current: currentOf(p3), highest_promoted_sequence: 3 }), "closed"],
    [at({ authority_keys: [...keys, { key_id: "briglia-update-authority-v3", public_key: third.publicHex, status: "active" }] }), "closed"],
    [at({ authority_keys: [keys[0], { ...keys[1], status: "retired" }] }), "closed"],
    [at({ next_product: "briglia-mac-other" }), "next_product_changed"],
    [at({ next_product: null }), "next_product_changed"],
  ];
  for (const [state, error] of tries) {
    assert.deepEqual((await commitOn(s, state, h.sequence)).body, { error, committed: h.sequence }, error);
  }
  const w1 = at({ withdrawn: [withdrawalOf(p1)] });
  assert.equal((await commitOn(s, w1, h.sequence)).status, 200);
  const w2 = successorOf(w1, { withdrawn: [withdrawalOf(p1), withdrawalOf(p2)], current: null });
  assert.equal((await commitOn(s, w2, w1.sequence)).status, 200);
});

// ------------------------------------------------------------ capacity: the reserve and the rollover (§19)

test("capacity: the reserve covers the largest withdrawal and closing exactly", () => {
  // The largest entries, in compact JSON.
  const largest = { version: "99999.99999.99999", sequence: MAX_INTEGER, manifest_sha256: "a".repeat(64), reason: "x".repeat(100) };
  assert.equal(JSON.stringify(largest).length + 1, WITHDRAWAL_RESERVE_BYTES);
  assert.ok(JSON.stringify({ n: "x".repeat(40) }).length - JSON.stringify({ n: null }).length <= CLOSE_RESERVE_BYTES);
  // A state with 15-digit releases, its sequence about to gain a digit: each mandatory successor keeps its room.
  const top = MAX_INTEGER - 10;
  const list = [1, 2, 3].map((i) => promoted(top + i));
  const keys = [{ key_id: "a", public_key: "b".repeat(64), status: "active" }];
  const S = makeState({ sequence: 999, promotedList: list, current: currentOf(list[2], T_PUBLISHED, "99999.99999.99999"), keys,
                        withdrawn: [withdrawalOf(list[0], "99999.99999.99999", "x".repeat(100))] });
  const room = (state) => roomOf(state, JSON.stringify(state).length);
  // Withdrawing a release that is not current, with the largest entry: exactly the reserve it had.
  const W = successorOf(S, { withdrawn: [...S.withdrawn, withdrawalOf(list[1], "99999.99999.99999", "x".repeat(100))] });
  assert.equal(String(W.sequence).length, String(S.sequence).length + 1);
  assert.equal(room(W), room(S));
  // Withdrawing the current release also clears current: never less room.
  const Wc = successorOf(S, { withdrawn: [...S.withdrawn, withdrawalOf(list[2], "99999.99999.99999", "x".repeat(100))], current: null });
  assert.ok(room(Wc) >= room(S));
  // Closing with the longest product id.
  const C = successorOf(S, { next_product: "z".repeat(40) });
  assert.ok(room(C) >= room(S));
});

test("capacity: from a product too full to promote, every release can still be withdrawn and the product closed, with the largest entries", async () => {
  const longest = "briglia-mac-" + "g".repeat(28);
  const s = await setup({ more: { [longest]: PRODUCT } });
  const start = NUMBERING_START_MAX;
  // A first state padded with retired keys until about 3 KB of room remain.
  const keys = [...s.activeKeys];
  let first = firstState(s, { keys, highest: start });
  for (let n = 0; roomOf(first, JSON.stringify(first).length) > 3000; n++) {
    keys.push(fakeKey(n));
    first = firstState(s, { keys: [...keys], highest: start });
  }
  assert.equal((await put(s.env, await signState(s.release, first), null)).status, 200);
  const versionOf = (p) => `99999.99999.${String(p.sequence % 100000).padStart(5, "0")}`;
  let committed = first, current = null, refused = null;
  const list = [];
  for (let i = 1; i <= 50 && !refused; i++) {
    const p = promoted(start + i);
    const next = makeState({ sequence: committed.sequence + 1, promotedList: [...list, p], current: currentOf(p, T_PUBLISHED, versionOf(p)), keys });
    const r = await commitOn(s, next, committed.sequence);
    if (r.status !== 200) { refused = r; break; }
    assert.ok(r.body.room_bytes >= 0);
    list.push(p);
    current = next.current;
    committed = next;
  }
  assert.ok(list.length >= 3, `only ${list.length} promotions fitted`);
  assert.deepEqual(refused, { status: 400, body: { error: "state_over_capacity" } });
  // Every release is still withdrawable, newest first, with the longest reason, and the product can then be closed.
  const withdrawn = [];
  for (const p of [...list].reverse()) {
    withdrawn.push(withdrawalOf(p, versionOf(p), "x".repeat(100)));
    if (current && current.manifest_sha256 === p.manifest_sha256) current = null;
    const next = makeState({ sequence: committed.sequence + 1, promotedList: [...list], withdrawn: [...withdrawn], current, keys });
    const r = await commitOn(s, next, committed.sequence);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.ok(r.body.room_bytes >= 0);
    committed = next;
  }
  const closing = successorOf(committed, { next_product: longest });
  const r = await commitOn(s, closing, committed.sequence);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(r.body.room_bytes >= 0);
});

test("capacity: the reply reports the room, and warns under 16 KiB", async () => {
  const s = await setup();
  const r = await put(s.env, await signState(s.release, firstState(s)), null);
  assert.ok(r.body.room_bytes > ROOM_WARNING_BYTES && r.body.room_bytes < STATE_CAPACITY_BYTES);
  assert.equal(r.body.capacity_warning, undefined);
  const t = await setup();
  const keys = [...t.activeKeys];
  for (let n = 0; n < 420; n++) keys.push(fakeKey(n));
  const full = await put(t.env, await signState(t.release, firstState(t, { keys })), null);
  assert.equal(full.status, 200, JSON.stringify(full.body));
  assert.ok(full.body.room_bytes < ROOM_WARNING_BYTES);
  assert.equal(full.body.capacity_warning, true);
});

test("successor: a first state naming a predecessor needs it closed in its favour, the same numbering, and no key it retired", async () => {
  const s = await setup();
  const retired = await ed25519Pair();
  const retiredKey = { key_id: keyIdFor("briglia-update-authority-v0", retired.publicHex), public_key: retired.publicHex, status: "retired" };
  const p1 = promoted(1), p2 = promoted(2), p3 = promoted(3);
  const successorFirst = (fields = {}) => makeState({ sequence: 1, keys: s.activeKeys, highest: 2, product: SUCCESSOR, previous: PRODUCT, ...fields });
  const tryFirst = async (state) => (await commitOn(s, state, null, SUCCESSOR)).body;
  // While the predecessor is open (or has no state), the successor cannot start.
  assert.deepEqual(await tryFirst(successorFirst()), { error: "predecessor_not_closed_here", committed: null });
  const h = await commitHistory(s, { promotions: [p1, p2], keys: [...s.activeKeys, retiredKey] });
  assert.deepEqual(await tryFirst(successorFirst()), { error: "predecessor_not_closed_here", committed: null });
  const closed = successorOf(h.state, { next_product: SUCCESSOR });
  assert.equal((await commitOn(s, closed, h.sequence)).status, 200);
  const fresh = await ed25519Pair();
  assert.deepEqual(await tryFirst(successorFirst({ highest: 1 })), { error: "predecessor_numbering", committed: null });
  assert.deepEqual(await tryFirst(successorFirst({ keys: [...s.activeKeys, { ...retiredKey, status: "active" }] })),
    { error: "lineage_key_retired", committed: null });
  assert.deepEqual(await tryFirst(successorFirst({ keys: [...s.activeKeys, { ...retiredKey, public_key: fresh.publicHex, status: "active" }] })),
    { error: "lineage_key_mismatch", committed: null });
  assert.deepEqual(await tryFirst(successorFirst({ keys: [...s.activeKeys, { key_id: "briglia-update-authority-new", public_key: retired.publicHex, status: "active" }] })),
    { error: "lineage_key_mismatch", committed: null });
  // The right first state starts the successor; its numbering continues above the predecessor's.
  const start = successorFirst();
  assert.equal((await commitOn(s, start, null, SUCCESSOR)).status, 200);
  const stale = successorOf(start, { promoted: [promoted(2, { digestOf: 22 })], current: currentOf(promoted(2, { digestOf: 22 })), highest_promoted_sequence: 2 });
  assert.equal((await commitOn(s, stale, 1, SUCCESSOR)).body.error, "promotion_not_new");
  const next = successorOf(start, { promoted: [p3], current: currentOf(p3), highest_promoted_sequence: 3 });
  assert.equal((await commitOn(s, next, 1, SUCCESSOR)).status, 200);
  const renamed = successorOf(next, { previous_product: null, withdrawn: [withdrawalOf(p3)], current: null });
  assert.equal((await commitOn(s, renamed, 2, SUCCESSOR)).body.error, "previous_product_changed");
  // The app, following next_product, gets its answers from the successor; the predecessor answers "closed".
  assert.equal((await answerOf(s, askFor(p3), SUCCESSOR)).reason, "ok");
  assert.equal((await answerOf(s, askFor(p2))).reason, "closed");
});

test("successor: every product keeps numbering room; a predecessor numbered past it ends the chain", () => {
  // Reachable only after about 7 × 10^9 generations from a start of 10^12, so checked on the rule itself.
  const keys = [{ key_id: "a", public_key: "b".repeat(64), status: "active" }];
  const at = (highest) => [
    makeState({ sequence: 1, keys, highest, product: SUCCESSOR, previous: PRODUCT }),
    { list: [makeState({ sequence: 9, keys, highest, next: SUCCESSOR })] },
  ];
  assert.equal(successorStartError(...at(MAX_INTEGER - NUMBERING_ROOM)), null);
  assert.equal(successorStartError(...at(MAX_INTEGER - NUMBERING_ROOM + 1)), "numbering_exhausted");
});

test("successor: a predecessor closed in favour of another product does not start it, and the configuration names the predecessor", async () => {
  const s = await setup({ more: { "briglia-mac-other": PRODUCT } });
  const h = await commitHistory(s, { promotions: [promoted(1)], close: "briglia-mac-other" });
  assert.equal(h.state.next_product, "briglia-mac-other");
  const state = makeState({ sequence: 1, keys: s.activeKeys, highest: 1, product: SUCCESSOR, previous: PRODUCT });
  assert.deepEqual((await commitOn(s, state, null, SUCCESSOR)).body, { error: "predecessor_not_closed_here", committed: null });
  // A product bound to a predecessor cannot start as a root, nor name another predecessor; a root cannot name one.
  const asRoot = makeState({ sequence: 1, keys: s.activeKeys, product: SUCCESSOR });
  assert.deepEqual((await commitOn(s, asRoot, null, SUCCESSOR)).body, { error: "first_state_predecessor", committed: null });
  const elsewhere = makeState({ sequence: 1, keys: s.activeKeys, highest: 1, product: SUCCESSOR, previous: "briglia-mac-other" });
  assert.deepEqual((await commitOn(s, elsewhere, null, SUCCESSOR)).body, { error: "first_state_predecessor", committed: null });
  const t = await setup();
  const rootNaming = makeState({ sequence: 1, keys: t.activeKeys, previous: SUCCESSOR });
  assert.deepEqual((await commitOn(t, rootNaming, null)).body, { error: "first_state_predecessor", committed: null });
});

test("closing: only in favour of a product the configuration binds to this one, and that has not started", async () => {
  const s = await setup({ more: { "briglia-mac-root2": null, "briglia-mac-late": PRODUCT } });
  const h = await commitHistory(s, { promotions: [promoted(1)] });
  const closeTo = (target) => successorOf(h.state, { next_product: target });
  // Not configured, configured as a root, or bound to another predecessor.
  assert.deepEqual((await commitOn(s, closeTo("briglia-mac-nowhere"), h.sequence)).body, { error: "successor_not_bound", committed: h.sequence });
  assert.deepEqual((await commitOn(s, closeTo("briglia-mac-root2"), h.sequence)).body, { error: "successor_not_bound", committed: h.sequence });
  // A bound product that has somehow started already (here: started as a root, then rebound in the configuration).
  const config = JSON.parse(s.env.PRODUCTS);
  delete config["briglia-mac-late"].predecessor;
  s.env.PRODUCTS = JSON.stringify(config);
  assert.equal((await commitOn(s, makeState({ sequence: 1, keys: s.activeKeys, product: "briglia-mac-late" }), null, "briglia-mac-late")).status, 200);
  config["briglia-mac-late"].predecessor = PRODUCT;
  s.env.PRODUCTS = JSON.stringify(config);
  assert.deepEqual((await commitOn(s, closeTo("briglia-mac-late"), h.sequence)).body, { error: "successor_already_started", committed: h.sequence });
  // The bound successor that has not started: accepted.
  assert.equal((await commitOn(s, closeTo(SUCCESSOR), h.sequence)).status, 200);
});

test("closing: a target whose lookup fails is never taken as not started, and the product stays open", async () => {
  const s = await setup();
  const h = await commitHistory(s, { promotions: [promoted(1)] });
  const before = (await getState(s.env)).text;
  const closing = successorOf(h.state, { next_product: SUCCESSOR });
  for (const mode of ["500", "throw"]) {
    s.env.STATE.failing.set(SUCCESSOR, mode);
    assert.deepEqual((await commitOn(s, closing, h.sequence)).body, { error: "successor_unreadable", committed: h.sequence }, mode);
    assert.equal((await getState(s.env)).text, before, "nothing committed");
  }
  s.env.STATE.failing.delete(SUCCESSOR);
  assert.equal((await commitOn(s, closing, h.sequence)).status, 200);
});

test("lineage: a withdrawal reads nothing outside its product, so it never waits on another one", async () => {
  const s = await setup();
  const p1 = promoted(1), p2 = promoted(2), p3 = promoted(3), p4 = promoted(4);
  const g1 = await commitHistory(s, { promotions: [p1, p2], close: SUCCESSOR });
  const g2 = await commitHistory(s, { product: SUCCESSOR, previous: PRODUCT, start: 2, promotions: [p3] });
  // Every other product unreachable: the closed predecessor still withdraws, and so does the successor.
  s.env.STATE.failing.set(SUCCESSOR, "throw");
  const w1 = successorOf(g1.state, { withdrawn: [withdrawalOf(p1)] });
  assert.equal((await commitOn(s, w1, g1.sequence)).status, 200);
  s.env.STATE.failing.delete(SUCCESSOR);
  s.env.STATE.failing.set(PRODUCT, "throw");
  const w3 = successorOf(g2.state, { withdrawn: [withdrawalOf(p3)], current: null });
  assert.equal((await commitOn(s, w3, g2.sequence, SUCCESSOR)).status, 200);
  // A promotion needs the lineage, so it waits until it can be read.
  const promote = successorOf(w3, { promoted: [p3, p4], current: currentOf(p4), highest_promoted_sequence: 4 });
  assert.deepEqual((await commitOn(s, promote, w3.sequence, SUCCESSOR)).body, { error: "lineage_unreadable", committed: w3.sequence });
  s.env.STATE.failing.delete(PRODUCT);
  assert.equal((await commitOn(s, promote, w3.sequence, SUCCESSOR)).status, 200);
});

test("lineage: a key a predecessor or any ancestor retired is never active again, and ids and materials stay paired, at the start and later", async () => {
  const g3 = "briglia-mac-g3";
  const s = await setup({ more: { [g3]: SUCCESSOR } });
  const retired = await ed25519Pair();
  const retiredKey = { key_id: keyIdFor("briglia-update-authority-v0", retired.publicHex), public_key: retired.publicHex, status: "retired" };
  // Generation 1 retires a key, and closes; generation 2 starts without listing it.
  const g1 = await commitHistory(s, { promotions: [promoted(1)], keys: [...s.activeKeys, retiredKey], close: SUCCESSOR });
  const g2 = await commitHistory(s, { product: SUCCESSOR, previous: PRODUCT, start: g1.state.highest_promoted_sequence, promotions: [promoted(2)] });
  // A later commit of generation 2 cannot bring the retired key back, under its id or under another.
  const addKey = (key) => successorOf(g2.state, { authority_keys: [...s.activeKeys, key] });
  const other = await ed25519Pair();
  const tries = [
    [{ ...retiredKey, status: "active" }, "lineage_key_retired"],
    [{ key_id: "briglia-update-authority-alias", public_key: retired.publicHex, status: "active" }, "lineage_key_mismatch"],
    [{ ...retiredKey, public_key: other.publicHex, status: "active" }, "lineage_key_mismatch"],
  ];
  for (const [key, error] of tries) {
    assert.deepEqual((await commitOn(s, addKey(key), g2.sequence, SUCCESSOR)).body, { error, committed: g2.sequence }, error);
  }
  // A key new to the whole lineage is fine; a withdrawal needs no lineage at all.
  assert.equal((await commitOn(s, addKey({ key_id: "briglia-update-authority-v9", public_key: other.publicHex, status: "active" }), g2.sequence, SUCCESSOR)).status, 200);
  // Generation 3 cannot start with the key generation 1 retired either.
  const g2closed = successorOf(successorOf(g2.state, { authority_keys: [...s.activeKeys, { key_id: "briglia-update-authority-v9", public_key: other.publicHex, status: "active" }] }), { next_product: g3 });
  assert.equal((await commitOn(s, g2closed, g2.sequence + 1, SUCCESSOR)).status, 200);
  const g3first = (keys) => makeState({ sequence: 1, keys, highest: 2, product: g3, previous: SUCCESSOR });
  assert.deepEqual((await commitOn(s, g3first([...s.activeKeys, { ...retiredKey, status: "active" }]), null, g3)).body, { error: "lineage_key_retired", committed: null });
  assert.equal((await commitOn(s, g3first(s.activeKeys), null, g3)).status, 200);
});

test("lineage: a digest promoted anywhere upstream is never promoted again, whether it was withdrawn before or after", async () => {
  const s = await setup();
  const p1 = promoted(1), p2 = promoted(2);
  const g1 = await commitHistory(s, { promotions: [p1, p2], withdraw: [p1], close: SUCCESSOR });
  const g2 = await commitHistory(s, { product: SUCCESSOR, previous: PRODUCT, start: 2 });
  const promote = (p) => successorOf(g2.state, { promoted: [p], current: currentOf(p), highest_promoted_sequence: p.sequence });
  // The digest withdrawn upstream, and the one still current upstream (which could be withdrawn there later).
  assert.deepEqual((await commitOn(s, promote(promoted(3, { digestOf: 1 })), g2.sequence, SUCCESSOR)).body, { error: "lineage_digest_repeated", committed: g2.sequence });
  assert.deepEqual((await commitOn(s, promote(promoted(3, { digestOf: 2 })), g2.sequence, SUCCESSOR)).body, { error: "lineage_digest_repeated", committed: g2.sequence });
  assert.equal((await commitOn(s, promote(promoted(3)), g2.sequence, SUCCESSOR)).status, 200);
  // The closed predecessor still withdraws its own release; the successor never offered it.
  const late = successorOf(g1.state, { withdrawn: [...g1.withdrawn, withdrawalOf(p2)], current: null });
  assert.equal((await commitOn(s, late, g1.sequence)).status, 200);
});

test("lineage: a product with the most ancestors cannot close, so no successor is ever stranded", async () => {
  const names = Array.from({ length: LINEAGE_MAX + 2 }, (_, i) => (i === 0 ? PRODUCT : `briglia-mac-chain-${i}`));
  const more = {};
  for (let i = 1; i < names.length; i++) more[names[i]] = names[i - 1];
  const s = await setup({ more });
  let previous = null, start = 0;
  for (let i = 0; i <= LINEAGE_MAX; i++) {
    const h = await commitHistory(s, { product: names[i], previous, start, promotions: [promoted(start + 1)] });
    const close = successorOf(h.state, { next_product: names[i + 1] });
    const r = await commitOn(s, close, h.sequence, names[i]);
    if (i < LINEAGE_MAX) {
      assert.equal(r.status, 200, `${names[i]}: ${JSON.stringify(r.body)}`);
    } else {
      // This product has LINEAGE_MAX ancestors: its successor would have one too many.
      assert.deepEqual(r.body, { error: "lineage_too_deep", committed: h.sequence });
    }
    previous = names[i];
    start += 1;
  }
});

// ------------------------------------------------------------ eligibility

test("eligibility: the current release past its wait is eligible, the answer echoes everything and verifies", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const h = await commitHistory(s, { promotions: [p1] });
  const r = await ask(s.env, askFor(p1));
  assert.equal(r.status, 200);
  const { payload } = await openAnswer(s.answer, r.text);
  assert.equal(payload.eligible, true);
  assert.equal(payload.reason, "ok");
  assert.equal(payload.nonce, r.request.nonce);
  assert.equal(payload.kind, "update");
  assert.equal(payload.sequence, 1);
  assert.equal(payload.version, "1.0.1");
  assert.equal(payload.manifest_sha256, p1.manifest_sha256);
  assert.equal(payload.client_bundle_id, BUNDLE_ID);
  assert.equal(payload.state_sequence, h.sequence);
  assert.equal(payload.product, PRODUCT);
  assert.equal(Date.parse(payload.expires_at) - Date.parse(payload.issued_at), 5 * 60 * 1000);
  assert.equal(Date.parse(payload.eligible_at), T_PUBLISHED + 4 * H);
});

test("eligibility: too new, not current and unknown are refused with their reason", async () => {
  const s = await setup();
  const p1 = promoted(1), p3 = promoted(3);
  await commitHistory(s, { promotions: [p1, p3], published: Date.now() - 1 * H });
  assert.equal((await answerOf(s, askFor(p3))).reason, "too_new");
  assert.equal((await answerOf(s, askFor(p1))).reason, "not_current");
  assert.equal((await answerOf(s, { manifest_sha256: digest(8), sequence: 8, version: "1.0.8" })).reason, "unknown_release");
});

test("eligibility: a withdrawn digest is refused whatever sequence it is asked with", async () => {
  const s = await setup();
  const p1 = promoted(1), p2 = promoted(2);
  await commitHistory(s, { promotions: [p1, p2], withdraw: [p1] });
  const a = await answerOf(s, askFor(p1));
  assert.equal(a.eligible, false);
  assert.equal(a.reason, "withdrawn");
  assert.equal((await answerOf(s, { manifest_sha256: p1.manifest_sha256, sequence: 2, version: "1.0.2" })).reason, "withdrawn");
});

test("eligibility: another client identity is refused even for an otherwise eligible release", async () => {
  const s = await setup();
  const p1 = promoted(1);
  await commitHistory(s, { promotions: [p1] });
  const a = await answerOf(s, { ...askFor(p1), client: { bundle_id: "com.example.other", version: "1" } });
  assert.equal(a.eligible, false);
  assert.equal(a.reason, "wrong_client");
});

test("eligibility: a withdrawal committed between two checks seconds apart is seen by the second", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const h = await commitHistory(s, { promotions: [p1] });
  assert.equal((await answerOf(s, askFor(p1))).eligible, true);
  const w = makeState({ sequence: h.sequence + 1, promotedList: [p1], current: null, withdrawn: [withdrawalOf(p1)], keys: s.activeKeys });
  assert.equal((await commitOn(s, w, h.sequence)).status, 200);
  const second = await answerOf(s, askFor(p1));
  assert.equal(second.eligible, false);
  assert.equal(second.reason, "withdrawn");
  assert.equal(second.state_sequence, h.sequence + 1);
});

test("eligibility: no answer with a key the committed state does not list as active", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const other = await ed25519Pair();
  const keys = [{ ...s.activeKeys[0], status: "retired" }, { key_id: keyIdFor("briglia-update-authority-v2", other.publicHex), public_key: other.publicHex, status: "active" }];
  await commitHistory(s, { promotions: [p1], keys });
  const r = await ask(s.env, askFor(p1));
  assert.equal(r.status, 503);
  assert.match(r.text, /answer_key_not_active/);
});

test("eligibility: no answer when the listed active key has other public material", async () => {
  const s = await setup();
  const p1 = promoted(1);
  const other = await ed25519Pair();
  await commitHistory(s, { promotions: [p1], keys: [{ key_id: s.answer.keyId, public_key: other.publicHex, status: "active" }] });
  const r = await ask(s.env, askFor(p1));
  assert.equal(r.status, 503);
  assert.match(r.text, /answer_key_not_active/);
});

test("eligibility: malformed requests, a non-canonical nonce, an unknown product and no state are refused", async () => {
  const s = await setup();
  assert.equal((await ask(s.env)).status, 503); // no state yet
  assert.equal((await put(s.env, await signState(s.release, firstState(s)), null)).status, 200);
  const nonCanonical = Buffer.alloc(32, 1).toString("base64url").slice(0, 42) + "B"; // same length and alphabet, extra bits set
  for (const fields of [{ nonce: "short" }, { nonce: nonCanonical }, { kind: "self" }, { product: "other" }, { manifest_sha256: "XYZ" },
                        { manifest_sha256: [digest(1)] }, { version: "1.0.1-dev" }, { version: "123456.0.1" }, { extra: 1 }]) {
    assert.equal((await ask(s.env, fields)).status, 400, JSON.stringify(fields));
  }
  const dup = `{"product":"${PRODUCT}","product":"${PRODUCT}","kind":"update","manifest_sha256":"${digest(1)}","sequence":1,"version":"1.0.1","nonce":"${Buffer.alloc(32).toString("base64url")}","client":{"bundle_id":"${BUNDLE_ID}","version":"1"}}`;
  assert.equal((await askRaw(s.env, dup)).status, 400);
  const unknown = await worker.fetch(new Request("https://authority.test/v1/state/nope", { headers: { "cf-connecting-ip": "192.0.2.10" } }), s.env);
  assert.equal(unknown.status, 404);
  const wrongMethod = await worker.fetch(new Request(`https://authority.test/v1/state/${PRODUCT}`, { method: "DELETE" }), s.env);
  assert.equal(wrongMethod.status, 404);
  const internal = await worker.fetch(new Request(`https://authority.test/internal/committed?product=${PRODUCT}`, { headers: { "cf-connecting-ip": "192.0.2.10" } }), s.env);
  assert.equal(internal.status, 404);
  assert.match(await internal.text(), /not_found/);
});

test("eligibility: the wait ends exactly at published + delay; 30 s before it the answer is too new", async () => {
  const s = await setup();
  const p1 = promoted(1);
  await commitHistory(s, { promotions: [p1], published: Date.now() - 4 * H + 30_000 });
  const a = await answerOf(s, askFor(p1));
  assert.equal(a.reason, "too_new");
  assert.equal(a.eligible, false);
});

test("eligibility: the signature covers exactly the CLI's domain input, NUL-separated", async () => {
  const s = await setup();
  const p1 = promoted(1);
  await commitHistory(s, { promotions: [p1] });
  const r = await ask(s.env, askFor(p1));
  const envelope = JSON.parse(r.text);
  assert.deepEqual(Object.keys(envelope).sort(), ["channel", "format", "keyId", "payload", "signature"]);
  const payload = Buffer.from(envelope.payload, "base64");
  const message = Buffer.concat([Buffer.from(`ada-release-envelope-v1\0briglia-update-authority\0${envelope.keyId}\0`, "utf8"), payload]);
  assert.equal(await webcrypto.subtle.verify({ name: "Ed25519" }, s.answer.publicKey, Buffer.from(envelope.signature, "base64"), message), true);
});

// ------------------------------------------------------------ configuration and the router

test("config: a malformed release key in the configuration disables the product", async () => {
  const s = await setup();
  assert.equal((await put(s.env, await signState(s.release, firstState(s)), null)).status, 200);
  const config = JSON.parse(s.env.PRODUCTS);
  config[PRODUCT].release_keys[0].public_key_hex = config[PRODUCT].release_keys[0].public_key_hex.slice(0, 62) + "zz";
  s.env.PRODUCTS = JSON.stringify(config);
  const g = await getState(s.env);
  assert.equal(g.status, 404);
  assert.match(g.text, /unknown_product/);
});

test("router: a refused, failing or missing limiter answers 429 (only the local lab may run without one)", async () => {
  const s = await setup();
  s.env.IP_LIMITER.allow = false;
  assert.equal((await getState(s.env)).status, 429);
  s.env.IP_LIMITER.allow = true;
  s.env.IP_LIMITER.fail = true;
  assert.equal((await getState(s.env)).status, 429);
  s.env.IP_LIMITER.fail = false;
  s.env.PUT_LIMITER.allow = false;
  assert.equal((await put(s.env, "{}", null)).status, 429);
  delete s.env.IP_LIMITER;
  assert.equal((await getState(s.env)).status, 429);
  s.env.LOCAL_ONLY = "1";
  s.env.LIMITERS_OPTIONAL = "1";
  assert.equal((await getState(s.env)).status, 404); // runs (nothing committed)
});

test("router: a settable clock outside the local runtime refuses every request, and moves the wait inside it", async () => {
  const s = await setup();
  const p1 = promoted(1);
  await commitHistory(s, { promotions: [p1], published: Date.now() - 1 * H });
  s.env.DEV_CLOCK_OFFSET_SECONDS = "3600";
  assert.equal((await getState(s.env)).status, 500);
  s.env.LOCAL_ONLY = "1";
  s.env.DEV_CLOCK_OFFSET_SECONDS = String(4 * 3600);
  assert.equal((await answerOf(s, askFor(p1))).reason, "ok");
});

test("router: an oversize body is refused, with or without a declared length", async () => {
  const s = await setup();
  const big = "x".repeat(200 * 1024);
  const declared = await worker.fetch(new Request(`https://authority.test/v1/state/${PRODUCT}`, { method: "PUT", headers: { "cf-connecting-ip": "192.0.2.10" }, body: big }), s.env);
  assert.equal(declared.status, 413);
  const stream = new ReadableStream({ start(c) { for (let i = 0; i < 4; i++) c.enqueue(new TextEncoder().encode("y".repeat(64 * 1024))); c.close(); } });
  const undeclared = await worker.fetch(new Request(`https://authority.test/v1/state/${PRODUCT}`, { method: "PUT", headers: { "cf-connecting-ip": "192.0.2.10" }, body: stream, duplex: "half" }), s.env);
  assert.equal(undeclared.status, 413);
});

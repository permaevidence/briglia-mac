// Drives the authority inside workerd: commits a first state and a promotion signed with the test release key, asks
// twice (before and after a withdrawal), races two different promotions, and prints one RESULT line the Node test
// reads. No network.
import { signEnvelope, authenticateEnvelope, STATE_CHANNEL, ANSWER_CHANNEL } from "./authority.js";

const H = 3600 * 1000;
const iso = (ms) => new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(".000Z", "Z");

export default {
  async test(ctrl, env) {
    const release = JSON.parse(env.RELEASE);
    const answerKey = JSON.parse(env.ANSWER_PUBLIC);
    const releaseKey = await crypto.subtle.importKey("jwk", { kty: "OKP", crv: "Ed25519", d: release.jwk.d, x: release.jwk.x }, { name: "Ed25519" }, false, ["sign"]);
    const published = iso(Date.now() - 5 * H);
    const keys = [{ key_id: answerKey.key_id, public_key: answerKey.public_hex, status: "active" }];
    const p1 = { sequence: 1, manifest_sha256: "11".repeat(32), app_cdhash: "aa".repeat(20), starter_cdhash: "bb".repeat(20) };
    const pA = { sequence: 2, manifest_sha256: "22".repeat(32), app_cdhash: "cc".repeat(20), starter_cdhash: "dd".repeat(20) };
    const pB = { sequence: 2, manifest_sha256: "33".repeat(32), app_cdhash: "ee".repeat(20), starter_cdhash: "ff".repeat(20) };
    const currentOf = (p) => ({ manifest_sha256: p.manifest_sha256, sequence: p.sequence, version: `1.0.${p.sequence}`, published });
    const state = (sequence, promoted, current, withdrawn) => ({
      schema: 1, product: "briglia-mac", sequence, issued: published, current,
      highest_promoted_sequence: promoted.length ? promoted[promoted.length - 1].sequence : 0,
      promoted, withdrawn, authority_keys: keys, previous_product: null, next_product: null,
    });
    const enc = (s) => new TextEncoder().encode(JSON.stringify(s));
    const putState = async (s, expected) => {
      const envelope = await signEnvelope(STATE_CHANNEL, release.key_id, releaseKey, enc(s));
      const r = await env.AUTHORITY.fetch(`https://authority/v1/state/${s.product}`, { method: "PUT", body: JSON.stringify({ envelope, expected_sequence: expected }) });
      return r.status;
    };
    const askOnce = async (product = "briglia-mac", p = p1) => {
      const nonce = btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32)))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
      const r = await env.AUTHORITY.fetch(`https://authority/v1/eligibility?product=${product}`, { method: "POST", body: JSON.stringify({ product, kind: "update", manifest_sha256: p.manifest_sha256, sequence: p.sequence, version: `1.0.${p.sequence}`, nonce, client: { bundle_id: "com.permaevidence.briglia.mac", version: "1.0.0" } }) });
      const text = await r.text();
      const auth = await authenticateEnvelope(text, ANSWER_CHANNEL, [{ key_id: answerKey.key_id, public_key_hex: answerKey.public_hex }]);
      if (auth.error) return { status: r.status, error: auth.error };
      const a = JSON.parse(new TextDecoder().decode(auth.payload));
      return { status: r.status, eligible: a.eligible, reason: a.reason, nonceOk: a.nonce === nonce, state_sequence: a.state_sequence };
    };
    const committedCurrent = async () => {
      const g = await env.AUTHORITY.fetch("https://authority/v1/state/briglia-mac");
      const text = await g.text();
      const payload = JSON.parse(text).payload;
      const bytes = Uint8Array.from(atob(payload), (c) => c.charCodeAt(0));
      return { status: g.status, cache: g.headers.get("cache-control"), state: JSON.parse(new TextDecoder().decode(bytes)) };
    };
    const withdrawal = [{ version: "1.0.1", sequence: 1, manifest_sha256: p1.manifest_sha256, reason: "test" }];
    const out = {};
    out.put1 = await putState(state(1, [], null, []), null);
    out.put2 = await putState(state(2, [p1], currentOf(p1), []), 1);
    out.ask1 = await askOnce();
    out.put3 = await putState(state(3, [p1], null, withdrawal), 2);
    out.ask2 = await askOnce();
    const g = await committedCurrent();
    out.get = { status: g.status, cache: g.cache };
    // A race: two different promotions, both against expected sequence 3, sent at once. The stored state must be the
    // one whose request answered 200.
    const sA = state(4, [p1, pA], currentOf(pA), withdrawal);
    const sB = state(4, [p1, pB], currentOf(pB), withdrawal);
    const [statusA, statusB] = await Promise.all([putState(sA, 3), putState(sB, 3)]);
    out.race = [statusA, statusB];
    const winner = statusA === 200 ? pA : statusB === 200 ? pB : null;
    const after = await committedCurrent();
    out.raceStoredIsTheWinner = winner !== null && after.state.sequence === 4 && after.state.current.manifest_sha256 === winner.manifest_sha256;
    // The rollover: close the product in favour of its successor, whose first commit reads the predecessor's
    // Durable Object; then a promotion there is answered, and the closed product answers "closed".
    out.close = await putState({ ...after.state, sequence: 5, next_product: "briglia-mac-g2" }, 4);
    const g2 = (sequence, promoted, current) => ({ ...state(sequence, promoted, current, []), product: "briglia-mac-g2", previous_product: "briglia-mac", highest_promoted_sequence: promoted.length ? promoted[promoted.length - 1].sequence : 2 });
    out.g2first = await putState(g2(1, [], null), null);
    const p3 = { sequence: 3, manifest_sha256: "44".repeat(32), app_cdhash: "12".repeat(20), starter_cdhash: "34".repeat(20) };
    out.g2promote = await putState(g2(2, [p3], currentOf(p3)), 1);
    out.g2ask = await askOnce("briglia-mac-g2", p3);
    out.closedAsk = await askOnce("briglia-mac", winner);
    console.log("RESULT " + JSON.stringify(out));
  },
};

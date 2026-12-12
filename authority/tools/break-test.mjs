// Planted bugs: each one is applied alone to a scratch copy of the repo, the
// test suite is run, and the bug counts as caught only when at least one test
// fails on an AssertionError while every test of the unbroken suite still ran
// (same count, same names, nothing cancelled, no file-level failure, no
// timeout). Anything else — a syntax error, a missing export, a crash, a
// cancelled or timed-out test, only non-assertion errors — is INCONCLUSIVE and
// fails the run like an escape. Two controls (kind "control") are deliberate
// compile/export breaks that must come out inconclusive.
//
//   node tools/break-test.mjs            all bugs and controls
//   node tools/break-test.mjs B3 B17     only these (an unknown id is an error)
//   node tools/break-test.mjs --check-anchors   every anchor occurs exactly once
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const ROOT = fileURLToPath(new URL("..", import.meta.url));
const W = "src/authority.js";
const R = "src/worker.js";

// [id, file, anchor (exactly once), replacement, what it breaks, the test(s) whose assertion must catch it | "control"]
export const BREAKS = [
  ["A1", W, 'if (!ok) return { error: "bad_signature" };', "", "signature not checked", ["commit: a forged signature"]],
  ["A2", W, "`${FORMAT}\\0${channel}\\0${keyId}\\0`", "`${FORMAT}\\0${keyId}\\0`", "domain input without the channel", ["eligibility: the signature covers exactly"]],
  ["A3", W, 'if (envelope.channel !== channel) return { error: "wrong_channel" };', "", "channel not checked", ["commit: a forged signature"]],
  ["A4", W, "return bytesToBase64(bytes) === text ? bytes : null;", "return bytes;", "non-canonical base64 accepted", ["encoding:"]],
  ["A5", W, 'if (!exactKeys(state, STATE_FIELDS)) return { error: "state_fields" };', 'if (!STATE_FIELDS.every((k) => k in state)) return { error: "state_fields" };', "unknown state fields accepted", ["state rules: a state that breaks"]],
  ["A6", W, 'if (withdrawnDigests.has(c.manifest_sha256)) return { error: "state_current_withdrawn" };', "", "a withdrawn release can be current", ["state rules: a state that breaks"]],
  ["A7", W, 'if (req.expected_sequence !== committedSeq) return json(409, { error: "expected_sequence_mismatch", committed: committedSeq });', "", "no compare-and-swap", ["compare-and-swap"]],
  ["A8", W, "return C.payload_b64 === payloadB64 && C.key_id === auth.keyId", "return true", "same sequence, other contents, accepted", ["compare-and-swap"]],
  ["A9", W, 'if (!v || !sameWithdrawal(w, v)) return "withdrawal_dropped";', "", "a withdrawal can be dropped or changed", ["transitions: history is carried"]],
  ["A10", W, 'if (k.status === "retired" && m.status !== "retired") return "key_unretired";', "", "a retired key can come back", ["transitions: history is carried"]],
  ["A11", W, 'if (!N.withdrawn.some((e) => e.manifest_sha256 === C.current.manifest_sha256)) return "current_cleared_without_withdrawal";', "", "current cleared without a withdrawal", ["transitions: history is carried"]],
  ["A12", W, 'reason = now >= eligibleAt ? "ok" : "too_new";', 'reason = "ok";', "no four-hour wait", ["eligibility: too new"]],
  ["A13", W, 'if (withdrawn) reason = "withdrawn";', 'if (false) reason = "withdrawn";', "withdrawals ignored by the answer", ["eligibility: a withdrawn digest"]],
  ["A14", W, "nonce: req.nonce, client_bundle_id", 'nonce: "x", client_bundle_id', "nonce not echoed", ["eligibility: the current release past"]],
  ["A15", W, 'if (!listed || listed.status !== "active" || listed.public_key !== mine.publicHex)', "if (!listed || listed.public_key !== mine.publicHex)", "answers with a retired key", ["eligibility: no answer with a key the committed state"]],
  ["A15b", W, 'if (!listed || listed.status !== "active" || listed.public_key !== mine.publicHex)', 'if (!listed || listed.status !== "active")', "answers with other public material", ["eligibility: no answer when the listed active key"]],
  ["A16", W, "export const ANSWER_VALIDITY_MS = 5 * 60 * 1000;", "export const ANSWER_VALIDITY_MS = 60 * 60 * 1000;", "answers valid for an hour", ["eligibility: the current release past"]],
  ["A17", R, "return true; // a failing limiter fails closed", "return false; // a failing limiter fails closed", "a failing limiter fails open", ["router: a refused"]],
  ["A17b", R, 'if (!limiter) return !(env.LOCAL_ONLY === "1" && env.LIMITERS_OPTIONAL === "1");', "if (!limiter) return false;", "a missing limiter fails open", ["router: a refused"]],
  ["A18", W, 'if (env.LOCAL_ONLY !== "1") throw new Error("DEV_CLOCK_OFFSET_SECONDS outside the local runtime");', "", "settable clock outside the local runtime", ["router: a settable clock"]],
  ["A19", W, 'if (req.client.bundle_id !== config.bundle_id) reason = "wrong_client";', "", "client identity not checked", ["eligibility: another client identity"]],
  ["A20", W, "state_sequence: C.sequence, eligible", "state_sequence: 0, eligible", "state sequence not reported", ["eligibility: a withdrawal committed between"]],
  ["A21", W, 'return new Response(c.envelope, { status: 200, headers: { "content-type": "application/json", "cache-control": "no-store" } });', 'return new Response(c.envelope, { status: 200, headers: { "content-type": "application/json", "cache-control": "max-age=300" } });', "state served cacheable", ["commit: the first state commits"]],
  ["A22", W, "    if (total > limit) {", "    if (false) {", "an undeclared stream is not capped", ["router: an oversize body"]],
  ["A23", W, 'if (!q || !samePromotion(p, q)) return "promoted_dropped";', "", "a promotion can be dropped or changed", ["transitions: history is carried"]],
  ["A24", W, 'if (!m || m.public_key !== k.public_key) return "key_dropped";', "if (!m || m.public_key !== k.public_key) continue;", "an authority key can be dropped", ["transitions: history is carried"]],
  ["A25", W, "reason = now >= eligibleAt", "reason = now + 60000 >= eligibleAt", "the wait ends a minute early", ["eligibility: the wait ends exactly"]],
  ["A26", W, 'if (digests.has(p.manifest_sha256)) return { error: "state_promoted_digest_repeated" };', "", "a digest promoted twice", ["state rules: one promotion per digest"]],
  ["A27", W, 'if (material.has(k.public_key)) return { error: "state_key_material_repeated" };', "", "retired key material under a new id", ["state rules: retirement is by key material"]],
  ["A28", W, 'const isString = (v, re) => typeof v === "string" && re.test(v);', "const isString = (v, re) => re.test(v);", "types coerced before format checks", ["state rules: every field has its JSON type"]],
  ["A29", W, "if (!Number.isFinite(ms) || isoSeconds(ms) !== text) return null;", "if (!Number.isFinite(ms)) return null;", "impossible dates normalized", ["state rules: every field has its JSON type"]],
  ["A30", W, 'if (a.sequence <= C.highest_promoted_sequence) return "promotion_not_new";', "", "an earlier promotion inserted into history", ["transitions: a promotion is one new", "successor: a first state naming"]],
  ["A31", W, 'if (added.length > 1) return "more_than_one_promotion";', "", "several promotions in one commit", ["transitions: a promotion is one new"]],
  ["A32", W, 'if (C.current !== null && w.manifest_sha256 === C.current.manifest_sha256 && w.version !== C.current.version) return "withdrawal_version_mismatch";', "", "a withdrawal of current with another version", ["transitions: a new withdrawal of the current"]],
  ["A33", W, 'if (top.keys.has(key)) return "duplicate_member";', "", "duplicate member names accepted", ["encoding:", "state rules: duplicate member names"]],
  ["A34", W, "return bytes !== null && bytes.length === 32;", "return true;", "a non-canonical nonce accepted", ["eligibility: malformed requests"]],
  ["A35", W, 'if (room < 0) return { error: "state_over_capacity" };', "", "no capacity bound", ["capacity: from a product too full"]],
  ["A36", W, 'if (!exactKeys(k, ["key_id", "public_key_hex"]) || !isString(k.key_id, KEY_ID) || !isString(k.public_key_hex, HEX64)) return null;', "", "a malformed release key pin accepted", ["config: a malformed release key"]],
  ["A37", W, "const INTEGER_TOKEN = /^(0|-?[1-9][0-9]{0,14})$/;", "const INTEGER_TOKEN = /^(0|-?[1-9][0-9]{0,15})$/;", "16-digit integers accepted (JSON.parse rounds them)", ["encoding:", "state rules: the payload is the compact JSON"]],
  ["A38", W, 'if (canonical.length !== payloadBytes.length || canonical.some((b, i) => b !== payloadBytes[i])) return { error: "state_not_canonical" };', "", "a payload that is not its own compact JSON", ["state rules: the payload is the compact JSON"]],
  ["A39", W, 'if (!INTEGER_TOKEN.test(text.slice(i, j))) return "number_form";', "", "fractions and exponents read as integers", ["encoding:", "state rules: a request's numbers", "state rules: the payload is the compact JSON"]],
  ["A40", W, "let why = C ? transitionError(C.state, N) : firstStateError(N, config);", "let why = C ? transitionError(C.state, N) : null;", "a first state with any history", ["state rules: the first state introduces", "successor:"]],
  ["A41", W, "const reserve = outstanding(state) * WITHDRAWAL_RESERVE_BYTES + (state.next_product === null ? CLOSE_RESERVE_BYTES : 0);", "const reserve = 0;", "no reserve for the mandatory successors", ["capacity:"]],
  ["A42", W, "export const WITHDRAWAL_RESERVE_BYTES = 256;", "export const WITHDRAWAL_RESERVE_BYTES = 200;", "a reserve smaller than the largest withdrawal", ["capacity: the reserve covers"]],
  ["A43", W, 'if (C.next_product !== null && (added.length > 0 || keysChanged)) return "closed";', "", "a closed product promotes or changes keys", ["transitions: a closed product"]],
  ["A44", W, 'if (s.next_product !== null) reason = "closed";', "", "a closed product still answers eligible", ["transitions: a closed product", "successor: a first state naming"]],
  ["A45", W, 'if (N.highest_promoted_sequence !== predecessor.highest_promoted_sequence) return "predecessor_numbering";', "", "a successor restarts its numbering", ["successor: a first state naming"]],
  ["A46", W, 'if (r.key_id === k.key_id && r.status === "retired" && k.status === "active") return "lineage_key_retired";', "", "a key the lineage retired is active again", ["lineage: a key a predecessor", "successor: a first state naming"]],
  ["A47", W, "if (found.none || found.state.next_product !== next) return", "if (found.none) return", "a successor of a product closed elsewhere, or still open", ["successor:"]],
  ["A48", W, 'if (added.length === 0 && N.withdrawn.length === C.withdrawn.length && !keysChanged && !closing) return "no_change";', "", "commits that change nothing", ["transitions: steps are bounded"]],
  ["A49", W, 'if (N.sequence > C.sequence + STATE_STEP_MAX) return "sequence_step";', "", "unbounded state sequence jumps", ["transitions: steps are bounded"]],
  ["A50", W, 'if (a.sequence > C.highest_promoted_sequence + PROMOTION_STEP_MAX) return "promotion_step";', "", "unbounded release numbering jumps", ["transitions: steps are bounded"]],
  ["A51", W, '} else if (N.highest_promoted_sequence !== C.highest_promoted_sequence) {\n    return "highest_changed";\n  }', "}", "the numbering moves without a promotion", ["transitions: steps are bounded"]],
  ["A52", W, 'if (C.next_product !== null && N.next_product !== C.next_product) return "next_product_changed";', "", "a closed product's pointer moves", ["transitions: a closed product"]],
  ["A53", W, 'if (N.previous_product !== C.previous_product) return "previous_product_changed";', "", "a successor forgets its predecessor", ["successor: a first state naming"]],
  ["A54", W, 'if (predecessor === null && N.highest_promoted_sequence > NUMBERING_START_MAX) return "first_state_numbering";', "", "a first state starts its numbering anywhere", ["state rules: the first state introduces"]],
  ["A55", W, 'if (N.next_product !== null) return "first_state_closed";', "", "a product closed at birth", ["state rules: the first state introduces"]],
  ["A56", W, 'if (N.sequence > STATE_STEP_MAX) return "first_state_sequence";', "", "a first state at any sequence", ["state rules: the first state introduces"]],
  ["A57", W, "const accounted = payloadLength + (15 - String(state.sequence).length);", "const accounted = payloadLength;", "the sequence's growth not accounted", ["capacity: the reserve covers"]],
  ["A58", W, "(state.next_product === null ? CLOSE_RESERVE_BYTES : 0)", "0", "no reserve for closing", ["capacity: the reserve covers"]],
  ["A59", W, "const outstanding = (state) => state.promoted.filter((p) => !state.withdrawn.some((w) => w.manifest_sha256 === p.manifest_sha256)).length;", "const outstanding = (state) => state.promoted.length;", "the reserve counts withdrawn releases", ["capacity: the reserve covers"]],
  ["A60", W, 'const body = await readBody(request, MAX_ENVELOPE_BYTES + 1024);\n    if (body === null) return json(413, { error: "too_large" });\n    if (jsonShapeError(body)) return json(400, { error: "malformed_request" });', 'const body = await readBody(request, MAX_ENVELOPE_BYTES + 1024);\n    if (body === null) return json(413, { error: "too_large" });', "a commit request's numbers and names not checked", ["state rules: a request's numbers", "state rules: duplicate member names"]],
  ["A61", W, 'if (N.highest_promoted_sequence > MAX_INTEGER - NUMBERING_ROOM) return "numbering_exhausted";', "", "a successor without numbering room", ["successor: every product keeps numbering room"]],
  ["A62", W, 'if ((r.key_id === k.key_id) !== (r.public_key === k.public_key)) return "lineage_key_mismatch";', "", "a key id or material re-paired across the lineage", ["lineage: a key a predecessor", "successor: a first state naming"]],
  ["A63", W, 'if (N.promoted.some((p) => digests.has(p.manifest_sha256))) return "lineage_digest_repeated";', "", "a digest promoted upstream promoted again", ["lineage: a digest promoted anywhere"]],
  ["A64", W, "why = C ? (lineage.error || lineageError(N, lineage.list)) : successorStartError(N, lineage);", "why = C ? null : successorStartError(N, lineage);", "a successor's later promotions and keys escape the lineage", ["lineage:"]],
  ["A65", W, 'if (!targetConfig || (targetConfig.predecessor ?? null) !== product) return "successor_not_bound";', "", "closing in favour of a product not bound to this one", ["closing: only in favour"]],
  ["A66", W, 'if (!lookup.none) return "successor_already_started";', "", "closing in favour of a product that already started", ["closing: only in favour"]],
  ["A67", W, 'if (ancestorCount + 1 > LINEAGE_MAX) return "lineage_too_deep";', "", "a closing that strands a successor past the lineage limit", ["lineage: a product with the most ancestors"]],
  ["A68", W, 'if (N.previous_product !== predecessor) return "first_state_predecessor";', "", "a first state names another predecessor, or none", ["successor: a predecessor closed in favour"]],
  ["A69", W, 'if (r.status === 404 && body && body.error === "no_state") return { none: true };', "if (r.status !== 200) return { none: true };", "a failed lookup taken as a product that has not started", ["closing: a target whose lookup fails"]],
  ["A70", W, "const needLineage = N.previous_product !== null && (C === null || closing || addsPromotionOrKey(C.state, N));", "const needLineage = N.previous_product !== null;", "a withdrawal waits on other products", ["lineage: a withdrawal reads nothing"]],
  ["A71", W, "const closing = C !== null && C.state.next_product === null && N.next_product !== null;", "const closing = C !== null && N.next_product !== null;", "a closed product's withdrawal waits on its successor", ["lineage: a withdrawal reads nothing"]],
  ["X1", W, 'export const FORMAT = "ada-release-envelope-v1";', "export const FORMAT = ;", "control: syntax error", "control"],
  ["X2", W, "export function strictBase64(text) {", "function strictBase64(text) {", "control: missing export", "control"],
];

// Parses node's TAP output: top-level results, the error class of each failure, totals.
function parseTap(text) {
  const lines = text.split("\n");
  const results = [];
  for (let i = 0; i < lines.length; i++) {
    const m = /^(ok|not ok) \d+ - (.*)$/.exec(lines[i]);
    if (!m) continue;
    const entry = { ok: m[1] === "ok", name: m[2], errorName: null, failureType: null };
    for (let j = i + 1; j < lines.length && lines[j] !== "  ..."; j++) {
      const n = /^  name: '([A-Za-z]+)'$/.exec(lines[j]);
      if (n) entry.errorName = n[1];
      const f = /^  failureType: '([A-Za-z]+)'$/.exec(lines[j]);
      if (f) entry.failureType = f[1];
    }
    results.push(entry);
  }
  const total = (key) => {
    const m = new RegExp("^# " + key + " (\\d+)$", "m").exec(text);
    return m ? Number(m[1]) : null;
  };
  return { results, tests: total("tests"), cancelled: total("cancelled"), fail: total("fail") };
}

function runTests(dir) {
  const r = spawnSync(process.execPath, ["--test", "--test-reporter=tap", "test/"], { cwd: dir, encoding: "utf8", timeout: 120_000 });
  return { code: r.status, timedOut: r.error?.code === "ETIMEDOUT", tap: parseTap(r.stdout || "") };
}

// "caught", "escaped" or "inconclusive", with a reason.
function classify(run, baseline, expect) {
  const { tap } = run;
  if (run.timedOut) return ["inconclusive", "the run timed out"];
  const names = tap.results.map((r) => r.name);
  if (tap.tests !== baseline.length || names.length !== baseline.length || names.some((n, i) => n !== baseline[i])) {
    return ["inconclusive", `ran ${tap.tests} tests, not the ${baseline.length} of the unbroken suite`];
  }
  if (tap.cancelled !== 0) return ["inconclusive", `${tap.cancelled} cancelled`];
  const failed = tap.results.filter((r) => !r.ok);
  if (failed.length === 0) return run.code === 0 ? ["escaped", "all tests pass"] : ["inconclusive", `exit ${run.code} with no failing test`];
  const asserted = failed.filter((r) => r.errorName === "AssertionError" && r.failureType === "testCodeFailure" &&
    (!Array.isArray(expect) || expect.some((prefix) => r.name.startsWith(prefix))));
  if (asserted.length === 0) {
    return ["inconclusive", "failures are not assertions: " + failed.map((r) => `${r.errorName}/${r.failureType}`).join(", ")];
  }
  const other = failed.length - asserted.length;
  return ["caught", `${asserted.length} assertion failure(s)` + (other ? `, ${other} other` : "")];
}

function scratchCopy() {
  const dir = mkdtempSync(join(tmpdir(), "briglia-authority-breaks-"));
  for (const part of ["src", "test", "package.json"]) cpSync(join(ROOT, part), join(dir, part), { recursive: true });
  symlinkSync(join(ROOT, "node_modules"), join(dir, "node_modules"));
  return dir;
}

if (process.argv[2] === "--check-anchors") {
  let bad = 0;
  for (const [id, file, find, replace] of BREAKS) {
    const text = readFileSync(join(ROOT, file), "utf8");
    const n = text.split(find).length - 1;
    if (n !== 1 || find === replace) {
      console.log(`${id}: anchor occurs ${n} times`);
      bad++;
    }
  }
  console.log(`${BREAKS.length - bad} of ${BREAKS.length} anchors occur exactly once`);
  process.exit(bad ? 1 : 0);
}

const only = process.argv.slice(2);
const selected = only.length ? BREAKS.filter(([id]) => only.includes(id)) : BREAKS;
const unknown = only.filter((id) => !BREAKS.some(([b]) => b === id));
if (unknown.length) {
  console.error("unknown selection:", unknown.join(" "));
  process.exit(2);
}
if (selected.length === 0) {
  console.error("empty selection");
  process.exit(2);
}

const base = scratchCopy();
const unbroken = runTests(base);
rmSync(base, { recursive: true, force: true });
const baseline = unbroken.tap.results.map((r) => r.name);
if (unbroken.code !== 0 || unbroken.tap.results.some((r) => !r.ok) || baseline.length === 0 || unbroken.tap.tests !== baseline.length) {
  console.error("unbroken suite does not pass cleanly; nothing to compare against");
  process.exit(2);
}
console.log(`unbroken: ${baseline.length} tests pass`);

let caught = 0;
let bugs = 0;
const problems = [];
for (const [id, file, find, replace, what, expect] of selected) {
  const kind = expect === "control" ? "control" : "bug";
  const dir = scratchCopy();
  const path = join(dir, file);
  const text = readFileSync(path, "utf8");
  const occurrences = text.split(find).length - 1;
  if (occurrences !== 1) {
    console.error(`${id}: anchor occurs ${occurrences} times`);
    rmSync(dir, { recursive: true, force: true });
    process.exit(2);
  }
  const broken = text.replace(find, () => replace);
  if (broken === text) {
    console.error(`${id}: broken text is identical`);
    process.exit(2);
  }
  writeFileSync(path, broken);
  const [verdict, reason] = classify(runTests(dir), baseline, expect);
  rmSync(dir, { recursive: true, force: true });
  if (kind === "control") {
    const ok = verdict === "inconclusive";
    console.log(`${id}: ${ok ? "inconclusive as required" : "CONTROL FAILED, " + verdict} (${reason}) — ${what}`);
    if (!ok) problems.push(id);
    continue;
  }
  bugs++;
  if (verdict === "caught") caught++;
  else problems.push(id);
  console.log(`${id}: ${verdict === "caught" ? "caught" : verdict.toUpperCase()} (${reason}) — ${what}`);
}
console.log(`${caught} of ${bugs} planted bugs caught by assertions; controls ${problems.some((p) => p.startsWith("X")) ? "FAILED" : "ok"}`);
process.exit(problems.length ? 1 : 0);

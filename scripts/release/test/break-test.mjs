// Planted bugs for the release tools (Beta B, B8), written by the reviewer after acceptance, independently of the
// build. Each bug is applied alone to a scratch copy of the repository, the release tests are run, and the bug counts
// as caught only when at least one of the named tests fails on an AssertionError while every test of the unbroken
// suite still ran (same names, none cancelled, no timeout). Anything else is INCONCLUSIVE and fails the run like an
// escape. The control must come out inconclusive. Nothing here touches an account: the tests run print-only, with
// stand-ins and loopback servers. Modelled on authority/tools/break-test.mjs.
//
//   node scripts/release/test/break-test.mjs                 all bugs and the control
//   node scripts/release/test/break-test.mjs R2 R5           only these
//   node scripts/release/test/break-test.mjs --check-anchors every anchor occurs exactly once
import { cpSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync, symlinkSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, basename } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const ROOT = fileURLToPath(new URL("../../..", import.meta.url));
const P = "scripts/release/promote.mjs";
const PR = "scripts/release/protections.mjs";
const W = "scripts/release/check_workflows.mjs";
const A = "scripts/release/authority.mjs";
const D = "authority/tools/deploy.mjs";
const C = "scripts/release/config.mjs";
const V = "scripts/release/verify.mjs";

// [id, file, anchor (exactly once), replacement, what it breaks, the test(s) whose assertion must catch it | "control"]
export const BREAKS = [
  ["R1", P, 'console.log("Would verify private main, signed promotion, history and CI, then git"',
    'console.log("Verify private main, signed promotion, history and CI, then git"',
    "the promotion's default no longer only prints", ["testThePromotionPushesOnlyMainAndTheTagAndOnlyWithPush"]],
  ["R2", P, '  assert(!forbidden.some(pattern => pattern.test(text)), "forbidden content in history at " + id);',
    "  void text, id;", "forbidden content let through the published history",
    ["promotion refuses forbidden messages and deleted blobs even with a clean tip"]],
  ["R3", PR, '    assert.equal(env.can_admins_bypass, false, name + " admin bypass");\n', "",
    "an environment with admin bypass accepted", ["testTheProtectionsCheckFailsOnAnyMissingReviewerBypassOrTagRule"]],
  ["R4", W, '  assert(!/secrets/i.test(JSON.stringify(copy)), "secret outside the permitted environment step");\n', "",
    "a secret outside its environment accepted", ["testNoSecretIsReachableOutsideItsEnvironment"]],
  ["R5", A, 'if (res.status === 409 && ["expected_sequence_mismatch", "same_sequence_different_contents"].includes(result.error)) continue;',
    "if (false) continue;", "a lost compare-and-swap not read, rebuilt and signed again",
    ["testALostCompareAndSwapIsReadBuiltAndSignedAgain"]],
  ["R6", D, 'console.log("Would verify reviewed revision, deploy shared Worker and SQLite Durable Object, then check routes and answer proof for",',
    'console.log((process.env.ANSWER_KEY || "") + "Would verify reviewed revision, deploy shared Worker and SQLite Durable Object, then check routes and answer proof for",',
    "the deploy tool printing a key", ["testDeployPrintsOnlyWithoutTheFlagAndNeverPrintsAKey"]],
  ["R7", C, '  assert.equal(env.PRODUCT || production, product, "product differs from reviewed stamp");\n', "",
    "staging and production mixed", ["testStagingAndProductionNeverMix"]],
  ["R8", V, '      check("CDHash", path => equal(cdhash(tool, path), hash));\n', "",
    "a candidate whose CDHash is not compared", ["testTheCandidateVerifierFailsEveryForgedCopyControl"]],
  ["X1", C, 'export const production = "briglia-mac", staging = "briglia-mac-staging";', "export const production = ",
    "a syntax break (control: must be inconclusive)", "control"],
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

function testFiles(dir) {
  const folder = join(dir, "scripts/release/test");
  return readdirSync(folder).filter((f) => f.endsWith(".test.mjs")).sort().map((f) => join("scripts/release/test", f));
}

function runTests(dir) {
  const r = spawnSync(process.execPath, ["--test", "--test-reporter=tap", ...testFiles(dir)],
    { cwd: dir, encoding: "utf8", timeout: 300_000, env: { PATH: process.env.PATH, HOME: process.env.HOME } });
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
    return ["inconclusive", "failures are not the named assertions: " + failed.map((r) => `${r.name} ${r.errorName}/${r.failureType}`).join(", ")];
  }
  const other = failed.length - asserted.length;
  return ["caught", `${asserted.length} assertion failure(s)` + (other ? `, ${other} other` : "")];
}

// The repository's sources without build products, dependencies or git data; the authority's dependencies are linked.
function scratchCopy() {
  const dir = mkdtempSync(join(tmpdir(), "briglia-release-breaks-"));
  const skip = new Set([".git", ".build", ".build-tester", "node_modules", ".swiftpm", "DerivedData"]);
  cpSync(ROOT, dir, { recursive: true, filter: (src) => !skip.has(basename(src)) });
  const modules = join(ROOT, "authority/node_modules");
  if (existsSync(modules)) symlinkSync(modules, join(dir, "authority/node_modules"));
  return dir;
}

if (process.argv[2] === "--check-anchors") {
  let bad = 0;
  for (const [id, file, find, replace] of BREAKS) {
    const n = readFileSync(join(ROOT, file), "utf8").split(find).length - 1;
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
if (unknown.length || selected.length === 0) {
  console.error(unknown.length ? "unknown selection: " + unknown.join(" ") : "empty selection");
  process.exit(2);
}

const base = scratchCopy();
const unbroken = runTests(base);
rmSync(base, { recursive: true, force: true });
const baseline = unbroken.tap.results.map((r) => r.name);
if (unbroken.code !== 0 || unbroken.tap.results.some((r) => !r.ok) || baseline.length === 0 || unbroken.tap.tests !== baseline.length) {
  console.error("unbroken suite does not pass cleanly in the scratch copy; nothing to compare against");
  for (const r of unbroken.tap.results.filter((x) => !x.ok)) console.error("  failing: " + r.name);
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
  if (text.split(find).length - 1 !== 1) {
    console.error(`${id}: anchor does not occur exactly once`);
    rmSync(dir, { recursive: true, force: true });
    process.exit(2);
  }
  writeFileSync(path, text.replace(find, () => replace));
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

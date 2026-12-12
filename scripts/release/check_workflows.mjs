import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { nodeVersion, read } from "./config.mjs";

// A deliberately small YAML subset: block mappings down to jobs, then
// JSON flow values and a block sequence of JSON steps. Refuse aliases,
// duplicate keys, alternate indentation and unknown constructs.
export function parse(text) {
  const root = {};
  let job;
  function value(raw) {
    const result = JSON.parse(raw);
    assert.equal(JSON.stringify(result), raw);
    return result;
  }
  for (const line of text.split("\n").filter(Boolean)) {
    if (line.startsWith("      - ")) {
      assert(Array.isArray(job?.steps));
      job.steps.push(value(line.slice(8)));
      continue;
    }
    const parts = line.match(/^( {0}| {2}| {4})([a-z][a-z0-9-]*):(?: (.+))?$/);
    assert(parts, "unsupported workflow syntax");
    const [, indent, key, raw] = parts;
    const target = indent.length === 0 ? root : indent.length === 2 ? root.jobs : job;
    assert(target && !Object.hasOwn(target, key));
    if (indent.length === 2) {
      assert(!raw);
      job = target[key] = {};
    } else if (raw) target[key] = value(raw);
    else if (target === root && key === "jobs") root.jobs = {};
    else {
      assert(target === job && key === "steps");
      job.steps = [];
    }
  }
  return root;
}

const version = "${{ needs.authorize.outputs.version }}";
const graph = {
  ci: { ci: [], "check-releases": [] },
  release: {
    authorize: [], build: ["authorize"],
    "tap-1": ["authorize", "build"], "verify-candidate": ["tap-1"],
    "publish-candidate": ["verify-candidate"], "verify-public": ["publish-candidate"],
    "verify-staging": ["publish-candidate"],
    "tap-2": ["authorize", "verify-public", "verify-staging"],
  },
  withdraw: { withdraw: [] },
};
const environments = { "tap-1": "tap-1-apple-signing", "publish-candidate": "mac-publish",
  "tap-2": "tap-2-publish-release", withdraw: "tap-2-publish-release" };
const names = {
  "tap-1": `Tap 1 of 2 — Apple signing for Briglia for Mac ${version}. Nothing is published yet.`,
  "tap-2": "${{ startsWith(github.ref, 'refs/tags/staging-v') && format('Tap 2 of 2 — Sign staging metadata for {0} and keep the draft unpublished.', needs.authorize.outputs.version) || format('Tap 2 of 2 — Publish Briglia for Mac {0} to users (its files passed the public check).', needs.authorize.outputs.version) }}",
  withdraw: "Withdraw Briglia for Mac ${{ inputs.version }} (1 tap)",
};
const apple = ["P12_BASE64", "P12_PASSWORD", "ASC_PRIVATE_KEY", "ASC_KEY_ID", "ASC_ISSUER_ID"];
const token = "${{ github.token }}";
const stagingRef = "startsWith(github.ref, 'refs/tags/staging-v')";
const productionRef = "startsWith(github.ref, 'refs/tags/v')";
const publicRepo = "github.repository == 'permaevidence/briglia-mac'";
const conditions = {
  ci: "vars.CI_AUTORUN == 'true' || github.event_name == 'workflow_dispatch'",
  "check-releases": publicRepo, authorize: publicRepo, withdraw: publicRepo + " && " + productionRef,
  "verify-public": productionRef, "verify-staging": stagingRef,
  "tap-2": "!cancelled() && needs.authorize.result == 'success' && " +
    `((${productionRef} && needs.verify-public.result == 'success' && needs.verify-staging.result == 'skipped') || ` +
    `(${stagingRef} && needs.verify-staging.result == 'success' && needs.verify-public.result == 'skipped'))`,
};
const concurrency = {
  ci: { group: "ci-${{ github.ref }}", "cancel-in-progress": "${{ github.event_name == 'push' }}" },
  release: { group: "briglia-mac-release", "cancel-in-progress": false },
};
const scan = "node scripts/release/check_releases.mjs --check";
const scanStep = { run: scan, env: { GH_TOKEN: token } };
const input = { required: true, type: "string" };
const triggers = { ci: { push: { branches: ["main"] }, pull_request: {}, workflow_dispatch: {} },
  release: { push: { tags: ["v*", "staging-v*"] } },
  withdraw: { workflow_dispatch: { inputs: { version: input, reason: input } } } };
const commands = { authorize: "authorize", "tap-1": "sign", "verify-candidate": "verify",
  "publish-candidate": "candidate", "verify-public": "public", "verify-staging": "public",
  "tap-2": "publish", withdraw: "withdraw" };

const checkout = "actions/checkout@11d5960a326750d5838078e36cf38b85af677262";
const setupNode = "actions/setup-node@49933ea5288caeca8642d1e84afbd3f7d6820020";
const uploadArtifact = "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02";
const reviewedActions = new Set([checkout, setupNode, uploadArtifact,
  "actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093"]);
const protections = "permaevidence/briglia-mac/scripts/release@main";

export function check(name, workflow) {
  const copy = structuredClone(workflow);
  assert.deepEqual(copy.on, triggers[name]);
  assert.deepEqual(copy.permissions, { contents: "read" });
  assert.deepEqual(copy.concurrency, concurrency[name]);
  assert.equal(copy.env, undefined);
  assert.equal(copy.defaults, undefined);
  assert.deepEqual(Object.keys(copy.jobs).sort(), Object.keys(graph[name]).sort());
  for (const [id, job] of Object.entries(copy.jobs)) {
    assert.deepEqual([].concat(job.needs ?? []), graph[name][id]);
    assert.equal(job.environment, environments[id]);
    assert.equal(job.name, names[id]);
    assert.equal(job["runs-on"], "macos-15");
    assert.equal(job["continue-on-error"], undefined);
    assert.equal(job.strategy, undefined);
    assert.equal(job.defaults, undefined);
    assert.equal(job.env, undefined);
    assert.equal(job.uses, undefined);
    assert.equal(job.if, conditions[id]);
    const write = ["tap-2", "publish-candidate", "verify-staging", "withdraw"].includes(id);
    assert.deepEqual(job.permissions, { contents: write ? "write" : "read" });
    const uploads = job.steps.filter(s => s.uses === uploadArtifact);
    const artifact = { build: "unsigned", "tap-1": "candidate" }[id];
    assert.deepEqual(uploads.map(s => s.with.name), artifact ? [artifact] : []);
    for (const upload of uploads) {
      assert.equal(upload.with["retention-days"], "${{ startsWith(github.ref, 'refs/tags/staging-v') && 1 || 0 }}");
    }
    if (id === "authorize" || id === "withdraw") {
      assert.deepEqual(job.steps[0], { uses: protections,
        env: { GH_TOKEN: token, MATTEO: "${{ vars.MATTEO }}", PROMOTER: "${{ vars.PROMOTER }}" } });
    }
    const command = commands[id] ? `node scripts/release/step.mjs ${commands[id]} --execute` :
      "scripts/release/build.sh --" + (id === "ci" ? "ci" : "release");
    const runs = job.steps.filter(s => Object.hasOwn(s, "run"));
    if (write || id === "authorize" || id === "check-releases") assert.deepEqual(runs.shift(), scanStep);
    if (id === "tap-2") {
      assert.deepEqual(runs.pop(), { ...scanStep, if: "!cancelled()" });
      // Exactly two disjoint paths. Only the production ref may publish or set latest.
      assert.deepEqual(runs.map(s => [s.if, s.run]), [
        [stagingRef, "node scripts/release/step.mjs stage --execute"], [productionRef, command],
      ], "unsafe staging publication path");
      for (const s of runs) {
        assert.deepEqual(s.env, { GH_TOKEN: token,
          RECORD: s.if === stagingRef ? "${{ needs.verify-staging.outputs.record }}" : "${{ needs.verify-public.outputs.record }}",
          RELEASE_KEY: s.if === stagingRef ? "${{ secrets.STAGING_RELEASE_KEY }}" : "${{ secrets.PRODUCTION_RELEASE_KEY }}" });
        delete s.env.RELEASE_KEY;
      }
    } else {
      assert.deepEqual(runs.map(s => s.run), id === "check-releases" ? [] : [command]);
      const env = runs[0]?.env;
      if (id === "verify-public" || id === "verify-staging") {
        assert.deepEqual(job.outputs, { record: "${{ steps.step.outputs.record }}" });
        assert.equal(runs[0].id, "step");
        assert.deepEqual(env, { RECORD: "${{ needs.publish-candidate.outputs.record }}",
          ...(id === "verify-staging" ? { GH_TOKEN: token } : {}) });
      }
      for (const secret of id === "tap-1" ? apple : id === "withdraw" ? ["RELEASE_KEY"] : []) {
        assert.equal(env[secret], secret === "RELEASE_KEY" ? "${{ secrets.PRODUCTION_RELEASE_KEY }}" : "${{ secrets." + secret + " }}");
        delete env[secret];
      }
    }
    let nodeReady = false;
    for (const s of job.steps) {
      if (id !== "tap-2" || !s.run) assert.equal(s.if, undefined);
      assert.equal(s["continue-on-error"], undefined);
      assert.equal(s.shell, undefined);
      if (Object.hasOwn(s, "uses")) {
        assert(reviewedActions.has(s.uses) || s.uses === protections, "unreviewed workflow action");
      }
      if (s.run) assert(nodeReady, "set up the pinned Node before running commands");
      if (s.uses === checkout) assert.equal(s.with["persist-credentials"], false);
      if (s.uses === setupNode) {
        assert.equal(s.with?.["node-version"], nodeVersion, "expected Node " + nodeVersion);
        nodeReady = true;
      }
    }
  }
  assert(!/secrets/i.test(JSON.stringify(copy)), "secret outside the permitted environment step");
}

export const source = name => read("../../.github/workflows/" + name + ".yml");

// Only the tip has to implement today's graph. For older workflows, prove
// staging is excluded or confined to the draft path.
function canRunOnStaging(on) {
  if (typeof on === "string" || Array.isArray(on)) {
    return [on].flat().some(event => event === "push" || event === "workflow_dispatch");
  }
  if (Object.hasOwn(on, "workflow_dispatch")) return true;
  if (!Object.hasOwn(on, "push")) return false;
  const push = on.push ?? {};
  if (push["tags-ignore"]?.includes("staging-v*")) return false;
  if (!push.tags) return !push.branches && !push["branches-ignore"];
  // A wildcard can consume the rest of the prefix. Only exclude a pattern
  // when its literal beginning already conflicts with every staging tag.
  return push.tags.some(pattern => {
    if (pattern.startsWith("!")) return false;
    const literal = pattern.match(/^[a-zA-Z0-9._-]*/)[0];
    return "staging-v".startsWith(literal) || literal.startsWith("staging-v");
  });
}

function checkStagingPath(name, { on, jobs }) {
  if (!canRunOnStaging(on)) return;
  let stages = 0;
  const productionOnly = condition => condition === productionRef || condition === conditions.withdraw;
  for (const job of Object.values(jobs)) {
    if (productionOnly(job.if)) continue;
    assert.notEqual(name, "withdraw", "withdrawal on staging");
    for (const step of job.steps) {
      if (productionOnly(step.if)) continue;
      if (step.uses) {
        assert(!/publish|latest|gh-release|release-action/i.test(step.uses), "historical publication action");
      }
      if (!step.run) continue;
      if (step.run === "node scripts/release/step.mjs stage --execute") {
        assert.equal(step.if, stagingRef);
        assert.equal(step.env.RELEASE_KEY, "${{ secrets.STAGING_RELEASE_KEY }}");
        stages++;
      } else {
        assert(!/publish|latest|gh\s+release\s+(create|edit)/i.test(step.run), "historical publication on staging");
      }
    }
  }
  if (name === "release") assert.equal(stages, 1, "missing staging path");
}

export function checkHistoryWorkflow(path, text, tip, id) {
  const name = path.split("/").pop().split(".")[0];
  try {
    const workflow = parse(text);
    if (tip) check(name, workflow);
    else checkStagingPath(name, workflow);
  }
  catch { assert.fail("unsafe workflow in history at " + id); }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  for (const name of Object.keys(graph)) check(name, parse(source(name)));
}

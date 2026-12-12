import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { read } from "./config.mjs";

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
  ci: { ci: [] },
  release: {
    authorize: [], build: ["authorize"],
    "tap-1": ["authorize", "build"], "verify-candidate": ["tap-1"],
    "publish-candidate": ["verify-candidate"], "verify-public": ["publish-candidate"],
    "tap-2": ["authorize", "verify-public"],
  },
  withdraw: { withdraw: [] },
};
const environments = { "tap-1": "tap-1-apple-signing", "publish-candidate": "mac-publish",
  "tap-2": "tap-2-publish-release", withdraw: "tap-2-publish-release" };
const names = {
  "tap-1": `Tap 1 of 2 — Apple signing for Briglia for Mac ${version}. Nothing is published yet.`,
  "tap-2": `Tap 2 of 2 — Publish Briglia for Mac ${version} to users (its files passed the public check).`,
  withdraw: "Withdraw Briglia for Mac ${{ inputs.version }} (1 tap)",
};
const apple = ["P12_BASE64", "P12_PASSWORD", "ASC_PRIVATE_KEY", "ASC_KEY_ID", "ASC_ISSUER_ID"];
const key = "${{ secrets[env.PRODUCT == 'briglia-mac-staging' && 'STAGING_RELEASE_KEY' || 'PRODUCTION_RELEASE_KEY'] }}";
const input = { required: true, type: "string" };
const triggers = { ci: { push: {}, pull_request: {} }, release: { push: { tags: ["v*"] } },
  withdraw: { workflow_dispatch: { inputs: { version: input, reason: input } } } };
const commands = { authorize: "authorize", "tap-1": "sign", "verify-candidate": "verify",
  "publish-candidate": "candidate", "verify-public": "public", "tap-2": "publish", withdraw: "withdraw" };

export function check(name, workflow) {
  const copy = structuredClone(workflow);
  assert.deepEqual(copy.on, triggers[name]);
  assert.deepEqual(copy.permissions, { contents: "read" });
  assert.deepEqual(copy.concurrency, name === "release" ? { group: "briglia-mac-release", "cancel-in-progress": false } : undefined);
  assert.deepEqual(copy.env, name === "ci" ? undefined : { PRODUCT: "${{ vars.MAC_PRODUCT }}" });
  assert.deepEqual(Object.keys(copy.jobs).sort(), Object.keys(graph[name]).sort());
  for (const [id, job] of Object.entries(copy.jobs)) {
    assert.deepEqual([].concat(job.needs ?? []), graph[name][id]);
    assert.equal(job.environment, environments[id]);
    assert.equal(job.name, names[id]);
    assert.equal(job["runs-on"], "macos-15");
    assert.equal(job["continue-on-error"], undefined);
    assert.equal(job.strategy, undefined);
    assert.equal(job.uses, undefined);
    assert.equal(job.if, id === "ci" ? "github.repository == 'permaevidence/briglia-mac-private'" :
      id === "authorize" ? "github.repository == 'permaevidence/briglia-mac'" :
      id === "withdraw" ? "github.repository == 'permaevidence/briglia-mac' && startsWith(github.ref, 'refs/tags/v')" : undefined);
    assert.deepEqual(job.permissions, { contents: ["tap-2", "publish-candidate", "withdraw"].includes(id) ? "write" : "read" });
    if (id === "authorize" || id === "withdraw") {
      assert.equal(job.steps[0].uses, "permaevidence/briglia-mac/scripts/release@main");
    }
    const command = commands[id] ? `node scripts/release/step.mjs ${commands[id]} --execute` :
      "scripts/release/build.sh --" + (id === "ci" ? "ci" : "release");
    const runs = job.steps.filter(s => s.run);
    assert.deepEqual(runs.map(s => s.run), [command]);
    const env = runs[0].env;
    const allowed = id === "tap-1" ? apple : ["tap-2", "withdraw"].includes(id) ? ["RELEASE_KEY"] : [];
    for (const secret of allowed) {
      assert.equal(env[secret], secret === "RELEASE_KEY" ? key : "${{ secrets." + secret + " }}");
      delete env[secret];
    }
    for (const s of job.steps) {
      assert.equal(s.if, undefined);
      assert.equal(s["continue-on-error"], undefined);
      assert.equal(s.shell, undefined);
      if (s.uses === "actions/checkout@v4") assert.equal(s.with["persist-credentials"], false);
      else if (s.uses) assert(["actions/setup-node@v4", "actions/upload-artifact@v4", "actions/download-artifact@v4",
        "permaevidence/briglia-mac/scripts/release@main"].includes(s.uses));
    }
  }
  assert(!/secrets/i.test(JSON.stringify(copy)), "secret outside the permitted environment step");
}

export const source = name => read("../../.github/workflows/" + name + ".yml");
if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  for (const name of Object.keys(graph)) check(name, parse(source(name)));
}

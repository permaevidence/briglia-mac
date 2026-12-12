import assert from "node:assert/strict";
import { test } from "node:test";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { cleanup } from "../cleanup.mjs";
import { checkReleases } from "../check_releases.mjs";
import { loopback } from "./helpers.mjs";

const tag = "staging-v1.2.3";
const draft = { id: 17, target_commitish: "a".repeat(40), tag_name: tag, draft: true, name: "STAGING TEST BUILD — not for use",
  assets: [{ name: "Briglia-Staging-1.2.3.zip" }] };
const live = { tag_name: "v1.2.3", draft: false, name: "Briglia", assets: [{ name: "Briglia-1.2.3.dmg" }] };

// Put the suspect release after a full page of valid releases.
async function scanner(t) {
  let last;
  const api = await loopback(t, (path, params, req) => {
    assert.equal(req.method, "GET");
    assert.equal(path, "/releases");
    assert.equal(params.get("per_page"), "100");
    if (params.get("page") === "1") return Array(100).fill(live);
    assert.equal(params.get("page"), "2");
    return [last];
  });
  return release => {
    last = release;
    return checkReleases(api);
  };
}

test("testThePublishedStagingReleaseIsRefused", async t => {
  const scan = await scanner(t);
  await scan(live);
  await scan(draft);
  await assert.rejects(scan({ ...live, tag_name: "staging-other" }), /published staging tag/);
  await assert.rejects(scan({ ...draft, draft: false }), /published staging tag/);
  await assert.rejects(scan({ ...live, tag_name: "other", name: "a sTaGiNg copy" }), /published release carries/);
  await assert.rejects(scan({ ...live, tag_name: "other", name: null, assets: [{ name: "a.STAGING.zip" }] }),
    /published release carries/);
});

test("testAReleaseCarryingStagingNamesIsRefused", async t => {
  const scan = await scanner(t);
  for (const tag_name of ["v1.2.3", "meta-v1.2.3"]) {
    for (const draft of [true, false]) {
      const release = { ...live, tag_name, draft };
      await scan(release);
      await assert.rejects(scan({ ...release, name: "STAGING TEST BUILD" }), /carries staging names/);
      await assert.rejects(scan({ ...release, name: "preStaging" }), /carries staging names/);
      await assert.rejects(scan({ ...release, assets: [...live.assets, { name: "x-stAGing.zip" }] }), /carries staging names/);
    }
  }
});

test("testAStagingDraftWithTheWrongTitleOrAssetIsRefused", async t => {
  const scan = await scanner(t);
  await scan(draft);
  await assert.rejects(scan({ ...draft, name: "STAGING TEST BUILD" }), /wrong staging title/);
  await assert.rejects(scan({ ...draft, name: null }), /wrong staging title/);
  for (const name of ["Briglia-1.2.3.zip", "briglia-staging-x", "x-Briglia-Staging-a", "state.sig.json"]) {
    await assert.rejects(scan({ ...draft, assets: [...draft.assets, { name }] }), /wrong staging asset/);
  }
});

test("testStagingCleanupDeletesOnlyAStagingDraftAndItsTag", async t => {
  const script = fileURLToPath(new URL("../step.mjs", import.meta.url));
  const output = execFileSync(process.execPath, [script, "staging-cleanup", "1.2.3"], {
    encoding: "utf8", env: { PATH: process.env.PATH },
  });
  assert.match(output, /^Would .*staging-v1\.2\.3/);
  const logs = [], deletes = [], reads = [];
  let found, detail, keepDraft, keepTag;
  const run = { id: 25, event: "push", head_sha: draft.target_commitish, head_branch: tag, status: "completed" };
  const unrelated = [{ ...run, id: 26, head_branch: "v1.2.3" }, { ...run, id: 27, head_sha: "b".repeat(40) },
    { ...run, id: 28, event: "workflow_dispatch" }];
  let matches = [], keepArtifacts = false;
  let artifacts = ["unsigned", "candidate", "other"].map((name, i) => ({ id: 91 + i, name, workflow_run: { id: 25 } }));
  const api = await loopback(t, (path, params, req) => {
    const missing = { statusCode: 404 };
    if (req.method === "DELETE") {
      deletes.push(path);
      if (!keepArtifacts) artifacts = artifacts.filter(file => path !== "/actions/artifacts/" + file.id);
      if (path === "/releases/17" && !keepDraft) found = detail = undefined;
      return { statusCode: 204 };
    }
    reads.push(path);
    if (path === "/actions/workflows/release.yml/runs") {
      assert.equal(params.get("head_sha"), draft.target_commitish);
      assert.equal(params.get("event"), "push");
      const workflow_runs = [...unrelated, ...matches];
      return { total_count: workflow_runs.length, workflow_runs };
    }
    if (path === "/actions/runs/25/artifacts") {
      const page = Number(params.get("page"));
      return { total_count: artifacts.length, artifacts: artifacts.slice(page - 1, page) };
    }
    if (path === "/releases/tags/" + tag) return found && found.tag_name !== tag ? found : missing;
    if (path === "/releases") return found ? [found] : [];
    if (path === "/releases/17") return detail ?? missing;
    if (path === "/git/ref/tags/" + tag) return keepTag ? { ref: tag } : missing;
    assert.fail("unexpected route");
  });
  const remove = (version = "1.2.3", flag = "--delete") => cleanup(version, flag, () => api, line => logs.push(line));
  for (const version of ["v1.2.3", tag, "1.2.3/other", "1.2.3?x", "1.2", ""]) await assert.rejects(remove(version));
  await assert.rejects(remove("1.2.3", "--execute"));
  assert.deepEqual(reads, []);
  await assert.rejects(remove(), /exact staging draft/);
  for (const bad of [{ ...draft, draft: false }, { ...draft, tag_name: "v1.2.3" }, { ...draft, tag_name: "staging-v1.2.4" }]) {
    found = detail = bad;
    await assert.rejects(remove(), /exact staging draft/);
    found = draft;
    await assert.rejects(remove(), /draft changed/);
  }
  found = detail = draft;
  await assert.rejects(remove(), /exactly one staging release run/);
  matches = [run, { ...run, id: 29 }];
  await assert.rejects(remove(), /exactly one staging release run/);
  matches = [{ ...run, status: "in_progress" }];
  await assert.rejects(remove(), /still active/);
  assert.deepEqual(deletes, []);
  matches = [run];
  keepArtifacts = true;
  await assert.rejects(remove(), /artifacts still exist/);
  const artifactPaths = [91, 92, 93].map(id => "/actions/artifacts/" + id);
  assert.deepEqual(deletes, artifactPaths);
  keepArtifacts = false;
  deletes.length = logs.length = 0;
  reads.length = 0;
  await remove();
  assert.deepEqual(deletes, [...artifactPaths, "/releases/17", "/git/refs/tags/" + tag]);
  assert.deepEqual(logs, ["Deleted artifact 91 (unsigned) from staging run 25",
    "Deleted artifact 92 (candidate) from staging run 25", "Deleted artifact 93 (other) from staging run 25",
    "Deleted draft release 17 for " + tag, "Deleted tag " + tag]);
  assert.equal(reads.filter(r => r === "/actions/runs/25/artifacts").length, 4);
  assert.equal(reads.filter(r => r === "/releases/17").length, 3);
  assert.equal(reads.at(-1), "/git/ref/tags/" + tag);
  found = detail = draft;
  keepDraft = true;
  await assert.rejects(remove(), /draft still exists/);
  assert.equal(deletes.at(-1), "/releases/17");
  keepDraft = false;
  keepTag = true;
  await assert.rejects(remove(), /tag still exists/);
});

import assert from "node:assert/strict";
import { releaseTag, staging } from "./config.mjs";
import { github } from "./github.mjs";

async function listAll(api, path, key) {
  const entries = [];
  for (let page = 1; ; page++) {
    const result = await api.call(path + (path.includes("?") ? "&" : "?") + "per_page=100&page=" + page);
    assert(Array.isArray(result[key]));
    entries.push(...result[key]);
    if (entries.length === result.total_count) return entries;
    assert(result[key].length && entries.length < result.total_count, "incomplete Actions listing");
  }
}

async function removeArtifacts(api, tag, commit, log) {
  assert.match(commit, /^[a-f0-9]{40}$/);
  const runs = await listAll(api, "/actions/workflows/release.yml/runs?event=push&head_sha=" + commit, "workflow_runs");
  const matches = runs.filter(r => r.event === "push" && r.head_sha === commit && r.head_branch === tag);
  assert.equal(matches.length, 1, "expected exactly one staging release run");
  const [run] = matches;
  assert(Number.isSafeInteger(run.id) && run.id > 0);
  assert.equal(run.status, "completed", "staging release run is still active");
  const artifacts = () => listAll(api, "/actions/runs/" + run.id + "/artifacts", "artifacts");
  const files = await artifacts();
  for (const file of files) {
    assert(Number.isSafeInteger(file.id) && file.id > 0);
    if (file.workflow_run) assert.equal(file.workflow_run.id, run.id);
  }
  for (const file of files) {
    await api.call("/actions/artifacts/" + file.id, { method: "DELETE" });
    log("Deleted artifact " + file.id + " (" + file.name + ") from staging run " + run.id);
  }
  assert.equal((await artifacts()).length, 0, "staging artifacts still exist");
}

export async function cleanup(version, flag, connect = github, log = console.log) {
  const tag = releaseTag(staging, version);
  if (flag === undefined) {
    log("Would delete the run artifacts, draft release and then tag " + tag + " and verify all are gone.");
    return;
  }
  assert.equal(flag, "--delete");
  const api = connect();
  const found = await api.find(tag);
  assert(found?.draft === true && found.tag_name === tag, "expected the exact staging draft");
  assert(Number.isSafeInteger(found.id) && found.id > 0);
  const path = "/releases/" + found.id;
  const draft = await api.call(path);
  assert(draft.id === found.id && draft.draft === true && draft.tag_name === tag, "staging draft changed");
  assert.equal(draft.target_commitish, found.target_commitish, "staging commit changed");
  // Keep the draft available for a retry if run selection or artifact deletion fails.
  await removeArtifacts(api, tag, draft.target_commitish, log);
  const current = await api.call(path);
  assert(current.draft === true && current.id === draft.id && current.tag_name === tag &&
    current.target_commitish === draft.target_commitish, "staging draft changed");
  await api.call(path, { method: "DELETE" });
  log("Deleted draft release " + found.id + " for " + tag);
  assert.equal(await api.call(path, { optional: true }), null, "draft still exists");
  assert(!await api.find(tag), "release still exists for staging tag");
  await api.call("/git/refs/tags/" + tag, { method: "DELETE" });
  log("Deleted tag " + tag);
  assert.equal(await api.call("/git/ref/tags/" + tag, { optional: true }), null, "tag still exists");
}

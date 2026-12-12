import assert from "node:assert/strict";
import { setTimeout as pause } from "node:timers/promises";
import { repo, expectedFiles, publicURL, production, sha256 } from "./config.mjs";

export const digest = bytes => ({ sha256: sha256(bytes), size: bytes.length });

export function github({ token = process.env.GH_TOKEN, api = "https://api.github.com", repository = repo } = {}) {
  const local = /^http:\/\/127\.0\.0\.1:\d+$/.test(api);
  assert(local || api === "https://api.github.com");
  assert(token, "missing job token");
  async function call(path, { method = "GET", data, bytes, optional = false } = {}) {
    const host = bytes && !local ? "https://uploads.github.com" : api;
    const res = await fetch(host + "/repos/" + repository + path, {
      method, redirect: "error", signal: AbortSignal.timeout(120000),
      headers: { authorization: "Bearer " + token, accept: "application/vnd.github+json",
        "content-type": bytes ? "application/octet-stream" : "application/json" },
      body: bytes ?? JSON.stringify(data),
    });
    if (optional && res.status === 404) return null;
    if (!res.ok) throw new Error(`GitHub ${method} ${path} returned ${res.status}`);
    return res.json();
  }

  async function find(tag) {
    // By-tag may omit drafts, including one left by a partial upload.
    const found = await call("/releases/tags/" + tag, { optional: true });
    if (found) return found;
    for (let page = 1; ; page++) {
      const releases = await call(`/releases?per_page=100&page=${page}`);
      const matches = releases.filter(r => r.tag_name === tag);
      if (matches.length || releases.length < 100) return matches[0];
    }
  }

  async function publish({ tag, commit, body, assets, latest = false, beforePublish = async () => {} }) {
    const info = { tag_name: tag, target_commitish: commit, body, name: tag };
    let release = await find(tag);
    if (!release) release = await call("/releases", { method: "POST",
      data: { ...info, draft: true, prerelease: true, make_latest: "false" } });
    assert.equal(release.tag_name, tag);
    assert.equal(release.body, body, "different release binding");
    assert.equal(release.target_commitish, commit);
    assert(Number.isSafeInteger(release.id));
    const path = "/releases/" + release.id;
    const files = Object.fromEntries(Object.entries(assets).map(([name, bytes]) => [name, digest(bytes)]));
    if (release.draft) {
      for (const [name, bytes] of Object.entries(assets)) {
        if (!release.assets.some(a => a.name === name)) {
          await call(path + "/assets?name=" + encodeURIComponent(name), { method: "POST", bytes });
        }
      }
      release = await call(path);
      checkAssets(release, files);
      await beforePublish();
      // Publish once, by id. A rerun reconciles this id, never replaces assets.
      try {
        release = await call(path, { method: "PATCH",
          data: { draft: false, prerelease: !latest, make_latest: String(latest) } });
      } catch {
        // The PATCH may have landed even if its response was lost.
        release = await call(path);
        assert(!release.draft, "publication unconfirmed, resume this draft by id");
      }
    }
    assert.equal(release.draft, false);
    assert.equal(release.prerelease, !latest);
    assert.equal(release.immutable, true, "enable immutable releases");
    checkAssets(release, files);
    return release.id;
  }
  return { call, publish, find };
}

export function checkAssets(release, files) {
  assert.deepEqual(release.assets.map(a => a.name).sort(), Object.keys(files).sort());
  for (const asset of release.assets) {
    assert.equal(asset.state, "uploaded");
    assert.equal(asset.digest, "sha256:" + files[asset.name].sha256);
    assert.equal(asset.size, files[asset.name].size);
  }
}

// No job token, cookies or API credentials on the download path.
export async function anonymous(url) {
  const res = await fetch(url, { signal: AbortSignal.timeout(120000) });
  assert.equal(res.status, 200);
  return Buffer.from(await res.arrayBuffer());
}

export async function verifyPublic(candidate, download = anonymous) {
  const files = {};
  for (const name of expectedFiles(candidate.version)) {
    const bytes = await download(publicURL(candidate.version, name));
    files[name] = digest(bytes);
    assert.deepEqual(files[name], candidate.files[name], "public bytes differ from verified candidate");
  }
  return { ...candidate, files };
}

export function binding(evidence) {
  const { candidate_id, commit, product, sequence, files } = evidence;
  assert(Number.isSafeInteger(candidate_id) && candidate_id > 0);
  return JSON.stringify({ candidate_id, commit, product, sequence, files });
}

export async function checkCandidate(api, evidence) {
  const candidate = await api.call("/releases/" + evidence.candidate_id);
  assert.equal(candidate.id, evidence.candidate_id);
  assert(candidate.immutable && candidate.prerelease && !candidate.draft);
  assert.equal(candidate.tag_name, "v" + evidence.version);
  assert.equal(candidate.target_commitish, evidence.commit);
  checkAssets(candidate, evidence.files);
}

// An unavailable or stale latest read is inconclusive. Retry just the GET,
// never repeat the write or demote a release on a read error.
export async function readBack(api, evidence, id, files, sleep = pause) {
  const route = evidence.product === production ? "/releases/latest" : "/releases/" + id;
  for (let attempt = 0; ; attempt++) {
    try {
      const metadata = await api.call(route);
      assert.equal(metadata.id, id);
      assert.equal(metadata.tag_name, "meta-v" + evidence.version);
      assert.equal(metadata.body, binding(evidence));
      assert.equal(metadata.prerelease, evidence.product !== production);
      assert(metadata.immutable && !metadata.draft);
      checkAssets(metadata, files);
      await checkCandidate(api, evidence);
      return;
    } catch {
      // Remain pending under the job's time limit. There is no safe
      // "publish failed" conclusion to draw from an unreadable latest.
      if (attempt === 5) console.warn("Publication not yet confirmed. Retrying read-back for metadata id", id);
      await sleep(250 * 2 ** Math.min(attempt, 7));
    }
  }
}

import assert from "node:assert/strict";
import { setTimeout as pause } from "node:timers/promises";
import { repo, expectedFiles, publicURL, production, staging, releaseTag, sha256 } from "./config.mjs";

export const digest = bytes => ({ sha256: sha256(bytes), size: bytes.length });
export const stagingTitle = "STAGING TEST BUILD — not for use";
const warning = "This is not a release of Briglia for Mac. This test build must not be installed.";
export const stagingManifest = "Briglia-Staging-macapp-manifest.sig.json";
export const stagingMirror = "Briglia-Staging-state.sig.json";

export function github({ token = process.env.GH_TOKEN, api = "https://api.github.com", repository = repo } = {}) {
  const local = /^http:\/\/127\.0\.0\.1:\d+$/.test(api);
  assert(local || api === "https://api.github.com");
  const publicRead = token === null && repository === repo;
  assert(token || publicRead, "missing job token");
  async function call(path, { method = "GET", data, bytes, optional = false, download = false, signal } = {}) {
    if (publicRead) assert.equal(method, "GET");
    const host = bytes && !local ? "https://uploads.github.com" : api;
    const timeout = AbortSignal.timeout(120000);
    const res = await fetch(host + "/repos/" + repository + path, {
      method, redirect: download ? "manual" : "error", signal: signal ? AbortSignal.any([timeout, signal]) : timeout,
      headers: { ...(publicRead ? {} : { authorization: "Bearer " + token }),
        accept: download ? "application/octet-stream" : "application/vnd.github+json",
        "content-type": bytes ? "application/octet-stream" : "application/json" },
      body: bytes ?? JSON.stringify(data),
    });
    if (optional && res.status === 404) return null;
    if (download && res.status === 302) {
      // The signed storage redirect must never receive the job token.
      const location = new URL(res.headers.get("location"));
      assert(local ? location.origin === api : location.protocol === "https:");
      return anonymous(location);
    }
    if (!res.ok) {
      const error = new Error(`GitHub ${method} ${path} returned ${res.status}`);
      if (publicRead && (res.status === 403 || res.status === 429)) {
        const seconds = name => {
          const value = res.headers.get(name);
          return /^\d+$/.test(value) ? Number(value) : null;
        };
        const exhausted = res.headers.get("x-ratelimit-remaining") === "0";
        const retryAfter = seconds("retry-after");
        if (exhausted || retryAfter !== null) {
          error.rateLimit = { retryAfter, reset: exhausted ? seconds("x-ratelimit-reset") : null };
        }
      }
      throw error;
    }
    if (download) {
      assert.equal(res.status, 200);
      return Buffer.from(await res.arrayBuffer());
    }
    if (res.status === 204) return;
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
    assert(!tag.startsWith("staging-"), "cannot publish staging");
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
  for (const asset of release.assets) checkAsset(asset, files[asset.name]);
}

function checkAsset(asset, file) {
  assert.equal(asset.state, "uploaded");
  assert.equal(asset.digest, "sha256:" + file.sha256);
  assert.equal(asset.size, file.size);
}

function checkDraft(release, evidence) {
  const { candidate_id, product, version, commit } = evidence;
  assert.equal(product, staging);
  assert(Number.isSafeInteger(candidate_id) && candidate_id > 0);
  assert.equal(release.id, candidate_id);
  assert.equal(release.tag_name, releaseTag(staging, version));
  assert.equal(release.draft, true, "staging must remain a draft");
  assert.equal(release.name, stagingTitle);
  assert.equal(release.body, warning);
  assert.equal(release.target_commitish, commit);
}

// Drafts may be resumed after a partial upload. Never overwrite an asset
// or accept a different binary when resuming the metadata step.
export async function uploadDraft(api, evidence, assets) {
  const path = "/releases/" + evidence.candidate_id;
  const draft = await api.call(path);
  checkDraft(draft, evidence);
  const files = { ...evidence.files };
  for (const [name, bytes] of Object.entries(assets)) files[name] = digest(bytes);
  for (const asset of draft.assets) {
    assert(Object.hasOwn(files, asset.name));
    checkAsset(asset, files[asset.name]);
  }
  for (const [name, bytes] of Object.entries(assets)) {
    assert(name.startsWith("Briglia-Staging-"));
    if (!draft.assets.some(a => a.name === name)) {
      await api.call(path + "/assets?name=" + encodeURIComponent(name), { method: "POST", bytes });
    }
  }
  const updated = await api.call(path);
  checkDraft(updated, evidence);
  checkAssets(updated, files);
}

export async function createCandidate(api, record, assets) {
  const { product, version, sequence, commit } = record;
  const tag = releaseTag(product, version);
  assert.deepEqual(Object.keys(assets).sort(), expectedFiles(version, product).sort());
  for (const [name, bytes] of Object.entries(assets)) assert.deepEqual(digest(bytes), record.files[name]);
  if (product === production) {
    return api.publish({ tag, commit, body: JSON.stringify({ product, version, sequence, commit }), assets });
  }
  const draft = await api.find(tag) ?? await api.call("/releases", { method: "POST",
    data: { tag_name: tag, target_commitish: commit, draft: true, name: stagingTitle, body: warning } });
  const evidence = { ...record, candidate_id: draft.id };
  checkDraft(draft, evidence);
  await uploadDraft(api, evidence, assets);
  return draft.id;
}

// No job token, cookies or API credentials on the download path.
export async function anonymous(url) {
  const res = await fetch(url, { signal: AbortSignal.timeout(120000) });
  assert.equal(res.status, 200);
  return Buffer.from(await res.arrayBuffer());
}

export async function verifyPublic(candidate, download = anonymous, api) {
  const { product, version } = candidate;
  assert([production, staging].includes(product));
  const draft = product === staging ? await checkCandidate(api, candidate) : null;
  const files = {};
  for (const name of expectedFiles(version, product)) {
    let bytes;
    if (product === staging) {
      const { id } = draft.assets.find(asset => asset.name === name);
      assert(Number.isSafeInteger(id) && id > 0);
      bytes = await api.call("/releases/assets/" + id, { download: true });
    } else bytes = await download(publicURL(version, name));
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
  assert(Number.isSafeInteger(evidence.candidate_id) && evidence.candidate_id > 0);
  const candidate = await api.call("/releases/" + evidence.candidate_id);
  if (evidence.product === staging) {
    checkDraft(candidate, evidence);
    const binaries = candidate.assets.filter(a => ![stagingManifest, stagingMirror].includes(a.name));
    checkAssets({ assets: binaries }, evidence.files);
    return candidate;
  }
  assert.equal(evidence.product, production);
  assert.equal(candidate.id, evidence.candidate_id);
  assert(candidate.immutable && candidate.prerelease && !candidate.draft);
  assert.equal(candidate.tag_name, "v" + evidence.version);
  assert.equal(candidate.target_commitish, evidence.commit);
  checkAssets(candidate, evidence.files);
}

// An unavailable or stale latest read is inconclusive. Retry just the GET,
// never repeat the write or demote a release on a read error.
export async function readBack(api, evidence, id, files, sleep = pause) {
  assert.equal(evidence.product, production);
  for (let attempt = 0; ; attempt++) {
    try {
      const metadata = await api.call("/releases/latest");
      assert.equal(metadata.id, id);
      assert.equal(metadata.tag_name, "meta-v" + evidence.version);
      assert.equal(metadata.body, binding(evidence));
      assert.equal(metadata.prerelease, false);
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

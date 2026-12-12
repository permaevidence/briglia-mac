import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { github, stagingTitle } from "./github.mjs";
import { repo } from "./config.mjs";

export function checkRelease({ tag_name: tag, name, draft, assets }) {
  assert(typeof tag === "string" && typeof draft === "boolean" && (name == null || typeof name === "string"));
  assert(Array.isArray(assets) && assets.every(a => typeof a.name === "string"));
  const marked = /staging/i.test(name) || assets.some(a => /staging/i.test(a.name));
  if (!draft) {
    assert(!tag.startsWith("staging-"), "published staging tag");
    assert(!marked, "published release carries staging names");
  }
  if (tag.startsWith("v") || tag.startsWith("meta-v")) {
    assert(!marked, "production release carries staging names");
  }
  if (tag.startsWith("staging-v")) {
    assert.equal(name, stagingTitle, "wrong staging title");
    assert(assets.every(a => /^Briglia-Staging-.+/.test(a.name)), "wrong staging asset name");
  }
}

export async function checkReleases({ call }) {
  for (let page = 1; ; page++) {
    const releases = await call(`/releases?per_page=100&page=${page}`);
    assert(Array.isArray(releases));
    for (const release of releases) checkRelease(release);
    if (releases.length < 100) return;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.length === 2) console.log("Would check releases in " + repo + " for staging leaks.");
  else {
    assert.deepEqual(process.argv.slice(2), ["--check"]);
    await checkReleases(github({ repository: repo }));
  }
}

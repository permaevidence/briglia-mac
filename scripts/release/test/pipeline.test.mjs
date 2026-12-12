import { test } from "node:test";
import assert from "node:assert/strict";
import { fixture, loopback } from "./helpers.mjs";
import { authority } from "../authority.mjs";
import { initial, promote, advance, signedManifest, signedState, releaseKey, manifestIdentity } from "../documents.mjs";
import { repo, selection, staging, production, publicURL, sha256 } from "../config.mjs";
import { anonymous, github, verifyPublic, createCandidate } from "../github.mjs";
import { checkReleases } from "../check_releases.mjs";
import { publish, stage, withdrawal } from "../publish.mjs";

test("testALostCompareAndSwapIsReadBuiltAndSignedAgain", async () => {
  const { ctx, client, signer, evidence, send } = await fixture();
  const doc = await signedManifest(ctx, signer, evidence);
  await client.commit(signer, () => initial(ctx));
  const attempts = [];
  const racing = authority(ctx, async (url, opts) => {
    if (opts.method === "PUT") {
      attempts.push(JSON.parse(opts.body));
      if (attempts.length === 1) {
        await client.commit(signer, state => advance(state, next => {
          next.authority_keys.push({ key_id: "test-retired", public_key: "1".repeat(64), status: "retired" });
        }));
      }
    }
    return send(url, opts);
  });
  const result = await racing.commit(signer, state => promote(state, doc));
  assert.deepEqual(attempts.map(a => a.expected_sequence), [1, 2]);
  assert.notEqual(JSON.parse(attempts[0].envelope).signature, JSON.parse(attempts[1].envelope).signature);
  assert.equal((await client.read()).envelope, result.envelope);
  assert.equal(result.state.authority_keys[1].status, "retired");
  const bad = advance(result.state, s => { s.authority_keys[1].status = "active"; });
  await assert.rejects(signedState(ctx, signer, result.state, bad), /key_unretired/);
  const conflict = authority(ctx, (url, opts) => opts.method === "GET" ? send(url, opts) :
    Response.json({ error: "expected_sequence_mismatch" }, { status: 409 }));
  let tries = 0;
  await assert.rejects(conflict.commit(signer, state => advance(state, s => {
    tries++;
    s.authority_keys.push({ key_id: "another-test", public_key: "2".repeat(64), status: "active" });
  })), /retry limit/);
  assert.equal(tries, 5);
});

test("a lost successful PUT reply is reconciled without a second promotion", async () => {
  const { ctx, client, signer, evidence, send } = await fixture();
  await client.commit(signer, () => initial(ctx));
  const doc = await signedManifest(ctx, signer, evidence);
  let puts = 0;
  const unreliable = authority(ctx, async (url, opts) => {
    const reply = await send(url, opts);
    if (opts.method === "PUT") {
      puts++;
      throw new Error("test lost reply");
    }
    return reply;
  });
  const committed = await unreliable.commit(signer, state => promote(state, doc));
  assert.equal(puts, 1);
  assert.equal(committed.state.current.manifest_sha256, doc.digest);
  assert.equal(committed.state.promoted.length, 1);
});

test("a wrong deployment receipt cannot bootstrap the product", async () => {
  const { ctx, client, send } = await fixture();
  await client.checkProof();
  const wrong = authority({ ...ctx, answer: { ...ctx.answer, public_key: "1".repeat(64) } }, send);
  await assert.rejects(wrong.checkProof());
  assert.equal(await client.read(), null);
});

test("testStagingAndProductionNeverMix", async () => {
  const live = await fixture(), stage = await fixture(staging);
  const event = { GITHUB_REF: "refs/tags/v1.2.3", GITHUB_REPOSITORY: repo };
  assert.equal(selection(event, live.ctx), production);
  assert.throws(() => selection(event, stage.ctx));
  assert.throws(() => selection({ ...event, GITHUB_REF: "refs/heads/main" }, live.ctx));
  for (const [a, b] of [[live, stage], [stage, live]]) {
    const ref = a.ctx.product === staging ? "refs/tags/staging-v1.2.3" : event.GITHUB_REF;
    assert.equal(selection({ ...event, GITHUB_REF: ref }, a.ctx), a.ctx.product);
    assert.throws(() => selection({ ...event, GITHUB_REF: ref }, b.ctx));
    assert.throws(() => releaseKey(a.ctx, { RELEASE_KEY: b.secret }));
    await assert.rejects(a.client.commit(b.signer, () => initial(a.ctx)));
    await assert.rejects(a.client.commit(a.signer, () => initial(b.ctx)));
    await assert.rejects(signedManifest(a.ctx, a.signer, b.evidence));
    assert.equal(await a.client.read(), null);
  }
});

test("testTheTagPrefixAloneSelectsTheProduct", () => {
  const choose = (ref, product, override) => selection({ GITHUB_REPOSITORY: repo, GITHUB_REF: ref, PRODUCT: override },
    { version: "1.2.3", sequence: 2, product });
  for (const [prefix, product, other] of [["v", production, staging], ["staging-v", staging, production]]) {
    const ref = "refs/tags/" + prefix + "1.2.3";
    assert.equal(choose(ref, product), product);
    assert.equal(choose(ref, product, other), product);
    assert.throws(() => choose(ref, other, other), /reviewed stamp/);
    assert.throws(() => choose(ref, undefined));
    for (const bad of ["refs/heads/" + prefix + "1.2.3", ref + "-other", ref + "4", "refs/tags/meta-v1.2.3",
      "refs/tags/staging-1.2.3", "refs/tags/1.2.3", "refs/tags/V1.2.3", ""]) assert.throws(() => choose(bad, product));
  }
});

test("testThePublicVerificationNeedsByteIdentity", async t => {
  const { assets, evidence } = await fixture();
  let forged;
  const server = await loopback(t, (path, params, req) => {
    assert(!req.headers.authorization);
    const name = path.split("/").pop();
    assert.equal("https://github.com" + path, publicURL(evidence.version, name));
    const data = Buffer.from(assets[name]);
    if (name === forged) data[0] ^= 1;
    return data;
  });
  const download = url => anonymous(server.base + new URL(url).pathname);
  assert.deepEqual(await verifyPublic(evidence, download), evidence);
  for (forged of Object.keys(assets)) await assert.rejects(verifyPublic(evidence, download), /public bytes/);
});

async function releases(t, failures = 0) {
  const list = [], blobs = new Map(), patches = [], requests = [], downloads = [];
  let latest, reads = 0;
  const api = await loopback(t, (path, params, req, data) => {
    requests.push([req.method, path]);
    const [, , id, name] = path.split("/");
    const missing = { statusCode: 404 };
    if (req.headers.authorization === "Bearer test-read-only") {
      assert.equal(req.method, "GET");
      if (!id) return list.filter(r => !r.draft);
      if (list[Number(id) - 1]?.draft || id === "assets") return missing;
    } else if (id !== "assets") assert.equal(req.headers.authorization, "Bearer test-only");
    if (id === "tags") return list.find(r => !r.draft && r.tag_name === name) || missing;
    if (id === "assets") {
      downloads.push([name, req.headers.authorization, req.headers.accept]);
      const release = list.find(r => r.assets.some(a => a.id === Number(name)));
      const asset = release.assets.find(a => a.id === Number(name));
      return blobs.get(release.tag_name + "/" + asset.name);
    }
    if (id === "latest") {
      if (++reads <= failures) return { statusCode: 503 };
      return latest || missing;
    }
    if (!id) {
      if (req.method === "GET") return list;
      const r = { ...JSON.parse(data), id: list.length + 1, assets: [] };
      if (!r.tag_name.startsWith("staging-")) assert(r.draft && r.prerelease && r.make_latest === "false");
      list.push(r);
      return r;
    }
    const r = list[Number(id) - 1];
    if (req.method === "GET") return r;
    assert(r.draft);
    if (name === "assets") {
      const file = params.get("name");
      blobs.set(r.tag_name + "/" + file, data);
      const asset = { id: 100 + blobs.size, name: file, state: "uploaded", digest: "sha256:" + sha256(data), size: data.length };
      r.assets.push(asset);
      return asset;
    }
    assert.equal(req.method, "PATCH");
    patches.push(r.id);
    Object.assign(r, JSON.parse(data), { immutable: true });
    if (r.make_latest === "true") latest = r;
    return r;
  });
  const download = async url => {
    const data = blobs.get(new URL(url).pathname.split("/").slice(-2).join("/"));
    assert(data);
    return data;
  };
  return { api, list, blobs, patches, requests, downloads, download, latest: () => latest, reads: () => reads };
}

async function release(t, failures = 0) {
  const f = await fixture(), gh = await releases(t, failures);
  const { ctx, signer, evidence, assets, client } = f;
  const candidate_id = await createCandidate(gh.api, evidence, assets);
  assert.equal(gh.latest(), undefined);
  const checked = await verifyPublic({ ...evidence, candidate_id }, gh.download);
  const tap = () => publish(ctx, signer, checked, gh.api, client, async ms => {
    assert(ms < 4000, "unexpected read-back retries");
  }, gh.download);
  await tap();
  return { ...gh, ...f, tap };
}

test("testTheMetadataReleaseIsLatestAndPointsIntoTheCandidate", async t => {
  const gh = await release(t);
  const [candidate, metadata] = gh.list;
  assert.equal(candidate.assets.length, 2);
  assert(candidate.immutable && candidate.prerelease && candidate.make_latest === "false");
  assert.equal(metadata.tag_name, "meta-v1.2.3");
  assert.equal(gh.latest(), metadata);
  assert.equal(JSON.parse(metadata.body).candidate_id, candidate.id);
  const envelope = gh.blobs.get("meta-v1.2.3/macapp-manifest.sig.json").toString();
  const signed = await manifestIdentity(gh.ctx, envelope, "1.2.3");
  const committed = await gh.client.read();
  assert.equal(signed.manifest_sha256, committed.state.current.manifest_sha256);
  assert.equal(gh.blobs.get("meta-v1.2.3/state.sig.json").toString(), committed.envelope);
  const manifest = JSON.parse(Buffer.from(JSON.parse(envelope).payload, "base64"));
  for (const artifact of Object.values(manifest.platforms)) {
    assert.equal(artifact.sha256, sha256(await gh.download(artifact.url)));
    assert(artifact.url.includes("/download/v1.2.3/"));
  }
  await gh.tap();
  assert.deepEqual(gh.patches, [1, 2]);
});

test("testAFailedReadBackOfLatestIsRetriedNotTakenAsFailure", async t => {
  const gh = await release(t, 2);
  assert.equal(gh.reads(), 3);
  assert.deepEqual(gh.patches, [1, 2]);
});

test("testAWithdrawalIsCommittedAndReadBack", async t => {
  const gh = await release(t);
  const { ctx, signer, evidence, api, client, download } = gh;
  let observed = false;
  const checking = { ...client, read: async () => {
    const result = await client.read();
    if (gh.list.length === 3 && result.state.withdrawn.length) observed = true;
    return result;
  } };
  await withdrawal(ctx, signer, ctx.version, "test reason", evidence.commit, api, checking, download);
  const committed = await client.read();
  assert(observed);
  assert.equal(committed.state.current, null);
  assert.equal(committed.state.withdrawn[0].reason, "test reason");
  assert.equal(gh.blobs.get("withdraw-v1.2.3-s3/state.sig.json").toString(), committed.envelope);
  assert.equal(gh.latest(), gh.list[1]);
  await assert.rejects(gh.tap());
});

test("an older withdrawal authenticates its manifest and leaves current alone", async t => {
  const { ctx, signer, evidence, api, client, download } = await release(t);
  const next = { ...ctx, sequence: 3, version: "1.2.4" };
  const files = Object.fromEntries(Object.entries(evidence.files).map(([name, data]) =>
    [name.replace(ctx.version, next.version), data]));
  const doc = await signedManifest(next, signer, { ...evidence, sequence: 3, version: next.version,
    app_cdhash: "d".repeat(40), files });
  await client.commit(signer, state => promote(state, doc));
  const remove = fetchAsset => withdrawal(next, signer, ctx.version, "old issue", evidence.commit, api, client, fetchAsset);
  await assert.rejects(remove(async () => Buffer.from(doc.envelope)));
  await remove(download);
  const { state } = await client.read();
  assert.equal(state.current.manifest_sha256, doc.digest);
  assert.equal(state.withdrawn[0].version, ctx.version);
});

async function draftCandidate(t) {
  const f = await fixture(staging), gh = await releases(t);
  const candidate_id = await createCandidate(gh.api, f.evidence, f.assets);
  const record = { ...f.evidence, candidate_id };
  const verify = () => verifyPublic(record, () => assert.fail("anonymous draft download"), gh.api);
  return { ...f, ...gh, record, verify };
}

test("testAStagingCandidateIsADraftWithTheStagingTitleAndNames", async t => {
  const gh = await draftCandidate(t);
  const [draft] = gh.list;
  assert.equal(gh.list.length, 1);
  assert.equal(draft.draft, true);
  assert.equal(draft.tag_name, "staging-v1.2.3");
  assert.equal(draft.name, "STAGING TEST BUILD — not for use");
  assert.match(draft.body, /not a release of Briglia for Mac/);
  assert.match(draft.body, /must not be installed/);
  assert.equal(draft.make_latest, undefined);
  assert(!draft.prerelease);
  assert.deepEqual(draft.assets.map(a => a.name).sort(), ["Briglia-Staging-1.2.3.dmg", "Briglia-Staging-1.2.3.zip"]);
  assert.equal(await createCandidate(gh.api, gh.evidence, gh.assets), draft.id);
  assert.equal(gh.list.length, 1);
  assert.deepEqual(gh.patches, []);
  draft.draft = false;
  await assert.rejects(createCandidate(gh.api, gh.evidence, gh.assets), /remain a draft/);
  await assert.rejects(gh.verify(), /remain a draft/);
});

test("testStagingNeverPublishesNeverCreatesMetaAndNeverTouchesLatest", async t => {
  const gh = await draftCandidate(t);
  const { ctx, signer, client, api, list, blobs, requests } = gh;
  const evidence = await gh.verify();
  const tap = () => stage(ctx, signer, evidence, api, client);
  await tap();
  await tap();
  await checkReleases(api);
  assert.equal(list.length, 1);
  assert.equal(list[0].id, evidence.candidate_id);
  assert.equal(list[0].draft, true);
  assert.equal(list[0].make_latest, undefined);
  assert.equal(gh.latest(), undefined);
  assert.equal(gh.reads(), 0);
  assert.deepEqual(gh.patches, []);
  assert(!requests.some(([, path]) => /latest|meta-v/.test(path)));
  assert.deepEqual(requests.filter(([verb]) => verb !== "GET"), [
    ["POST", "/releases"], ...Array(4).fill(["POST", "/releases/1/assets"]),
  ]);
  assert.equal(list[0].assets.length, 4);
  const manifest = blobs.get("staging-v1.2.3/Briglia-Staging-macapp-manifest.sig.json");
  const mirror = blobs.get("staging-v1.2.3/Briglia-Staging-state.sig.json");
  assert(manifest && mirror);
  const identity = await manifestIdentity(ctx, manifest.toString(), ctx.version);
  const { state, envelope } = await client.read();
  assert.equal(state.product, staging);
  assert.equal(state.current.manifest_sha256, identity.manifest_sha256);
  assert.equal(state.promoted.length, 1);
  assert.equal(mirror.toString(), envelope);
  const payload = JSON.parse(Buffer.from(JSON.parse(manifest).payload, "base64"));
  for (const artifact of Object.values(payload.platforms)) {
    assert(artifact.url.includes("/download/staging-v1.2.3/Briglia-Staging-1.2.3."));
    assert.equal(artifact.sha256, sha256(await gh.download(artifact.url)));
  }
  await assert.rejects(publish(ctx, signer, evidence, api, client));
  await assert.rejects(api.publish({ tag: "staging-v1.2.3", assets: {} }), /cannot publish staging/);
  list[0].draft = false;
  await assert.rejects(tap(), /remain a draft/);
});

test("testStagingVerifyPublicUsesTheTokenAndReleasesStayAnonymous", async t => {
  const gh = await draftCandidate(t);
  assert.deepEqual(await gh.verify(), gh.record);
  assert.deepEqual(gh.downloads, ["101", "102"].map(id => [id, "Bearer test-only", "application/octet-stream"]));
  const headers = [];
  const redirects = await loopback(t, (path, params, req) => {
    headers.push(req.headers.authorization);
    if (path === "/releases/assets/1") return { statusCode: 302, location: redirects.base + "/storage" };
    return Buffer.from("test bytes");
  });
  assert.deepEqual(await redirects.call("/releases/assets/1", { download: true }), Buffer.from("test bytes"));
  assert.deepEqual(headers, ["Bearer test-only", undefined]);
  for (const bytes of gh.blobs.values()) {
    bytes[0] ^= 1;
    await assert.rejects(gh.verify(), /public bytes differ/);
    bytes[0] ^= 1;
  }
  const prod = await fixture();
  const paths = [];
  const server = await loopback(t, (path, params, req) => {
    paths.push([path, req.headers.authorization]);
    return prod.assets[path.split("/").pop()];
  });
  const anonymousDownload = url => {
    assert.equal(new URL(url).origin, "https://github.com");
    return anonymous(server.base + new URL(url).pathname);
  };
  assert.deepEqual(await verifyPublic(prod.evidence, anonymousDownload, gh.api), prod.evidence);
  assert.deepEqual(paths, ["zip", "dmg"].map(ext =>
    ["/permaevidence/briglia-mac/releases/download/v1.2.3/Briglia-1.2.3." + ext, undefined]));
});

test("public CI reads are anonymous and confined to GET on the public repository", async t => {
  const server = await loopback(t, (path, params, req) => {
    assert.equal(req.method, "GET");
    assert.equal(req.headers.authorization, undefined);
    return { workflow_runs: [] };
  });
  const api = github({ api: server.base, token: null });
  assert.deepEqual(await api.call("/actions/workflows/ci.yml/runs"), { workflow_runs: [] });
  await assert.rejects(api.call("/releases", { method: "POST" }), assert.AssertionError);
  assert.throws(() => github({ api: server.base, token: null, repository: repo + "-private" }), /missing job token/);
});

test("only write access sees draft downloads and malformed staging drafts", async t => {
  const gh = await draftCandidate(t);
  const reader = github({ api: gh.api.base, token: "test-read-only" });
  const noAnonymous = () => assert.fail("anonymous draft download");
  await assert.rejects(verifyPublic(gh.record, noAnonymous, reader), /404/);
  await assert.rejects(reader.call("/releases/assets/101", { download: true }), /404/);
  assert.deepEqual(await gh.verify(), gh.record);
  gh.list[0].name = "wrong title";
  await checkReleases(reader);
  await assert.rejects(checkReleases(gh.api), /wrong staging title/);
  gh.list[0].draft = false;
  await assert.rejects(checkReleases(reader), /published staging tag/);
});

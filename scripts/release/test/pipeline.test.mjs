import { test } from "node:test";
import assert from "node:assert/strict";
import { fixture, loopback } from "./helpers.mjs";
import { authority } from "../authority.mjs";
import { initial, promote, advance, signedManifest, signedState, releaseKey, manifestIdentity } from "../documents.mjs";
import { repo, selection, staging, production, publicURL, sha256 } from "../config.mjs";
import { anonymous, verifyPublic } from "../github.mjs";
import { publish, withdrawal } from "../publish.mjs";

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
    assert.equal(selection({ ...event, PRODUCT: a.ctx.product }, a.ctx), a.ctx.product);
    assert.throws(() => selection({ ...event, PRODUCT: b.ctx.product }, a.ctx));
    assert.throws(() => releaseKey(a.ctx, { RELEASE_KEY: b.secret }));
    await assert.rejects(a.client.commit(b.signer, () => initial(a.ctx)));
    await assert.rejects(a.client.commit(a.signer, () => initial(b.ctx)));
    await assert.rejects(signedManifest(a.ctx, a.signer, b.evidence));
    assert.equal(await a.client.read(), null);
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
  const list = [], blobs = new Map(), patches = [];
  let latest, reads = 0;
  const api = await loopback(t, (path, params, req, data) => {
    assert.equal(req.headers.authorization, "Bearer test-only");
    const [, , id, name] = path.split("/");
    const missing = { statusCode: 404 };
    if (id === "tags") return list.find(r => r.tag_name === name) || missing;
    if (id === "latest") {
      if (++reads <= failures) return { statusCode: 503 };
      return latest || missing;
    }
    if (!id) {
      if (req.method === "GET") return list;
      const r = { ...JSON.parse(data), id: list.length + 1, assets: [] };
      assert(r.draft && r.prerelease && r.make_latest === "false");
      list.push(r);
      return r;
    }
    const r = list[Number(id) - 1];
    if (req.method === "GET") return r;
    assert(r.draft);
    if (name === "assets") {
      const file = params.get("name");
      blobs.set(r.tag_name + "/" + file, data);
      const asset = { name: file, state: "uploaded", digest: "sha256:" + sha256(data), size: data.length };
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
  return { api, list, blobs, patches, download, latest: () => latest, reads: () => reads };
}

async function release(t, failures = 0, product = production) {
  const f = await fixture(product), gh = await releases(t, failures);
  const { ctx, signer, evidence, assets, client } = f;
  const candidate_id = await gh.api.publish({ tag: "v" + ctx.version, commit: evidence.commit,
    body: "test candidate", assets });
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
  const stage = await release(t, 0, staging);
  assert.equal(stage.latest(), undefined);
  assert(stage.list[1].prerelease);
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

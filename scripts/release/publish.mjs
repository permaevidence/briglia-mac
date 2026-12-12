import assert from "node:assert/strict";
import { initial, promote, withdraw, manifestIdentity, signedManifest } from "./documents.mjs";
import { binding, checkCandidate, digest, readBack, anonymous, uploadDraft, stagingManifest, stagingMirror } from "./github.mjs";
import { production, staging, repo, versionPattern } from "./config.mjs";

const manifestName = "macapp-manifest.sig.json", mirror = "state.sig.json";

async function prepare(ctx, signer, evidence, api, client) {
  assert.equal(evidence.product, ctx.product);
  assert.equal(signer.product, ctx.product);
  await checkCandidate(api, evidence);
  await client.checkProof();
  // A product starts with a separate, history-free commit. A simultaneous
  // initializer is harmless. No promotion until the answer route verifies.
  const start = await client.commit(signer, prior => prior ? null : initial(ctx));
  assert(await client.checkAnswer(start.state));
  return start.state.current;
}

async function commitMetadata(ctx, signer, evidence, client, current) {
  // Reconstruct exactly the same bytes after a lost response or a restart.
  const published = current?.sequence === ctx.sequence ? current.published : undefined;
  const doc = await signedManifest(ctx, signer, evidence, published);
  const committed = await client.commit(signer, state => promote(state, doc));
  const stillCurrent = async () => {
    const latest = await client.read();
    assert.equal(latest.state.current?.manifest_sha256, doc.digest, "withdrawn or superseded");
  };
  await stillCurrent();
  return { doc, committed, stillCurrent };
}

export async function stage(ctx, signer, evidence, api, client) {
  assert.equal(ctx.product, staging);
  const current = await prepare(ctx, signer, evidence, api, client);
  const { doc, committed } = await commitMetadata(ctx, signer, evidence, client, current);
  await uploadDraft(api, evidence, {
    [stagingManifest]: Buffer.from(doc.envelope), [stagingMirror]: Buffer.from(committed.envelope),
  });
}

export async function publish(ctx, signer, evidence, api, client, sleep, download = anonymous) {
  const { version, product } = ctx;
  assert.equal(product, production);
  const body = binding(evidence);
  const current = await prepare(ctx, signer, evidence, api, client);
  const tag = "meta-v" + version;
  const prior = await api.find(tag);
  if (prior) assert.equal(prior.body, body);
  const { doc, committed, stillCurrent } = await commitMetadata(ctx, signer, evidence, client, current);
  let stateBytes = Buffer.from(committed.envelope);
  // An immutable mirror is a snapshot. Later unrelated withdrawals may
  // already have advanced the authority while this run was interrupted.
  if (prior?.assets.some(a => a.name === mirror)) {
    const asset = prior.assets.find(a => a.name === mirror);
    assert.equal(asset.state, "uploaded");
    if (asset.digest !== "sha256:" + digest(stateBytes).sha256) {
      assert(!prior.draft, "draft mirror has changed");
      stateBytes = await download(`https://github.com/${repo}/releases/download/${tag}/${mirror}`);
      const { authenticateEnvelope, parseState, STATE_CHANNEL } = await import("../../authority/src/authority.js");
      const auth = await authenticateEnvelope(stateBytes.toString(), STATE_CHANNEL, ctx.keys);
      assert(!auth.error);
      const old = parseState(auth.payload, product).state;
      assert.equal(old.current?.manifest_sha256, doc.digest);
    }
  }
  const assets = { [manifestName]: Buffer.from(doc.envelope), [mirror]: stateBytes };
  const id = await api.publish({ tag, commit: evidence.commit, body, assets,
    latest: true, beforePublish: stillCurrent });
  const files = Object.fromEntries(Object.entries(assets).map(([name, bytes]) => [name, digest(bytes)]));
  await readBack(api, evidence, id, files, sleep);
}

export async function withdrawal(ctx, signer, version, reason, commit, api, client, download = anonymous) {
  assert.equal(ctx.product, production);
  assert(versionPattern.test(version));
  const { current, withdrawn } = (await client.read()).state;
  // A current withdrawal must work even when GitHub is withholding metadata.
  // Older promotions contain only digests, so authenticate the version link.
  const known = current?.version === version ? current : withdrawn.find(w => w.version === version);
  const identity = known
    ? { version, sequence: known.sequence, manifest_sha256: known.manifest_sha256 }
    : await manifestIdentity(ctx, (await download(`https://github.com/${repo}/releases/download/meta-v${version}/${manifestName}`)).toString(), version);
  const result = await client.commit(signer, state => withdraw(state, identity, reason));
  await api.publish({ tag: `withdraw-v${version}-s${result.state.sequence}`, commit,
    body: JSON.stringify({ product: ctx.product, ...identity }), assets: { [mirror]: Buffer.from(result.envelope) } });
  const latest = await client.read();
  assert(latest.state.withdrawn.some(w => w.version === version && w.manifest_sha256 === identity.manifest_sha256 &&
    w.sequence === identity.sequence && w.reason === reason));
  assert.notEqual(latest.state.current?.manifest_sha256, identity.manifest_sha256);
}

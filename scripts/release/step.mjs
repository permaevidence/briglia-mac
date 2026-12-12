// All effects are behind an explicit flag. Tests import the individual
// operations with stand-ins, never an ambient token or signing identity.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { authority } from "./authority.mjs";
import { github, digest, verifyPublic, createCandidate } from "./github.mjs";
import { context, output, expectedFiles, read, releaseTag, staging } from "./config.mjs";
import { cleanup } from "./cleanup.mjs";
import { promoted } from "./protections.mjs";
import { releaseKey } from "./documents.mjs";
import { publish, stage, withdrawal } from "./publish.mjs";
import { signCandidate } from "./sign.mjs";
import { verifyCandidate } from "./verify.mjs";

const env = process.env;
const [step, ...args] = process.argv.slice(2);
const [flag, ...rest] = args;
const plans = {
  authorize: "check promoted main, tag, reviewed stamp and authority floor",
  build: "bind unsigned archive and inventory to the authorized commit",
  sign: "verify assembly, sign and notarize the app and DMG in Actions, record candidate hashes",
  verify: "check both copies and reject every forged control",
  candidate: "upload the verified ZIP and DMG to a staging draft or immutable production pre-release",
  public: "compare draft API or anonymous production downloads against the verified hashes",
  stage: "sign staging metadata, commit staging state and upload both to the same draft",
  publish: "sign manifest, commit state and publish verified metadata by release id",
  withdraw: "commit withdrawal, publish state mirror and check the committed withdrawal",
};
if (step === "staging-cleanup") {
  const [version, action] = args;
  assert(args.length <= 2);
  await cleanup(version, action);
} else if (step === "owner-steps") {
  assert(!rest.length);
  assert.equal(flag, undefined, "owner-steps takes no arguments");
  const list = read("./README.md").match(/^1\. .+(?:\n\d+\. .+)*\n(?=\n## Operator details$)/m);
  assert(list, "missing owner checklist");
  process.stdout.write(list[0]);
} else if (Object.hasOwn(plans, step) && !flag && !rest.length) {
  console.log("Would " + plans[step]);
} else {
  assert(Object.hasOwn(plans, step) && !rest.length);
  assert.equal(flag, "--execute");
  assert.equal(env.GITHUB_ACTIONS, "true", "requires GitHub Actions");
  assert.equal(env.GITHUB_EVENT_NAME, step === "withdraw" ? "workflow_dispatch" : "push");
  const ctx = context();
  const { version, sequence, product } = ctx;
  const commit = env.GITHUB_SHA;
  assert.match(commit, /^[a-f0-9]{40}$/);
  assert.equal(execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf8" }).trim(), commit);
  const identity = { product, version, sequence, commit };
  const client = authority(ctx);
  function input() {
    const record = JSON.parse(env.RECORD);
    for (const [k, v] of Object.entries(identity)) assert.equal(record[k], v);
    return record;
  }
  if (step === "authorize") {
    const api = github();
    const main = await api.call("/commits/main");
    promoted(main);
    assert.equal(main.sha, commit);
    const name = releaseTag(product, version);
    assert.equal(main.commit.message.split("\n")[0], "Promote Briglia for Mac " + name);
    const tag = await api.call("/git/ref/tags/" + name);
    assert.equal(tag.object.type, "commit");
    assert.equal(tag.object.sha, commit);
    const prior = (await client.read())?.state;
    await client.checkProof();
    await client.checkAnswer(prior);
    const floor = prior?.highest_promoted_sequence ?? 0;
    assert(!prior?.next_product && sequence > floor && sequence <= floor + 1000, "invalid release sequence");
    assert(!prior?.withdrawn.some(w => w.version === version));
    for (const [key, value] of Object.entries(identity)) output(key, value);
  } else if (step === "build") {
    assert.equal(commit, env.AUTHORIZED_COMMIT);
    assert.equal(String(sequence), env.BRIGLIA_STAMP);
    output("record", { ...identity, archive: digest(readFileSync("assembly.tar")),
      inventory: digest(readFileSync("assembly/assembly.sha256")).sha256 });
  } else if (step === "sign") {
    output("record", signCandidate(ctx, input(), flag));
  } else if (step === "verify") {
    const record = input();
    verifyCandidate(record);
    delete record.inventory;
    output("record", record);
  } else if (step === "candidate") {
    const record = input();
    const assets = {};
    for (const name of expectedFiles(version, product)) {
      assets[name] = readFileSync("candidate/" + name);
    }
    const candidate_id = await createCandidate(github(), record, assets);
    output("record", { ...record, candidate_id });
  } else if (step === "public") {
    output("record", await verifyPublic(input(), undefined, product === staging ? github() : undefined));
  } else if (step === "stage") {
    await stage(ctx, releaseKey(ctx), input(), github(), client);
  } else if (step === "publish") {
    await publish(ctx, releaseKey(ctx), input(), github(), client);
  } else {
    await withdrawal(ctx, releaseKey(ctx), env.VERSION, env.REASON, commit, github(), client);
  }
}

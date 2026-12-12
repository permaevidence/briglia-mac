// All effects are behind an explicit flag. Tests import the individual
// operations with stand-ins, never an ambient token or signing identity.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { authority } from "./authority.mjs";
import { github, digest, verifyPublic } from "./github.mjs";
import { context, output, expectedFiles, read } from "./config.mjs";
import { promoted } from "./protections.mjs";
import { releaseKey } from "./documents.mjs";
import { publish, withdrawal } from "./publish.mjs";
import { signCandidate } from "./sign.mjs";
import { verifyCandidate } from "./verify.mjs";

const env = process.env;
const [step, flag, ...rest] = process.argv.slice(2);
const plans = {
  authorize: "check promoted main, tag, reviewed stamp and authority floor",
  build: "bind unsigned archive and inventory to the authorized commit",
  sign: "verify assembly, sign and notarize the app and DMG in Actions, record candidate hashes",
  verify: "check both copies and reject every forged control",
  candidate: "publish only the verified ZIP and DMG as an immutable pre-release",
  public: "compare both anonymous downloads against the verified hashes",
  publish: "sign manifest, commit state and publish verified metadata by release id",
  withdraw: "commit withdrawal, publish state mirror and check the committed withdrawal",
};
assert((step === "owner-steps" || Object.hasOwn(plans, step)) && !rest.length);
if (step === "owner-steps") {
  assert.equal(flag, undefined, "owner-steps takes no arguments");
  const list = read("./README.md").match(/^1\. .+(?:\n\d+\. .+)*\n(?=\n## Operator details$)/m);
  assert(list, "missing owner checklist");
  process.stdout.write(list[0]);
} else if (!flag) {
  console.log("Would " + plans[step]);
} else {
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
    promoted(main, env.PROMOTER);
    assert.equal(main.sha, commit);
    assert.equal(main.commit.message.split("\n")[0], "Promote Briglia for Mac v" + version);
    const tag = await api.call("/git/ref/tags/v" + version);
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
    for (const name of expectedFiles(version)) {
      assets[name] = readFileSync("candidate/" + name);
      assert.deepEqual(digest(assets[name]), record.files[name]);
    }
    const candidate_id = await github().publish({ tag: "v" + version, commit, body: JSON.stringify(identity), assets });
    output("record", { ...record, candidate_id });
  } else if (step === "public") {
    output("record", await verifyPublic(input()));
  } else if (step === "publish") {
    await publish(ctx, releaseKey(ctx), input(), github(), client);
  } else {
    await withdrawal(ctx, releaseKey(ctx), env.VERSION, env.REASON, commit, github(), client);
  }
}

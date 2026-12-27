import assert from "node:assert/strict";
import { test } from "node:test";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { parse, check, source, checkHistoryWorkflow } from "../check_workflows.mjs";
import { nodeVersion, read, sha256 } from "../config.mjs";
import { github } from "../github.mjs";
import { guard, plan, allowed, promote, promotionMode } from "../promote.mjs";
import { fastRows } from "../prepromote.mjs";
import { protections } from "../protections.mjs";
import { loopback } from "./helpers.mjs";

test("testTheWorkflowGraphEnvironmentsPermissionsAndTapNamesAreExactlyTheDesigns", () => {
  for (const name of ["ci", "release", "withdraw"]) check(name, parse(source(name)));
  for (const mutate of [
    w => { w.jobs.build.needs = []; },
    w => { w.jobs["tap-1"].environment = "other"; },
    w => { w.jobs["tap-2"].name += "!"; },
    w => { w.jobs["verify-public"].permissions.contents = "write"; },
    w => { w.jobs["verify-public"].steps.at(-1).env.GH_TOKEN = "${{ github.token }}"; },
    w => { w.jobs["verify-staging"].permissions.contents = "read"; },
    w => { delete w.jobs["verify-staging"].steps.at(-1).env.GH_TOKEN; },
    w => { delete w.jobs["verify-public"].if; },
    w => { w.jobs["verify-staging"].if = w.jobs["verify-public"].if; },
    w => { w.jobs["verify-staging"].needs = "tap-1"; },
    w => { w.jobs["tap-2"].needs.pop(); },
    w => { w.jobs["tap-2"].if = "always()"; },
    w => { w.jobs["tap-2"].if = w.jobs["tap-2"].if.replace("'skipped'", "'failure'"); },
    w => { w.jobs["tap-2"].if = w.jobs["tap-2"].if.replace("verify-staging.result == 'success'", "true"); },
    w => { w.jobs["tap-2"].steps.at(-3).env.RECORD = "${{ needs.verify-public.outputs.record }}"; },
    w => { w.jobs["tap-2"].steps.pop(); },
    w => { delete w.jobs.build.steps.at(-1).with["retention-days"]; },
    w => { w.jobs["tap-1"].steps.at(-1).with["retention-days"] = 90; },
    w => { w.jobs.authorize.steps.shift(); },
    w => { w.on.workflow_dispatch = {}; },
    w => { w.concurrency["cancel-in-progress"] = true; },
  ]) {
    const w = parse(source("release"));
    mutate(w);
    assert.throws(() => check("release", w));
  }
  assert.throws(() => parse(source("release") + "\npermissions: {}\n"));
});

test("testEveryActionIsPinnedToAReviewedCommit", () => {
  const ci = parse(source("ci"));
  const checkout = ci.jobs.ci.steps[0];
  const [action, commit] = checkout.uses.split("@");
  assert.equal(action, "actions/checkout");
  assert.match(commit, /^[a-f0-9]{40}$/);
  for (const uses of [
    action + "@v4", action + "@" + "0".repeat(40), action + "@" + commit.slice(0, 7),
    "other/checkout@" + commit, "actions/download-artifact@" + commit,
    "permaevidence/briglia-mac/scripts/other@main",
  ]) {
    checkout.uses = uses;
    assert.throws(() => check("ci", ci), /unreviewed workflow action/);
  }
});

test("testEverySetupNodeUsesTheExactPinnedVersion", () => {
  for (const name of ["ci", "release", "withdraw"]) {
    const workflow = parse(source(name));
    for (const job of Object.values(workflow.jobs)) {
      const setup = job.steps.find(s => s.uses?.startsWith("actions/setup-node@"));
      assert.equal(setup.with["node-version"], nodeVersion);
      for (const version of ["24", "24.x", "lts/*", "26.0.0", undefined]) {
        setup.with["node-version"] = version;
        assert.throws(() => check(name, workflow), /expected Node/);
      }
      setup.with["node-version"] = nodeVersion;
    }
  }
  const ci = parse(source("ci"));
  ci.jobs.ci.steps.splice(1, 1);
  assert.throws(() => check("ci", ci), /set up the pinned Node/);
});

test("testTheCompositeActionUsesThePinnedNode", () => {
  const steps = read("./action.yml").split("\n  steps:\n")[1];
  assert.deepEqual(steps?.split("\n").slice(0, 4), [
    "    - uses: actions/setup-node@49933ea5288caeca8642d1e84afbd3f7d6820020",
    "      with:",
    `        node-version: "${nodeVersion}"`,
    "    - shell: bash",
  ]);
});

test("CI runs on main pushes, pull requests and dispatch with public-only automatic checks", () => {
  const ci = parse(source("ci"));
  assert.deepEqual(ci.on, { push: { branches: ["main"] }, pull_request: {}, workflow_dispatch: {} });
  assert.equal(ci.jobs.ci.if, "vars.CI_AUTORUN == 'true' || github.event_name == 'workflow_dispatch'");
  assert.equal(ci.jobs["check-releases"].if, "github.repository == 'permaevidence/briglia-mac'");
  assert.deepEqual(ci.concurrency, { group: "ci-${{ github.ref }}", "cancel-in-progress": "${{ github.event_name == 'push' }}" });
  for (const change of [
    w => delete w.on.push.branches, w => delete w.on.workflow_dispatch, w => delete w.on.pull_request,
    w => w.concurrency.group = "ci", w => w.concurrency["cancel-in-progress"] = true,
    w => w.jobs.ci.if = "vars.CI_AUTORUN == 'true'", w => delete w.jobs["check-releases"].if,
    w => w.jobs.ci.steps.at(-1).if = "false",
  ]) {
    const w = structuredClone(ci);
    change(w);
    assert.throws(() => check("ci", w));
  }
});

test("testNoSecretIsReachableOutsideItsEnvironment", () => {
  for (const name of ["ci", "release", "withdraw"]) {
    for (const id of Object.keys(parse(source(name)).jobs)) {
      const w = parse(source(name));
      const job = w.jobs[id];
      job.steps[0].env = { LEAK: "${{ secrets['P12_PASSWORD'] }}" };
      assert.throws(() => check(name, w));
    }
  }
  const w = parse(source("release"));
  w.jobs["tap-1"].steps.find(s => s.run).env.P12_PASSWORD = "${{ secrets.PRODUCTION_RELEASE_KEY }}";
  assert.throws(() => check("release", w));
});

test("testAssemblyCopiesBothBreeStillsAndAllSixVideosIntoAppResources", () => {
  const lines = read("../assemble_app.sh").split("\n");
  const app = lines.indexOf("cd $REPO/App");
  const copy = 'cp Resources/bree-{start,typing,return}{,-dark}.mp4 Resources/bree-still{,-dark}.png "$APP/Contents/Resources/"';
  assert(app >= 0 && lines.indexOf(copy) > app);
});

const characters = ["bree", "ginger", "tofu", "domino", "rigatoni", "hugo", "mango", "verdi"];
const characterBytes = file => readFileSync(new URL("../../../App/Resources/" + file, import.meta.url));

test("assembly copies the seven additional sets from fixed names beside Bree", () => {
  const assembly = read("../assemble_app.sh");
  const lines = assembly.split("\n");
  const app = lines.indexOf("cd $REPO/App");
  const bree = lines.findIndex(line => line.startsWith("cp Resources/bree-"));
  assert(app >= 0 && bree > app);
  assert.deepEqual(lines.slice(bree + 1, bree + 4), [
    "for character in " + characters.slice(1).join(" ") + "; do",
    '  cp Resources/${character}-{start,typing,return}{,-dark}.mp4 Resources/${character}-still{,-dark}.png "$APP/Contents/Resources/"',
    "done",
  ]);
  assert.doesNotMatch(assembly, /Resources\/[^\s]*[*?\[]/);
});

// These single-track exports use ordinary 32-bit MP4 boxes. Walk the
// declared bounds so a matching string in compressed data cannot pass.
function movieBox(parent, type) {
  let found;
  for (let offset = 0; offset < parent.length;) {
    assert(offset + 8 <= parent.length, "short box header");
    const size = parent.readUInt32BE(offset);
    assert(size >= 8 && offset + size <= parent.length, "bad box size");
    if (parent.toString("latin1", offset + 4, offset + 8) === type) {
      assert(!found, "duplicate " + type);
      found = parent.subarray(offset + 8, offset + size);
    }
    offset += size;
  }
  assert(found, "missing " + type);
  return found;
}

function checkCharacterHeader(bytes, frames) {
  if (frames === 1) {
    assert.equal(bytes.toString("hex", 0, 16), "89504e470d0a1a0a0000000d49484452");
    assert.equal(bytes.readUInt32BE(16), 288);
    assert.equal(bytes.readUInt32BE(20), 288);
    assert.equal(bytes.subarray(-12).toString("hex"), "0000000049454e44ae426082");
    let data = false;
    for (let offset = 33; offset < bytes.length - 12;) { // after IHDR, before IEND
      const length = bytes.readUInt32BE(offset);
      const type = bytes.toString("latin1", offset + 4, offset + 8);
      assert.notEqual(type, "acTL", "expected a single still");
      if (type === "IDAT" && length > 0) data = true;
      offset += length + 12;
      assert(offset <= bytes.length - 12, "invalid PNG chunk length");
    }
    assert(data, "missing PNG data");
    return;
  }
  assert.equal(bytes.toString("latin1", 4, 12), "ftypisom");
  const media = movieBox(movieBox(movieBox(bytes, "moov"), "trak"), "mdia");
  const header = movieBox(media, "mdhd");
  assert.equal(header[0], 0); // version 0 has 32-bit times
  const table = movieBox(movieBox(media, "minf"), "stbl");
  const sample = movieBox(movieBox(table, "stsd").subarray(8), "avc1");
  assert.equal(sample.readUInt16BE(24), 288);
  assert.equal(sample.readUInt16BE(26), 288);
  const timing = movieBox(table, "stts");
  assert.equal(timing.readUInt32BE(4), 1); // constant frame rate
  assert.equal(timing.readUInt32BE(8), frames);
  const delta = timing.readUInt32BE(12);
  assert(delta > 0);
  assert.equal(header.readUInt32BE(12), 24 * delta);
  assert.equal(header.readUInt32BE(16), frames * delta);
  const sizes = movieBox(table, "stsz");
  assert.equal(sizes.readUInt32BE(8), frames);
  assert.equal(sizes.length, 12 + frames * 4);
  let total = 0;
  for (let i = 0; i < frames; i++) {
    const size = sizes.readUInt32BE(12 + i * 4);
    assert(size > 0);
    total += size;
  }
  assert.equal(movieBox(bytes, "mdat").length, total);
}

test("character headers reject truncated, mislabeled and wrong-sized resources", () => {
  const still = characterBytes("tofu-still-dark.png");
  const clip = characterBytes("ginger-typing.mp4");
  assert.throws(() => checkCharacterHeader(still.subarray(0, 24), 1));
  assert.throws(() => checkCharacterHeader(clip.subarray(0, -1), 88), /bad box size/);
  assert.throws(() => checkCharacterHeader(still, 96));
  assert.throws(() => checkCharacterHeader(clip, 1));
  assert.throws(() => checkCharacterHeader(clip, 96));
  still.writeUInt32BE(287, 16);
  assert.throws(() => checkCharacterHeader(still, 1));
  still.writeUInt32BE(288, 16);
  still.write("acTL", 37);
  assert.throws(() => checkCharacterHeader(still, 1), /expected a single still/);
});

test("testAssemblyIsTheBytesTheLocalSigningSigns", () => {
  const local = read("../build_app.sh"), assembly = read("../assemble_app.sh");
  assert.match(assembly, /shasum -a 256/);
  assert(!/\b(codesign|security|notarytool)\b/.test(assembly));
  assert.equal(local.match(/assemble_app\.sh/g).length, 1);
  assert.match(local, /assemble_app\.sh" "\$FLAVOR" "\$OUT"\nAPP="\$OUT\/\$NAME\.app"\n\nsecurity unlock-keychain/);
  // The microphone belongs to the app alone, and nothing else may be added to either program.
  assert.deepEqual(local.match(/^sign -i .*$/gm), [
    'sign -i $LABEL "$APP/Contents/MacOS/BrigliaHost"', 'sign -i $BUNDLE_ID --entitlements "$RIGHTS/app.plist" "$APP"']);
  assert.deepEqual(local.match(/Add :\S+ \S+ \S+(?=")/g), ["Add :com.apple.security.device.audio-input bool true"]);
  assert(!/swift build|\bcp |strip -/.test(local));
  const ci = read("./build.sh");
  assert(ci.includes("scripts/assemble_app.sh release") && !ci.includes("build_app.sh"));
  for (const flavor of ["lab", "tester", "release", "vm"]) assert(read("../app_flavor.sh").includes(flavor + ")"));
});

const sha = "a".repeat(40), tag = "v1.2.3", login = "permaevidence";
const person = { name: "Perma Evidence SA", email: "permaevidence@protonmail.com" };
const promotion = { sha, author: null, committer: null, commit: { author: { ...person }, committer: { ...person },
  message: "Promote Briglia for Mac " + tag, verification: { verified: false } } };
const base = "c".repeat(40);
const fresh = () => JSON.stringify({ schema: 1, sha, node: nodeVersion, written: new Date().toISOString(),
  rows: Object.fromEntries(fastRows.map(row => [row, "OK"])) });
const candidate = { sha, tag, login, read: fresh };

// The tip has removed the earlier file. Only a full history walk sees it.
function history({ path = "scripts/hostkit_break_test.py", message = "add tests", blob = "test runner",
  mode = "100755", tipBlob = "package", product = "briglia-mac", local = promotion.commit } = {}) {
  const parent = base, oldFile = "d".repeat(40), newFile = "e".repeat(40);
  return (cmd, option, object, tip) => {
    if (cmd === "rev-parse") return option === "HEAD" ? sha : "false";
    if (cmd === "ls-remote") {
      assert.deepEqual([option, object], ["https://github.com/permaevidence/briglia-mac", "refs/heads/main"]);
      return base + "\trefs/heads/main\n";
    }
    if (cmd === "merge-base") {
      assert.deepEqual([option, object, tip], ["--is-ancestor", base, sha]);
      return "";
    }
    if (cmd === "show" && option === "-s") {
      assert.deepEqual([object, tip], ["--format=%an%x00%ae%x00%cn%x00%ce", sha]);
      return [local.author.name, local.author.email, local.committer.name, local.committer.email].join("\0") + "\n";
    }
    if (cmd === "show") return JSON.stringify({ version: "1.2.3", sequence: 2, product });
    if (cmd === "rev-list") return sha + "\n" + parent + "\n";
    if (cmd === "ls-tree") {
      assert.deepEqual([option, object], ["-r", "-z"]);
      if (tip === parent) return mode + " blob " + oldFile + "\t" + path + "\0";
      if (tip === sha) return "100644 blob " + newFile + "\tApp/Package.swift\0";
    }
    if (cmd === "cat-file" && option === "commit") {
      if (object === parent) return "old subject\n\n" + message;
      if (object === sha) return promotion.commit.message;
    }
    if (cmd === "cat-file" && option === "blob") {
      if (object === oldFile) return blob;
      if (object === newFile) return tipBlob;
    }
    throw new Error("unexpected git operation");
  };
}

test("testThePromotionRefusesAnUnreviewedShaAPathOffTheListOrRedCI", async t => {
  let main = promotion;
  const api = await loopback(t, url => url === "/commits/main" ? main : { statusCode: 404 });
  const verify = options => guard({ ...candidate, git: history(options), api });
  assert.deepEqual(await verify(), plan(sha, tag));
  const stage = "staging-v1.2.3";
  main = { ...promotion, commit: { ...promotion.commit, message: "Promote Briglia for Mac " + stage } };
  assert.deepEqual(await guard({ ...candidate, tag: stage, git: history({ product: "briglia-mac-staging" }), api }), plan(sha, stage));
  await assert.rejects(guard({ ...candidate, tag: stage, git: history(), api }), /reviewed stamp/);
  await assert.rejects(verify());
  main = { ...promotion, sha: "b".repeat(40) };
  await assert.rejects(verify(), /private main/);
  main = promotion;
  for (const role of ["author", "committer"]) {
    for (const field of ["name", "email"]) {
      const local = structuredClone(promotion.commit);
      local[role][field] = "wrong";
      await assert.rejects(verify({ local }), /unexpected promotion/);
    }
  }
  for (const path of ["scripts/hostkit_break_test.py", "scripts/startercore_break_test.py", "authority/tools/break-test.mjs",
    "scripts/release/test/planted-bug.mjs", "scripts/release/test/apple.test.mjs", "scripts/release/node-version",
    "scripts/vm/README.md", "scripts/encode_bree_anim.sh", "App/Resources/bree-still.png",
    "App/Resources/mascot-head.png", "App/Resources/ginger-head.png", "App/Resources/verdi-head.png",
    "scripts/matte_bree_dark.py", "App/Resources/bree-still-dark.png", "App/Resources/bree-start-dark.mp4",
    "App/Resources/bree-typing-dark.mp4", "App/Resources/bree-return-dark.mp4",
    "App/Resources/bree-start.mp4", "App/Resources/bree-typing.mp4", "App/Resources/bree-return.mp4"]) {
    assert.deepEqual(await verify({ path }), plan(sha, tag));
  }
  for (const path of ["docs/private.md", ".claude/services.env", "AGENTS.md", "App/Tests/AGENTS.md",
    "App/Sources/node_modules/file.swift", "scripts/other.py", ".github/workflows/other.yml",
    "scripts/vm/test-release-key.private.json", "scripts/vm/key.json", "App/Resources/bree-other.mp4",
    "App/Resources/bree-other-dark.mp4", "App/Resources/bree-start-dark-dark.mp4"]) {
    assert(!allowed(path));
    await assert.rejects(verify({ path }), /off-list/);
  }
  await assert.rejects(verify({ mode: "120000" }), /off-list/);
});

test("all 64 distinct character assets have the expected headers and pass the history scan", async () => {
  const seen = new Set();
  const localPath = /\/(?:Users|home|Desktop|\.cache|private\/tmp)\/|file:\/\/\//i;
  assert.doesNotMatch(read("../assemble_app.sh"), localPath);
  for (const character of characters) {
    for (const suffix of ["", "-dark"]) {
      for (const [segment, frames] of [["still", 1], ["start", 96], ["typing", 88], ["return", 96]]) {
        const file = character + "-" + segment + suffix + (frames === 1 ? ".png" : ".mp4");
        const path = "App/Resources/" + file;
        const bytes = characterBytes(file);
        assert(allowed(path), path);
        assert.doesNotThrow(() => checkCharacterHeader(bytes, frames), file);
        const digest = sha256(bytes);
        assert(!seen.has(digest), "duplicate artwork at " + file);
        seen.add(digest);
        const blob = bytes.toString("utf8");
        assert(!localPath.test(blob), "local path in " + file);
        const git = history({ path, mode: "100644", blob });
        assert.deepEqual(await guard({ ...candidate, git, api: { call: () => promotion } }), plan(sha, tag));
      }
    }
  }
  assert.equal(seen.size, 64);
});

test("character paths reject extra names, variants, nested files and links", async () => {
  const verify = options => guard({ ...candidate, git: history(options), api: { call: () => promotion } });
  for (const character of characters) {
    for (const suffix of ["other.mp4", "start.png", "still.mp4", "still-dark-dark.png", "return-dark-dark.mp4",
      "typing-light.mp4", "typing.MP4", "startxmp4", "stillxpng", "start.mp4.bak", "still-dark.png.json"]) {
      const path = "App/Resources/" + character + "-" + suffix;
      assert(!allowed(path), path);
      await assert.rejects(verify({ path }), /off-list/);
    }
  }
  for (const file of ["fox-start.mp4", "fox-head.png", "ginger-head-dark.png", "Ginger-start.mp4", "mango2-still.png", "sub/tofu-typing.mp4",
    "../verdi-start.mp4", "hugo/still-dark.png", "rigatoni-start.mp4\n"]) {
    assert(!allowed("App/Resources/" + file), file);
  }
  const path = "App/Resources/domino-return-dark.mp4";
  await assert.rejects(verify({ path, mode: "120000" }), /off-list/);
  await assert.rejects(verify({ path, blob: "binary\0" + ["private", "docs"].join("-") }), /forbidden content/);
});

const contractPath = "App/Tests/HostKitTests/Resources/c2_receiver_contract.json";
const contractBlob = "4c1c58e2f842444b2258a8963db39334340fdcf8";
const contractBytes = () => readFileSync(new URL("../../../" + contractPath, import.meta.url));

function verifyContract({ path = contractPath, mode = "100644", id = contractBlob, tipId = contractBlob } = {}) {
  const original = history();
  const git = (cmd, option, object, tip) => {
    if (cmd === "cat-file" && option === "blob" && object === contractBlob) return contractBytes().toString();
    const result = original(cmd, option, object, tip);
    if (cmd !== "ls-tree") return result;
    if (tip === sha) return result + "100644 blob " + tipId + "\t" + contractPath + "\0";
    return result + mode + " blob " + id + "\t" + path + "\0";
  };
  return guard({ ...candidate, git, api: { call: () => promotion } });
}

test("promotion accepts the pinned receiver contract from the checkout", async () => {
  const bytes = contractBytes();
  assert.equal(sha256(bytes), "275d485cc8895237992849410c24265b53f2c5102a1f69906e9500ec7c887bc7");
  assert.equal(createHash("sha1").update("blob " + bytes.length + "\0").update(bytes).digest("hex"), contractBlob);
  assert(allowed(contractPath));
  assert.deepEqual(await verifyContract(), plan(sha, tag));
});

test("promotion checks the receiver contract blob at the tip and before deduplicating history", async () => {
  const wrong = "f".repeat(40);
  await assert.rejects(verifyContract({ tipId: wrong }), /unexpected receiver contract blob/);
  await assert.rejects(verifyContract({ id: wrong }), /unexpected receiver contract blob/);
  // The tip already scanned this blob under App/Package.swift.
  await assert.rejects(verifyContract({ id: "e".repeat(40) }), /unexpected receiver contract blob/);
});

test("promotion rejects receiver contract path variants and symlinks even with the pinned blob", async () => {
  for (const path of [
    contractPath.replace("c2_receiver_contract", "other"),
    contractPath.replace(".json", "_copy.json"), contractPath + ".bak",
    contractPath.replace(".json", ".JSON"), contractPath.replace("c2_", "C2_"),
    contractPath.replace(".json", "xjson"), contractPath.replace("Resources/", "Resources/sub/"),
    contractPath.replace("HostKitTests", "OtherTests"), "App/Resources/c2_receiver_contract.json",
  ]) {
    assert(!allowed(path));
    await assert.rejects(verifyContract({ path }), /off-list/);
  }
  await assert.rejects(verifyContract({ mode: "120000" }), /off-list/);
});

const chatPath = "App/Tests/HostKitTests/Resources/app-chat-contract.jsonl";
const chatBlob = "bc334f45011ccb69c30fbc8bc18f6ec00149f73b";

function verifyChat({ path = chatPath, mode = "100644", id = chatBlob } = {}) {
  const bytes = readFileSync(new URL("../../../" + chatPath, import.meta.url));
  const original = history();
  const git = (cmd, option, object, tip) => {
    if (cmd === "cat-file" && option === "blob" && object === chatBlob) return bytes.toString();
    const result = original(cmd, option, object, tip);
    return cmd === "ls-tree" ? result + mode + " blob " + id + "\t" + path + "\0" : result;
  };
  return guard({ ...candidate, git, api: { call: () => promotion } });
}

test("promotion accepts exactly the shared chat examples of the checkout", async () => {
  const bytes = readFileSync(new URL("../../../" + chatPath, import.meta.url));
  assert.equal(createHash("sha1").update("blob " + bytes.length + "\0").update(bytes).digest("hex"), chatBlob);
  assert.deepEqual(await verifyChat(), plan(sha, tag));
  // Neither other bytes nor the bytes of the other example file.
  for (const id of ["f".repeat(40), "e".repeat(40), contractBlob]) {
    await assert.rejects(verifyChat({ id }), /unexpected receiver contract blob/);
  }
  for (const path of [chatPath.replace("app-chat", "other"), chatPath + ".bak", chatPath.replace(".jsonl", ".json"),
    chatPath.replace("Resources/", "Resources/sub/"), "App/Resources/app-chat-contract.jsonl"]) {
    assert(!allowed(path), path);
    await assert.rejects(verifyChat({ path }), /off-list/);
  }
  await assert.rejects(verifyChat({ mode: "120000" }), /off-list/);
});

test("testNoWorkflowPathPublishesStaging", async t => {
  const api = await loopback(t, () => promotion);
  const path = ".github/workflows/release.yml";
  const verify = blob => guard({ ...candidate, git: history({ path, blob }), api });
  const text = source("release");
  assert.deepEqual(await verify(text), plan(sha, tag));
  for (const [from, to] of [
    ["step.mjs stage --execute", "step.mjs publish --execute"],
    ["step.mjs stage --execute", "step.mjs latest --execute"],
    ["startsWith(github.ref, 'refs/tags/v')\",\"id\"", "startsWith(github.ref, 'refs/tags/staging-v')\",\"id\""],
    ["startsWith(github.ref, 'refs/tags/v')\",\"id\"", "true\",\"id\""],
    ["secrets.STAGING_RELEASE_KEY", "secrets.PRODUCTION_RELEASE_KEY"],
    ["step.mjs candidate --execute", "step.mjs publish --execute"],
  ]) {
    const changed = text.replace(from, to);
    assert.notEqual(changed, text);
    assert.throws(() => check("release", parse(changed)));
    await assert.rejects(verify(changed), /unsafe workflow in history/);
  }
  for (const [name, id] of [["release", "authorize"], ["release", "publish-candidate"], ["release", "verify-staging"],
    ["release", "tap-2"], ["ci", "check-releases"], ["withdraw", "withdraw"]]) {
    const w = parse(source(name));
    const job = w.jobs[id];
    const scan = job.steps.find(s => s.run === "node scripts/release/check_releases.mjs --check");
    assert(scan);
    if (name === "ci") assert.deepEqual(job.permissions, { contents: "read" });
    job.steps.splice(job.steps.indexOf(scan), 1);
    assert.throws(() => check(name, w));
  }
});

test("historical workflows need staging safety while the tip needs the full current graph", () => {
  const checkBlob = (name, text, tip = false) =>
    checkHistoryWorkflow(".github/workflows/" + name + ".yml", text, tip, "old");
  const tagged = source("release").replace(/actions\/checkout@[a-f0-9]{40}/, "actions/checkout@v4");
  checkBlob("release", tagged);
  assert.throws(() => checkBlob("release", tagged, true));
  const old = source("release").replaceAll("macos-15", "macos-14");
  checkBlob("release", old);
  assert.throws(() => checkBlob("release", old, true));
  const unsafe = old.replace("step.mjs stage", "step.mjs publish");
  assert.throws(() => checkBlob("release", unsafe));
  for (const trigger of ['"push"', '["pull_request","push"]', '{"push":{}}', '{"push":{"tags":["*"]}}']) {
    assert.throws(() => checkBlob("release", unsafe.replace(/^on: .*$/m, "on: " + trigger)));
  }
  checkBlob("release", unsafe.replace('["v*","staging-v*"]', '["v*"]'));
  checkBlob("ci", source("ci").replace("CI_AUTORUN", "OLD_SETTING"));
  const withdraw = source("withdraw").replace("macos-15", "macos-14");
  checkBlob("withdraw", withdraw);
  assert.throws(() => checkBlob("withdraw", withdraw.replace("refs/tags/v", "refs/tags/staging-v")));
});

test("promotion refuses forbidden messages and deleted blobs even with a clean tip", async () => {
  const api = { call: () => assert.fail("history must be checked before calling GitHub") };
  const verify = options => guard({ ...candidate, git: history(options), api });
  for (const text of [
    ["CoDeX", "review"].join(" "), ["private", "docs"].join("-"),
    [10, 0, 0, 7].join("."), [172, 31, 0, 7].join("."), [192, 168, 0, 7].join("."),
    ["fd00", "", "7"].join(":"), ["-----BEGIN", "EC PRIVATE KEY-----"].join(" "),
    "ghp_" + "x".repeat(36), "github_pat_" + "x".repeat(82), "sk-" + "x".repeat(48),
    "CLOUDFLARE_API_TOKEN=" + "x".repeat(40), "Bearer " + "x".repeat(32),
  ]) {
    for (const options of [{ message: text }, { blob: "binary\0" + text }, { tipBlob: text }]) {
      await assert.rejects(verify(options), error =>
        error.message.includes("forbidden content") && !error.message.includes(text));
    }
  }
});

test("testThePromotionPushesOnlyMainAndTheTagAndOnlyWithPush", () => {
  assert.deepEqual(promotionMode([]), { execute: false, tagOnly: false, confidential: false });
  assert.deepEqual(promotionMode(["--confidential"]), { execute: false, tagOnly: false, confidential: true });
  assert.deepEqual(promotionMode(["--push"]), { execute: true, tagOnly: false, confidential: false });
  assert.deepEqual(promotionMode(["--tag-only"]), { execute: true, tagOnly: true, confidential: false });
  assert.deepEqual(promotionMode(["--tag-only", "--confidential"]), { execute: true, tagOnly: true, confidential: true });
  for (const flags of [["--push", "--tag-only"], ["--push", "--push"], ["--force"]]) {
    assert.throws(() => promotionMode(flags));
  }
  const push = ["push", "--no-follow-tags", "https://github.com/permaevidence/briglia-mac.git"];
  assert.deepEqual(plan(sha, tag), { main: [...push, sha + ":refs/heads/main"], tag: [...push, sha + ":refs/tags/v1.2.3"] });
  for (const bad of ["--all", "v1.2.3:refs/heads/dev", "main"]) assert.throws(() => plan(sha, bad));
  assert.throws(() => plan("abcd", tag));
  const script = fileURLToPath(new URL("../promote.sh", import.meta.url));
  const result = execFileSync(script, [sha, tag], { encoding: "utf8", env: { PATH: process.env.PATH } });
  assert.match(result, /^Would verify/);
  assert.match(result, /\nWould verify protections and ruleset bypass actors with OWNER_READ_TOKEN before git push /);
  assert(!result.includes("--all"));
});

const settings = { MATTEO: "matteoiannius-beep", PROMOTER: login };
const actor = { actor_type: "RepositoryRole", actor_id: 5, bypass_mode: "always" };
const fixtureSettings = {
  tags: { id: 1, target: "tag", enforcement: "active", name: "release tags v*",
    conditions: { ref_name: { include: ["refs/tags/v*", "refs/tags/staging-v*"], exclude: [] } },
    bypass_actors: [actor], rules: ["creation", "update", "deletion"].map(type => ({ type })) },
  main: { id: 2, target: "branch", enforcement: "active", name: "main",
    conditions: { ref_name: { include: ["refs/heads/main"], exclude: [] } },
    bypass_actors: [], rules: ["deletion", "non_fast_forward"].map(type => ({ type })) },
  policies: { total_count: 2, branch_policies: [{ type: "tag", name: "v*" }, { type: "tag", name: "staging-v*" }] },
  rules: [{ type: "required_reviewers", prevent_self_review: true,
    reviewers: [{ type: "User", reviewer: { login: settings.MATTEO, id: 338251426 } }] }],
  bypass: false, last: promotion,
};

function protectionResponse(data, path) {
  if (path === "") return { default_branch: data.defaultBranch };
  if (path.endsWith("deployment-branch-policies")) return data.policies;
  if (path.startsWith("/environments/")) return {
    can_admins_bypass: data.bypass,
    deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
    protection_rules: path.endsWith("mac-publish") ? (data.automatic ?? []) : data.rules,
  };
  const sets = [data.tags, data.main].filter(Boolean);
  if (path === "/rulesets") return data.repeat ? [...sets, ...sets] : sets;
  if (path.startsWith("/rulesets/")) return sets.find(s => path === "/rulesets/" + s.id);
  if (path === "/commits") return [data.last];
  throw new Error("unexpected request");
}

async function protectionChecks(t, log) {
  let data;
  const api = await loopback(t, path => protectionResponse(data, path));
  return (change = () => {}, identities = settings) => {
    data = structuredClone(fixtureSettings);
    change(data);
    return protections(api, identities, { log });
  };
}

test("testTheReleaseCheckAcceptsHiddenBypassActorsAndSaysSo", async t => {
  const lines = [];
  const verify = await protectionChecks(t, line => lines.push(line));
  const hide = d => {
    delete d.tags.bypass_actors;
    delete d.main.bypass_actors;
  };
  await verify();
  assert.deepEqual(lines, []);
  await verify(d => { hide(d); d.repeat = true; });
  assert.deepEqual(lines, ["release tags v*", "main"].map(name =>
    `Bypass actors of ruleset "${name}" are not visible to this job's token; ` +
    "the promotion guard verified them with the owner's token before the tag was pushed."));
  await assert.rejects(verify(d => {
    delete d.main.bypass_actors;
    d.tags.bypass_actors[0].actor_id = 4;
  }), /tag protections/);
  await assert.rejects(verify(d => {
    delete d.tags.bypass_actors;
    d.main.bypass_actors.push(actor);
  }), /main protections/);
  for (const hidden of [false, true]) {
    for (const [change, error] of [
      [d => d.tags.rules.pop(), /tag protections/],
      [d => d.tags.conditions.ref_name.include.pop(), /tag protections/],
      [d => d.main.rules.pop(), /main protections/],
      [d => d.main.conditions.ref_name.include.pop(), /main protections/],
    ]) await assert.rejects(verify(d => { if (hidden) hide(d); change(d); }), error);
  }
});

test("testTheProtectionsCheckFailsOnAnyMissingReviewerBypassOrTagRule", async t => {
  const verify = await protectionChecks(t);
  await verify();
  for (const change of [
    d => d.rules = [], d => d.rules.push(d.rules[0]), d => d.automatic = d.rules,
    d => d.bypass = true, d => d.tags = null, d => d.last.commit.message = "not a promotion",
  ]) await assert.rejects(verify(change));
});

test("only Matteo's pinned phone account can review and self-review is forbidden", async t => {
  const verify = await protectionChecks(t);
  const reviewer = d => d.rules[0].reviewers[0];
  await verify();
  await assert.rejects(verify(d => reviewer(d).reviewer.login = settings.PROMOTER));
  await assert.rejects(verify(d => reviewer(d).reviewer.login = login, { ...settings, MATTEO: login }));
  await assert.rejects(verify(undefined, { ...settings, PROMOTER: settings.MATTEO }));
  await assert.rejects(verify(d => reviewer(d).reviewer.login = "other", { ...settings, MATTEO: "other" }));
  for (const change of [
    d => reviewer(d).reviewer.id++, d => reviewer(d).type = "Team",
    d => d.rules[0].prevent_self_review = false, d => delete d.rules[0].prevent_self_review,
    d => d.rules[0].reviewers.push(reviewer(d)), d => d.rules[0].reviewers = [],
  ]) await assert.rejects(verify(change));
});

test("unlinked author and committer must both carry the reviewed Git identity", async t => {
  const verify = await protectionChecks(t);
  await verify();
  for (const key of ["name", "email"]) {
    for (const roles of [["author"], ["committer"], ["author", "committer"]]) {
      await assert.rejects(verify(d => {
        for (const role of roles) d.last.commit[role][key] = "different";
      }), /unexpected promotion/);
    }
  }
});

test("only the pinned parentless publication counts without the promotion message", async t => {
  const verify = await protectionChecks(t);
  const root = d => {
    d.last.sha = "adafa6a6398721eb092aa0868ca2641e0ad20d1f";
    d.last.parents = [];
    d.last.commit.message = "Briglia for Mac: source available to inspect (Business Source License 1.1)";
  };
  await verify(root);
  for (const change of [d => d.last.sha = sha, d => d.last.parents.push({ sha }), d => delete d.last.parents,
    d => d.last.commit.author.name = "different", d => d.last.commit.committer.email = "different"]) {
    await assert.rejects(verify(d => { root(d); change(d); }));
  }
});

test("testTheProtectionsCheckWantsTheAdminRoleBypassAndNoApp", async t => {
  const verify = await protectionChecks(t);
  await verify();
  await verify(d => d.last.commit.message = "Promote Briglia for Mac staging-v1.2.3");
  await assert.rejects(verify(undefined, { ...settings, PROMOTER: "other" }));
  await assert.rejects(verify(undefined, { ...settings, MATTEO: "other" }));
  for (const actors of [null, [], [actor, actor], [{ ...actor, actor_type: "Integration" }],
    [{ ...actor, actor_id: 4 }], [{ ...actor, bypass_mode: "pull_request" }]]) {
    await assert.rejects(verify(d => d.tags.bypass_actors = actors), /tag protections/);
  }
  for (const change of [
    d => d.tags.enforcement = "disabled", d => d.tags.target = "branch",
    d => d.tags.conditions.ref_name.include.shift(), d => d.tags.conditions.ref_name.include.pop(),
    d => d.tags.conditions.ref_name.exclude.push("refs/tags/v1*"),
    ...[0, 1, 2].map(i => d => d.tags.rules.splice(i, 1)),
  ]) await assert.rejects(verify(change), /tag protections/);
});

test("testTheMainRulesetIsRequired", async t => {
  const verify = await protectionChecks(t);
  await verify();
  const defaultBranch = name => d => {
    d.main.conditions.ref_name.include = ["~DEFAULT_BRANCH"];
    d.defaultBranch = name;
  };
  await verify(defaultBranch("main"));
  for (const change of [
    defaultBranch("other"), d => d.main.name = "other",
    d => d.main = null, d => d.main.enforcement = "evaluate", d => d.main.target = "tag",
    d => d.main.conditions.ref_name.include = ["refs/heads/other"],
    d => d.main.conditions.ref_name.exclude.push("refs/heads/main"),
    d => d.main.bypass_actors.push(actor), d => d.main.bypass_actors = null,
    d => d.main.rules.pop(), d => d.main.rules.shift(),
  ]) await assert.rejects(verify(change), /main protections/);
});

test("testTheEnvironmentsAllowStagingAndReleaseTagsOnly", async t => {
  const verify = await protectionChecks(t);
  await verify(d => d.policies.branch_policies.reverse());
  for (const change of [
    d => d.policies.total_count++, d => d.policies.branch_policies.pop(), d => d.policies.branch_policies.shift(),
    d => d.policies.branch_policies[0].type = "branch", d => d.policies.branch_policies[1].type = "branch",
    d => d.policies.branch_policies[1].name = "*", d => d.policies.branch_policies.push({ type: "tag", name: "evil*" }),
  ]) await assert.rejects(verify(change));
});

test("owner-steps prints only the ordered README checklist", () => {
  const script = fileURLToPath(new URL("../step.mjs", import.meta.url));
  const output = execFileSync(process.execPath, [script, "owner-steps"], {
    encoding: "utf8", env: { PATH: process.env.PATH },
  });
  const section = read("./README.md").split("## Owner setup\n")[1].split("\n## Operator details")[0];
  const lines = section.trim().split("\n\n").at(-1).split("\n");
  assert.equal(output, lines.join("\n") + "\n");
  assert(lines[1].includes("no App: the owner account promotes through the guarded script; rulesets as listed"));
  assert.equal(lines[2], "3. **GitHub.** Set `PROMOTER` to `permaevidence` and `MATTEO` to `matteoiannius-beep`, " +
    "Matteo’s phone-only account (id 338251426), never signed in on this Mac. Require that one reviewer on " +
    "`tap-1-apple-signing` and `tap-2-publish-release` with prevent self-review on. Keyless `mac-publish` has no reviewer. " +
    "Turn admin bypass off and allow only `v*` and `staging-v*` tags on all three environments. Remove the environments and variables to undo.");
  assert.equal(lines[7], "8. **GitHub.** Set `CI_AUTORUN=true` only on the public repository `permaevidence/briglia-mac`. " +
    "Leave it unset on `permaevidence/briglia-mac-private`. Remove the public variable to stop automatic tests.");
  for (const line of lines.slice(1, 3)) assert(line.includes("`v*` and `staging-v*`"));
  const topics = ["briglia-mac-private", "role 5, always", "mac-publish", "keys-only state",
    "P12_BASE64", "STAGING_RELEASE_KEY", "after B8 acceptance", "CI_AUTORUN=true"];
  assert.equal(lines.length, topics.length);
  topics.forEach((topic, index) => {
    assert(lines[index].startsWith((index + 1) + ". ") && lines[index].includes(topic));
  });
});

test("testDeployPrintsOnlyWithoutTheFlagAndNeverPrintsAKey", () => {
  const script = fileURLToPath(new URL("../../../authority/tools/deploy.sh", import.meta.url));
  const result = execFileSync(script, ["briglia-mac-staging"], {
    encoding: "utf8", env: { PATH: process.env.PATH, HOME: "/nonexistent", ANSWER_KEY: "test-only-canary" },
  });
  assert.match(result, /^Would verify/);
  assert(!/canary|PRIVATE KEY|[a-f0-9]{64}/.test(result));
  const src = read("../../authority/tools/deploy.mjs");
  assert(src.includes('["secret", "put", "ANSWER_KEY"], JSON.stringify(jwk)'));
  assert(!src.match(/writeFileSync\([^\n]*(jwk|privateKey)/));
});

test("testDeployReadsWranglerOutputAndKeepsItsLogOffDisk", () => {
  const src = read("../../authority/tools/deploy.mjs");
  assert(src.includes('WRANGLER_LOG: "log", WRANGLER_LOG_PATH: quietLog()'));
  assert(src.includes('symlinkSync("/dev/null", join(dir, "wrangler.log"))'));
  assert(!/WRANGLER_LOG: "(error|none|warn)"|WRANGLER_LOG_PATH: "/.test(src));
});

// Both remotes, the clock and Git are stand-ins. No real process or account is used.
function rehearsal({ tagOnly = false, confidential = false, publicHead = tagOnly ? sha : base,
  publicRun = {}, manualRun = {}, moved = false, ancestor = true, skipped = false,
  read = fresh, local, publicApi, owner = fixtureSettings, matteo = settings.MATTEO } = {}) {
  const events = [], pushes = [];
  let time = 0, polls = 0;
  const localGit = history({ local });
  function git(...args) {
    if (args[0] === "ls-remote") {
      localGit(...args);
      events.push("read main");
      return (polls && moved ? base : publicHead) + "\trefs/heads/main\n";
    }
    if (args[0] === "merge-base") {
      assert.deepEqual(args, ["merge-base", "--is-ancestor", publicHead, sha]);
      if (!ancestor) throw new Error("not an ancestor");
      return "";
    }
    if (args[0] === "push") {
      const ref = args.at(-1) === sha + ":refs/heads/main" ? "main" : "tag";
      assert.deepEqual(args, plan(sha, tag)[ref]);
      pushes.push(ref);
      events.push(ref);
      if (ref === "main") publicHead = sha;
      return "";
    }
    return localGit(...args);
  }
  function remote(isPublic) {
    return { async call(path) {
      if (path === "/commits/main") {
        assert.equal(isPublic, tagOnly);
        return promotion;
      }
      const event = isPublic ? "push" : "workflow_dispatch";
      if (path === "/actions/runs/10/jobs?filter=latest") {
        return { jobs: [{ name: "ci", conclusion: skipped ? "skipped" : "success" },
          { name: "check-releases", conclusion: isPublic ? "success" : "skipped" }] };
      }
      assert.equal(path, "/actions/workflows/ci.yml/runs?event=" + event +
        (isPublic ? "&branch=main" : "") + "&head_sha=" + sha + "&per_page=1");
      events.push(event);
      if (isPublic && ++polls === 1) return { workflow_runs: [] };
      const result = isPublic ? publicRun : manualRun;
      return { workflow_runs: result === null ? [] : [{ id: 10, event, head_branch: "main", head_sha: sha,
        status: "completed", conclusion: "success", ...result }] };
    } };
  }
  const ownerApi = { call(path) {
    if (path.startsWith("/rulesets?")) events.push("owner protections");
    return protectionResponse(owner, path.split("?")[0]);
  } };
  const run = () => promote({ ...candidate, git, api: remote(false), publicApi: publicApi ?? remote(true), ownerApi, matteo,
    tagOnly, confidential, read, now: () => time, sleep: async ms => { events.push("wait"); time += ms; } });
  return { run, events, pushes, elapsed: () => time };
}

test("testTheGuardRefusesATagUnlessTheOwnerSeesExactlyTheAdminBypass", async () => {
  const hidden = /the owner token cannot read the ruleset's bypass actors/;
  for (const tagOnly of [false, true]) {
    for (const [change, error] of [
      [d => delete d.tags.bypass_actors, hidden],
      [d => delete d.main.bypass_actors, hidden],
      [d => d.tags.bypass_actors.push({ ...actor, actor_id: 4 }), /tag protections/],
      [d => d.tags.bypass_actors = [], /tag protections/],
      [d => d.tags.bypass_actors[0].actor_type = "Integration", /tag protections/],
      [d => d.tags.bypass_actors[0].actor_id = 4, /tag protections/],
      [d => d.tags.bypass_actors[0].bypass_mode = "pull_request", /tag protections/],
      [d => d.main.bypass_actors.push(actor), /main protections/],
    ]) {
      const owner = structuredClone(fixtureSettings);
      change(owner);
      const attempt = rehearsal({ tagOnly, owner });
      await assert.rejects(attempt.run(), error);
      assert.deepEqual(attempt.pushes, tagOnly ? [] : ["main"]);
    }
    const wrongReviewer = rehearsal({ tagOnly, matteo: "other" });
    await assert.rejects(wrongReviewer.run(), assert.AssertionError);
    assert.deepEqual(wrongReviewer.pushes, tagOnly ? [] : ["main"]);
  }
});

test("promotion pushes main alone, waits for public push CI, then checks main and pushes only the tag", async () => {
  const attempt = rehearsal();
  await attempt.run();
  assert.equal(attempt.elapsed(), 120000);
  assert.deepEqual(attempt.events, ["read main", "main", "push", "wait", "push", "read main", "owner protections", "tag"]);
  for (const options of [{ moved: true }, { skipped: true }, { publicRun: { conclusion: "failure" } },
    { publicRun: { head_branch: "other" } }, { publicRun: { event: "workflow_dispatch" } },
    { publicRun: { head_sha: base } }]) {
    const failed = rehearsal(options);
    await assert.rejects(failed.run());
    assert.deepEqual(failed.pushes, ["main"]);
  }
  const pending = rehearsal({ publicRun: { status: "in_progress" } });
  await assert.rejects(pending.run(), /timed out/);
  assert.equal(pending.elapsed(), 90 * 60 * 1000);
  assert.deepEqual(pending.pushes, ["main"]);
});

async function publicResponses(t, ...replies) {
  const reads = [];
  const server = await loopback(t, (path, params, req) => {
    assert.equal(req.method, "GET");
    assert.equal(req.headers.authorization, undefined);
    reads.push(req.url);
    assert(replies.length, "unexpected retry");
    return replies.shift();
  });
  const publicApi = github({ api: server.base, token: null });
  return { ...rehearsal({ publicApi }), reads };
}

test("rate-limited public CI retries the same anonymous run and jobs reads before tagging", async t => {
  const attempt = await publicResponses(t,
    { workflow_runs: [] },
    { statusCode: 403, headers: { "x-ratelimit-remaining": "0", "x-ratelimit-reset": "300" } },
    { workflow_runs: [{ id: 10, event: "push", head_branch: "main", head_sha: sha,
      status: "completed", conclusion: "success" }] },
    { statusCode: 429, headers: { "retry-after": "15" } },
    { jobs: ["ci", "check-releases"].map(name => ({ name, conclusion: "success" })) });
  await attempt.run();
  const runs = attempt.reads[0], jobs = attempt.reads.at(-1);
  assert.match(runs, /\/actions\/workflows\/ci\.yml\/runs\?/);
  assert.match(jobs, /\/actions\/runs\/10\/jobs\?/);
  assert.deepEqual(attempt.reads, [runs, runs, runs, jobs, jobs]);
  // The first poll interval counts toward the absolute reset, then Retry-After is relative.
  assert.equal(attempt.elapsed(), 301000 + 16000);
  assert.deepEqual(attempt.pushes, ["main", "tag"]);
});

test("a public CI rate limit past the deadline times out without retrying or tagging", async t => {
  const attempt = await publicResponses(t,
    { statusCode: 403, headers: { "x-ratelimit-remaining": "0", "x-ratelimit-reset": "6000" } });
  await assert.rejects(attempt.run(), /public CI timed out/);
  assert.equal(attempt.elapsed(), 90 * 60 * 1000);
  assert.equal(attempt.reads.length, 1);
  assert.deepEqual(attempt.pushes, ["main"]);
});

test("an ordinary public CI 403 fails immediately even with a reset header", async t => {
  const attempt = await publicResponses(t,
    { statusCode: 403, headers: { "x-ratelimit-remaining": "42", "x-ratelimit-reset": "300" } });
  await assert.rejects(attempt.run(), /returned 403/);
  assert.equal(attempt.elapsed(), 0);
  assert.equal(attempt.reads.length, 1);
  assert.deepEqual(attempt.pushes, ["main"]);
});

test("ancestry, local identity and record failures stop promotion before either push", async () => {
  for (const options of [{ ancestor: false }, { local: { ...promotion.commit, author: { ...person, name: "wrong" } } },
    { read: () => { throw new Error("no record"); } }, { read: () => "{}" }]) {
    const attempt = rehearsal(options);
    await assert.rejects(attempt.run());
    assert.deepEqual(attempt.pushes, []);
  }
});

test("tag-only resumes on the promoted SHA with a fresh record and no main push", async () => {
  const resumed = rehearsal({ tagOnly: true });
  await resumed.run();
  assert.deepEqual(resumed.events, ["read main", "push", "wait", "push", "read main", "owner protections", "tag"]);
  for (const options of [{ publicHead: base }, { moved: true }, { publicRun: { conclusion: "failure" } },
    { read: () => JSON.stringify({ ...JSON.parse(fresh()), written: new Date(0).toISOString() }) }]) {
    const failed = rehearsal({ tagOnly: true, ...options });
    await assert.rejects(failed.run());
    assert.deepEqual(failed.pushes, []);
  }
});

test("confidential promotion and resume require the record, manual private CI and public push CI", async () => {
  for (const tagOnly of [false, true]) {
    const options = { tagOnly, confidential: true };
    const success = rehearsal(options);
    await success.run();
    assert.deepEqual(success.events, ["read main", "workflow_dispatch", ...(tagOnly ? [] : ["main"]),
      "push", "wait", "push", "read main", "owner protections", "tag"]);
    for (const bad of [{ read: () => "" }, { manualRun: null }, { manualRun: { event: "push" } },
      { manualRun: { status: "queued" } }, { manualRun: { head_sha: base } }, { manualRun: { conclusion: "failure" } }]) {
      const attempt = rehearsal({ ...options, ...bad });
      await assert.rejects(attempt.run());
      assert.deepEqual(attempt.pushes, []);
    }
    const failed = rehearsal({ ...options, publicRun: { conclusion: "failure" } });
    await assert.rejects(failed.run());
    assert.deepEqual(failed.pushes, tagOnly ? [] : ["main"]);
  }
});

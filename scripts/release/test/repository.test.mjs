import assert from "node:assert/strict";
import { test } from "node:test";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { parse, check, source } from "../check_workflows.mjs";
import { read } from "../config.mjs";
import { guard, plan, allowed } from "../promote.mjs";
import { protections } from "../protections.mjs";
import { loopback } from "./helpers.mjs";

test("testTheWorkflowGraphEnvironmentsPermissionsAndTapNamesAreExactlyTheDesigns", () => {
  for (const name of ["ci", "release", "withdraw"]) check(name, parse(source(name)));
  for (const mutate of [
    w => { w.jobs.build.needs = []; },
    w => { w.jobs["tap-1"].environment = "other"; },
    w => { w.jobs["tap-2"].name += "!"; },
    w => { w.jobs["verify-public"].permissions.contents = "write"; },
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

test("testNoSecretIsReachableOutsideItsEnvironment", () => {
  for (const name of ["ci", "release", "withdraw"]) {
    const w = parse(source(name));
    for (const job of Object.values(w.jobs)) {
      job.steps[0].env = { LEAK: "${{ secrets['P12_PASSWORD'] }}" };
      assert.throws(() => check(name, w));
      delete job.steps[0].env;
    }
  }
  const w = parse(source("release"));
  w.jobs["tap-1"].steps.find(s => s.run).env.P12_PASSWORD = "${{ secrets.PRODUCTION_RELEASE_KEY }}";
  assert.throws(() => check("release", w));
});

test("testAssemblyIsTheBytesTheLocalSigningSigns", () => {
  const local = read("../build_app.sh"), assembly = read("../assemble_app.sh");
  assert.match(assembly, /shasum -a 256/);
  assert(!/\b(codesign|security|notarytool)\b/.test(assembly));
  assert.equal(local.match(/assemble_app\.sh/g).length, 1);
  assert.match(local, /assemble_app\.sh" "\$FLAVOR" "\$OUT"\nAPP="\$OUT\/\$NAME\.app"\n\nsecurity unlock-keychain/);
  assert.match(local, /sign -i \$LABEL "\$APP\/Contents\/MacOS\/BrigliaHost"\nsign -i \$BUNDLE_ID "\$APP"/);
  assert(!/swift build|\bcp |strip -/.test(local));
  const ci = read("./build.sh");
  assert(ci.includes("scripts/assemble_app.sh release") && !ci.includes("build_app.sh"));
  for (const flavor of ["lab", "tester", "release", "vm"]) assert(read("../app_flavor.sh").includes(flavor + ")"));
});

const sha = "a".repeat(40), tag = "v1.2.3", login = "test-promoter";
const promotion = { sha, committer: { login }, commit: { message: "Promote Briglia for Mac " + tag, verification: { verified: true } } };

// The tip has removed the earlier file. Only a full history walk sees it.
function history({ path = "scripts/hostkit_break_test.py", message = "add tests", blob = "test runner",
  mode = "100755", tipBlob = "package" } = {}) {
  const parent = "c".repeat(40), oldFile = "d".repeat(40), newFile = "e".repeat(40);
  return (cmd, option, object, tip) => {
    if (cmd === "rev-parse") return option === "HEAD" ? sha : "false";
    if (cmd === "merge-base") {
      assert.deepEqual([option, object, tip], ["--is-ancestor", sha, sha]);
      return "";
    }
    if (cmd === "show") return '{"version":"1.2.3"}';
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
  let main = promotion, conclusion = "success";
  const api = await loopback(t, url => url === "/commits/main" ? main : { workflow_runs: [
    { head_sha: sha, head_branch: "main", event: "push", status: "completed", conclusion },
  ] });
  const verify = options => guard({ sha, tag, login, git: history(options), api });
  assert.deepEqual(await verify(), plan(sha, tag));
  main = { ...promotion, sha: "b".repeat(40) };
  await assert.rejects(verify(), /private main/);
  main = promotion;
  conclusion = "failure";
  await assert.rejects(verify(), /green/);
  conclusion = "success";
  for (const path of ["scripts/hostkit_break_test.py", "scripts/startercore_break_test.py", "authority/tools/break-test.mjs",
    "scripts/release/test/planted-bug.mjs", "scripts/release/test/apple.test.mjs"]) {
    assert.deepEqual(await verify({ path }), plan(sha, tag));
  }
  for (const path of ["docs/private.md", ".claude/services.env", "AGENTS.md", "App/Tests/AGENTS.md",
    "App/Sources/node_modules/file.swift", "scripts/other.py", ".github/workflows/other.yml"]) {
    assert(!allowed(path));
    await assert.rejects(verify({ path }), /off-list/);
  }
  await assert.rejects(verify({ mode: "120000" }), /off-list/);
});

test("promotion refuses forbidden messages and deleted blobs even with a clean tip", async () => {
  const api = { call: () => assert.fail("history must be checked before calling GitHub") };
  const verify = options => guard({ sha, tag, login, git: history(options), api });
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
  assert.deepEqual(plan(sha, tag), ["push", "--atomic", "--no-follow-tags", "https://github.com/permaevidence/briglia-mac.git",
    sha + ":refs/heads/main", sha + ":refs/tags/v1.2.3"]);
  for (const bad of ["--all", "v1.2.3:refs/heads/dev", "main"]) assert.throws(() => plan(sha, bad));
  assert.throws(() => plan("abcd", tag));
  const script = fileURLToPath(new URL("../promote.sh", import.meta.url));
  const result = execFileSync(script, [sha, tag], { encoding: "utf8", env: { PATH: process.env.PATH } });
  assert.match(result, /^Would verify/);
  assert(!result.includes("--all"));
});

test("testTheProtectionsCheckFailsOnAnyMissingReviewerBypassOrTagRule", async t => {
  const settings = { MATTEO: "test-owner", PROMOTER: login, PROMOTION_APP_ID: "23" };
  let fault;
  const api = await loopback(t, path => {
    if (path.endsWith("deployment-branch-policies")) return { total_count: 1,
      branch_policies: [{ type: fault === "branch" ? "branch" : "tag", name: fault === "pattern" ? "*" : "v*" }] };
    if (path.startsWith("/environments/")) return {
      can_admins_bypass: fault === "bypass",
      deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
      protection_rules: path.endsWith("mac-publish") || fault === "missing" ? [] : [
        { type: "required_reviewers", reviewers: [{ type: "User", reviewer: { login: fault === "other" ? "other" : settings.MATTEO } }] },
      ],
    };
    if (path === "/rulesets") return fault === "unprotected" ? [] : [{ id: 1, target: "tag", enforcement: "active" }];
    if (path === "/rulesets/1") return { target: "tag", enforcement: "active", conditions: {
      ref_name: { include: ["refs/tags/v*"], exclude: [] } }, bypass_actors: [{ actor_type: "Integration", actor_id: 23 }],
      rules: ["creation", "update", "deletion"].map(type => ({ type })) };
    if (path === "/commits") return fault === "workflow" ? [] : [promotion];
    throw new Error("unexpected request");
  });
  await protections(api, settings);
  for (fault of ["missing", "other", "branch", "pattern", "bypass", "unprotected", "workflow"]) {
    await assert.rejects(protections(api, settings));
  }
});

test("owner-steps prints only the ordered README checklist", () => {
  const script = fileURLToPath(new URL("../step.mjs", import.meta.url));
  const output = execFileSync(process.execPath, [script, "owner-steps"], {
    encoding: "utf8", env: { PATH: process.env.PATH },
  });
  const section = read("./README.md").split("## Owner setup\n")[1].split("\n## Operator details")[0];
  const lines = section.trim().split("\n\n").at(-1).split("\n");
  assert.equal(output, lines.join("\n") + "\n");
  const topics = ["briglia-mac-private", "promotion App", "mac-publish", "keys-only state",
    "P12_BASE64", "STAGING_RELEASE_KEY", "after B8 acceptance"];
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

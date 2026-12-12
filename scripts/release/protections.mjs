import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { github } from "./github.mjs";
import { repo } from "./config.mjs";

export const workflows = ["ci", "release", "withdraw"].map(name => ".github/workflows/" + name + ".yml");

export function promoted(commit, login) {
  assert(login && commit.committer?.login === login, "unexpected promotion committer");
  assert.equal(commit.commit.verification?.verified, true, "promotion must be signed");
  assert.match(commit.commit.message, /^Promote Briglia for Mac v\d{1,5}\.\d{1,5}\.\d{1,5}(\n|$)/);
}

export async function protections({ call }, { MATTEO, PROMOTER, PROMOTION_APP_ID }) {
  assert(MATTEO && PROMOTER && /^[1-9]\d*$/.test(PROMOTION_APP_ID), "missing owner or promotion identity");
  for (const name of ["tap-1-apple-signing", "mac-publish", "tap-2-publish-release"]) {
    const path = "/environments/" + name;
    const env = await call(path);
    assert.equal(env.can_admins_bypass, false, name + " admin bypass");
    assert.equal(env.deployment_branch_policy?.custom_branch_policies, true);
    assert.equal(env.deployment_branch_policy.protected_branches, false);
    const reviewers = env.protection_rules.filter(r => r.type === "required_reviewers");
    if (name === "mac-publish") {
      assert.equal(reviewers.length, 0, "automatic publication must not require a third tap");
    } else {
      assert.equal(reviewers.length, 1);
      const list = reviewers[0].reviewers;
      assert(list.length === 1 && list[0].type === "User" && list[0].reviewer.login === MATTEO, name + " reviewer");
    }
    const rules = await call(path + "/deployment-branch-policies");
    assert.equal(rules.total_count, 1);
    assert.deepEqual(rules.branch_policies.map(r => [r.type, r.name]), [["tag", "v*"]]);
  }
  const sets = await call("/rulesets?per_page=100");
  let protectedTags = false;
  for (const item of sets.filter(r => r.target === "tag" && r.enforcement === "active")) {
    const rule = await call("/rulesets/" + item.id);
    const pattern = rule.conditions?.ref_name;
    if (rule.enforcement !== "active" || rule.target !== "tag" || !pattern?.include.includes("refs/tags/v*") ||
        pattern.exclude.length) continue;
    if (!["creation", "update", "deletion"].every(type => rule.rules.some(r => r.type === type))) continue;
    if (rule.bypass_actors?.length === 1 && rule.bypass_actors[0].actor_type === "Integration" &&
        String(rule.bypass_actors[0].actor_id) === PROMOTION_APP_ID) protectedTags = true;
  }
  assert(protectedTags, "v* protections unconfirmed");
  for (const path of [...workflows, "scripts/release/action.yml"]) {
    const [last] = await call("/commits?sha=main&per_page=1&path=" + encodeURIComponent(path));
    promoted(last, PROMOTER);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.length === 2) console.log("Would read the three environments, v* ruleset and workflow promotion commits.");
  else {
    assert.deepEqual(process.argv.slice(2), ["--check"]);
    assert.equal(process.env.GITHUB_REPOSITORY, repo);
    await protections(github(), process.env);
  }
}

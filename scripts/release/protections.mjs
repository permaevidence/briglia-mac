import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { github } from "./github.mjs";
import { repo } from "./config.mjs";

export const workflows = ["ci", "release", "withdraw"].map(name => ".github/workflows/" + name + ".yml");

const reviewer = { login: "matteoiannius-beep", id: 338251426 };
const publication = "adafa6a6398721eb092aa0868ca2641e0ad20d1f";

// Git identities are self-asserted. This checks consistency, not authentication.
export function checkIdentity({ author, committer }) {
  for (const person of [author, committer]) {
    assert.equal(person?.name, "Perma Evidence SA", "unexpected promotion name");
    assert.equal(person.email, "permaevidence@protonmail.com", "unexpected promotion email");
  }
}

export function promoted(commit) {
  checkIdentity(commit.commit);
  if (commit.sha === publication) {
    assert.deepEqual(commit.parents, [], "publication must be a root commit");
    return;
  }
  assert.match(commit.commit.message, /^Promote Briglia for Mac (?:staging-)?v\d{1,5}\.\d{1,5}\.\d{1,5}(\n|$)/);
}

export async function protections({ call }, { MATTEO, PROMOTER }, { requireBypassActors = false, log = console.log } = {}) {
  const owner = repo.split("/")[0];
  assert(MATTEO !== PROMOTER && MATTEO !== owner, "the owner and promoter cannot review");
  assert.equal(PROMOTER, owner);
  assert.equal(MATTEO, reviewer.login);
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
      assert.equal(reviewers[0].prevent_self_review, true, name + " self-review");
      assert(list.length === 1 && list[0].type === "User" && list[0].reviewer.id === reviewer.id &&
        list[0].reviewer.login === MATTEO, name + " reviewer");
    }
    const rules = await call(path + "/deployment-branch-policies");
    assert.equal(rules.total_count, 2);
    assert.deepEqual(rules.branch_policies.map(r => [r.type, r.name]).sort(), [["tag", "staging-v*"], ["tag", "v*"]]);
  }
  const sets = await call("/rulesets?per_page=100");
  const notified = new Set();
  let protectedTags = false, protectedMain = false;
  for (const item of sets.filter(r => ["tag", "branch"].includes(r.target) && r.enforcement === "active")) {
    const rule = await call("/rulesets/" + item.id);
    const pattern = rule.conditions?.ref_name;
    if (rule.enforcement !== "active" || rule.target !== item.target || !Array.isArray(pattern?.include) ||
        !Array.isArray(pattern.exclude) || pattern.exclude.length) continue;
    const has = type => rule.rules.some(r => r.type === type);
    if (rule.target === "branch") {
      if (rule.name !== "main" || !["deletion", "non_fast_forward"].every(has)) continue;
      const coversMain = pattern.include.includes("refs/heads/main") ||
        (pattern.include.includes("~DEFAULT_BRANCH") && (await call("")).default_branch === "main");
      if (!coversMain) continue;
    } else if (!["refs/tags/v*", "refs/tags/staging-v*"].every(ref => pattern.include.includes(ref)) ||
        !["creation", "update", "deletion"].every(has)) continue;

    if (!Object.hasOwn(rule, "bypass_actors")) {
      assert(!requireBypassActors, "the owner token cannot read the ruleset's bypass actors");
      if (!notified.has(item.id)) {
        log(`Bypass actors of ruleset ${JSON.stringify(rule.name)} are not visible to this job's token; ` +
          "the promotion guard verified them with the owner's token before the tag was pushed.");
        notified.add(item.id);
      }
    } else if (rule.target === "branch") {
      assert.deepEqual(rule.bypass_actors, [], "main protections unconfirmed");
    } else {
      const actors = rule.bypass_actors;
      assert(Array.isArray(actors) && actors.length === 1 && actors[0]?.actor_type === "RepositoryRole" &&
        actors[0].actor_id === 5 && actors[0].bypass_mode === "always", "release tag protections unconfirmed");
    }
    if (rule.target === "branch") protectedMain = true;
    else protectedTags = true;
  }
  assert(protectedTags, "release tag protections unconfirmed");
  assert(protectedMain, "main protections unconfirmed");
  for (const path of [...workflows, "scripts/release/action.yml"]) {
    const [last] = await call("/commits?sha=main&per_page=1&path=" + encodeURIComponent(path));
    promoted(last);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.length === 2) console.log("Would read the three environments, tag and main rulesets and workflow promotion commits.");
  else {
    assert.deepEqual(process.argv.slice(2), ["--check"]);
    assert.equal(process.env.GITHUB_REPOSITORY, repo);
    await protections(github(), process.env);
  }
}

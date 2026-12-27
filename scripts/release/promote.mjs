import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { setTimeout as pause } from "node:timers/promises";
import { pathToFileURL } from "node:url";
import { github } from "./github.mjs";
import { checkIdentity, promoted, protections, workflows } from "./protections.mjs";
import { parseRecord, readRecord } from "./prepromote.mjs";
import { repo, productForTag, selection } from "./config.mjs";
import { checkHistoryWorkflow } from "./check_workflows.mjs";

// Examples that the app shares with the CLI, each with every version that
// has been public or is about to be. A new version is added, never replaced:
// the whole history is checked.
const contracts = new Map([
  ["App/Tests/HostKitTests/Resources/c2_receiver_contract.json", ["4c1c58e2f842444b2258a8963db39334340fdcf8"]],
  ["App/Tests/HostKitTests/Resources/app-chat-contract.jsonl", ["bc334f45011ccb69c30fbc8bc18f6ec00149f73b"]],
]);

export function allowed(path) {
  if (workflows.includes(path)) return true;
  if (!/^[\w.+/-]+$/.test(path) || /(?:private|\.claude|\.codex|node_modules|agents\.md|\.\.)/i.test(path)) return false;
  if (contracts.has(path)) return true;
  return [
    /^(LICENSE|README\.md|\.gitignore)$/,
    /^(App|StarterCore)\/(Package\.swift|(Sources|Tests)\/[\w+/-]+\.swift)$/,
    /^App\/Tests\/HostKitTests\/Resources\/(ReleaseTools\.json|README\.md)$/,
    /^App\/(Resources\/((mascot|ginger|tofu|domino|rigatoni|hugo|mango|verdi)-head|app-icon)\.png|Lab\/\w+\.lab)$/,
    /^App\/Resources\/(bree|ginger|tofu|domino|rigatoni|hugo|mango|verdi)-((start|typing|return)(-dark)?\.mp4|still(-dark)?\.png)$/,
    /^scripts\/(app_flavor|assemble_app|build_app|encode_bree_anim|flavor_test|lab|release_config_check|tester)\.sh$/,
    /^scripts\/(matte_bree_dark|tester_tools|hostkit_break_test|startercore_break_test)\.py$/,
    /^scripts\/vm\/README\.md$/,
    /^scripts\/release\/((test\/)?[\w-]+\.(mjs|sh)|test\/[\w-]+\.test\.mjs|release\.json|action\.yml|node-version|README\.md)$/,
    /^authority\/(\.gitignore|\.npmrc|docs\/CONTRACT\.md|package(-lock)?\.json|wrangler\.toml)$/,
    /^authority\/(src|test|test\/workerd|tools)\/[\w.-]+\.(js|mjs|sh)$/,
  ].some(re => re.test(path));
}

// Keep the patterns and their test inputs publishable too. Report only
// the object id, never the text or filename that tripped the guard.
const forbidden = [
  /codex\s+review|private[-]docs/i,
  /\b(?:10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])|192\.168|169\.254)\.\d{1,3}\.\d{1,3}\b/,
  /\b(?:f[cd][\da-f]{2}|fe[89ab][\da-f]):[\da-f:]*:/i,
  /-----BEGIN (?:[A-Z0-9 ]+ )?(?:PRIVATE KEY|PGP PRIVATE KEY BLOCK)-----/,
  /(?:gh[pousr]_|github_pat_|xox[baprs]-|glpat-|npm_|sk_live_|cfat_)[\w-]{20,}|sk-[\w-]{32,}/,
  /(?:AKIA|ASIA)[A-Z0-9]{16}|\b\d{6,12}:[\w-]{30,}/,
  /\beyJ[\w-]+\.[\w-]+\.[\w-]+|\bBearer\s+[\w.+/=-]{16,}/i,
  /["']d["']\s*:\s*["'][\w-]{40,}["']/,
  /(?:token|secret|password|api[_-]?key|private[_-]?key|answer_key|release_key|p12_base64)["']?\s*[:=]\s*["']?[\w+/=-]{24,}/i,
];

function inspect(text, id) {
  assert(!forbidden.some(pattern => pattern.test(text)), "forbidden content in history at " + id);
}

function inspectHistory(git, sha) {
  const seen = new Set();
  const checkedWorkflows = new Set();
  const commits = git("rev-list", sha).trim().split("\n");
  assert.equal(commits[0], sha);
  for (const commit of commits) {
    assert.match(commit, /^[a-f0-9]{40}$/);
    inspect(git("cat-file", "commit", commit), commit);
    // Walk full snapshots, including merge parents. A reused blob can
    // appear under a different name, so only deduplicate its contents.
    const tree = git("ls-tree", "-r", "-z", commit);
    for (const entry of tree.split("\0").filter(Boolean)) {
      const match = /^100(?:644|755) blob ([a-f0-9]{40})\t(.+)$/.exec(entry);
      assert(match && allowed(match[2]), "off-list tree entry in " + commit);
      const [, id, path] = match;
      inspect(path, commit);
      if (contracts.has(path)) {
        assert(contracts.get(path).includes(id), "unexpected receiver contract blob in " + commit);
      }
      if (workflows.includes(path) && !checkedWorkflows.has(path + id)) {
        checkHistoryWorkflow(path, git("cat-file", "blob", id), commit === sha, id);
        checkedWorkflows.add(path + id);
      }
      if (seen.has(id)) continue;
      inspect(git("cat-file", "blob", id), id);
      seen.add(id);
    }
  }
}

export function plan(sha, tag) {
  assert.match(sha, /^[a-f0-9]{40}$/);
  productForTag(tag);
  const push = ref => ["push", "--no-follow-tags", "https://github.com/" + repo + ".git", sha + ":refs/" + ref];
  return { main: push("heads/main"), tag: push("tags/" + tag) };
}

function publicMain(git) {
  const ref = git("ls-remote", "https://github.com/" + repo, "refs/heads/main");
  assert.match(ref, /^[a-f0-9]{40}\trefs\/heads\/main\n?$/, "cannot confirm public main");
  return ref.slice(0, 40);
}

async function ciPassed(read, sha, event) {
  const isPublic = event === "push";
  const branch = isPublic ? "&branch=main" : "";
  const path = "/actions/workflows/ci.yml/runs?event=" + event + branch + "&head_sha=" + sha + "&per_page=1";
  const [run] = (await read(path)).workflow_runs;
  if (!run) return false;
  assert(run.head_sha === sha && run.event === event && (!isPublic || run.head_branch === "main"),
    "CI run does not match the candidate");
  if (run.status !== "completed") return false;
  assert.equal(run.conclusion, "success", "CI is not green");
  // A successful workflow alone can hide a skipped test job if CI_AUTORUN was unset.
  assert(Number.isSafeInteger(run.id) && run.id > 0);
  const { jobs } = await read("/actions/runs/" + run.id + "/jobs?filter=latest");
  for (const name of isPublic ? ["ci", "check-releases"] : ["ci"]) {
    const matches = jobs.filter(job => job.name === name);
    assert(matches.length === 1 && matches[0].conclusion === "success", "CI job did not pass: " + name);
  }
  return true;
}

export async function guard({ sha, tag, login, git, api, publicApi, read = readRecord, confidential = false, tagOnly = false }) {
  const args = plan(sha, tag);
  assert.equal(git("rev-parse", "--is-shallow-repository").trim(), "false");
  assert.equal(git("rev-parse", "HEAD").trim(), sha);
  const identity = git("show", "-s", "--format=%an%x00%ae%x00%cn%x00%ce", sha).replace(/\n$/, "").split("\0");
  assert.equal(identity.length, 4);
  const [authorName, authorEmail, committerName, committerEmail] = identity;
  checkIdentity({ author: { name: authorName, email: authorEmail }, committer: { name: committerName, email: committerEmail } });
  inspectHistory(git, sha);
  const stamp = JSON.parse(git("show", sha + ":scripts/release/release.json"));
  selection({ GITHUB_REPOSITORY: repo, GITHUB_REF: "refs/tags/" + tag }, stamp);
  assert.equal(login, repo.split("/")[0], "only the owner promotes");
  try { parseRecord(read(sha), sha); }
  catch (cause) { throw new Error("Run scripts/release/prepromote.sh " + sha + " for a fresh record", { cause }); }
  const base = publicMain(git);
  if (tagOnly) assert.equal(base, sha, "public main is not the candidate");
  // Nonzero also refuses a public commit absent from the local history.
  git("merge-base", "--is-ancestor", base, sha);
  const main = await (tagOnly ? publicApi : api).call("/commits/main");
  assert.equal(main.sha, sha, tagOnly ? "public main moved" : "reviewed SHA is not private main");
  promoted(main);
  assert.equal(main.commit.message.split("\n")[0], "Promote Briglia for Mac " + tag);
  if (confidential) assert(await ciPassed(path => api.call(path), sha, "workflow_dispatch"), "manual private CI required");
  return args;
}

export async function promote(options) {
  const { sha, git, publicApi, sleep = pause, now = Date.now } = options;
  const args = await guard(options);
  if (!options.tagOnly) git(...args.main);
  const limit = 90 * 60 * 1000;
  const interval = 120000;
  const deadline = now() + limit;
  const signal = AbortSignal.timeout(limit);
  function remaining() {
    const ms = deadline - now();
    assert(ms > 0 && !signal.aborted, "public CI timed out");
    return ms;
  }
  const wait = ms => sleep(Math.min(ms, remaining()), undefined, { signal });
  async function readPublicCI(path) {
    for (;;) {
      remaining();
      try {
        return await publicApi.call(path, { signal });
      } catch (error) {
        if (!error.rateLimit) throw error;
        const { reset, retryAfter } = error.rateLimit;
        // Reset is an epoch timestamp, Retry-After a duration. Allow for clock skew.
        const delay = reset === null && retryAfter === null ? interval :
          Math.max(0, (reset ?? 0) * 1000 - now(), (retryAfter ?? 0) * 1000);
        await wait(delay + 1000);
      }
    }
  }
  try {
    while (!await ciPassed(readPublicCI, sha, "push")) await wait(interval);
  } catch (error) {
    if (signal.aborted) throw new Error("public CI timed out");
    throw error;
  }
  remaining();
  assert.equal(publicMain(git), sha, "public main moved before tagging");
  await protections(options.ownerApi, { MATTEO: options.matteo, PROMOTER: options.login }, { requireBypassActors: true });
  git(...args.tag);
}

export function promotionMode(flags) {
  assert(flags.every(flag => ["--push", "--tag-only", "--confidential"].includes(flag)));
  assert.equal(new Set(flags).size, flags.length);
  const tagOnly = flags.includes("--tag-only"), push = flags.includes("--push");
  assert(!(tagOnly && push));
  return { execute: push || tagOnly, tagOnly, confidential: flags.includes("--confidential") };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [sha, tag, ...flags] = process.argv.slice(2);
  const args = plan(sha, tag);
  const { execute, tagOnly, confidential } = promotionMode(flags);
  if (!execute) {
    console.log("Would verify private main, owner promotion, history and prepromote record" +
      (confidential ? " plus manual private CI" : "") + ", then git", ...args.main,
      "then wait for public CI and recheck public main.\n" +
      "Would verify protections and ruleset bypass actors with OWNER_READ_TOKEN before git", ...args.tag);
  } else {
    const { OWNER_READ_TOKEN, ...gitEnv } = process.env;
    assert(OWNER_READ_TOKEN, "missing OWNER_READ_TOKEN");
    const git = (...args) => {
      // Public ref reads never need the push credential or a prompt.
      const anonymous = args[0] === "ls-remote" ? ["-c", "credential.helper=", "-c", "http.extraHeader="] : [];
      return execFileSync("git", ["--no-replace-objects", ...anonymous, ...args], {
        encoding: "utf8", maxBuffer: 64 << 20, env: { ...gitEnv, GIT_TERMINAL_PROMPT: "0" },
      });
    };
    const api = { call(path, options) {
      assert(process.env.PRIVATE_READ_TOKEN, "missing private repository read credential");
      return github({ repository: repo + "-private", token: process.env.PRIVATE_READ_TOKEN }).call(path, options);
    } };
    await promote({ sha, tag, git, api, publicApi: github({ token: null }), ownerApi: github({ token: OWNER_READ_TOKEN }),
      login: process.env.PROMOTER, matteo: process.env.MATTEO, confidential, tagOnly });
  }
}

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";
import { github } from "./github.mjs";
import { promoted, workflows } from "./protections.mjs";
import { repo, versionPattern } from "./config.mjs";

export function allowed(path) {
  if (workflows.includes(path)) return true;
  if (!/^[\w.+/-]+$/.test(path) || /(?:private|\.claude|\.codex|node_modules|agents\.md|\.\.)/i.test(path)) return false;
  return [
    /^(LICENSE|README\.md|\.gitignore)$/,
    /^(App|StarterCore)\/(Package\.swift|(Sources|Tests)\/[\w+/-]+\.swift)$/,
    /^App\/Tests\/HostKitTests\/Resources\/(ReleaseTools\.json|README\.md)$/,
    /^App\/(Resources\/(mascot-head|app-icon)\.png|Lab\/\w+\.lab)$/,
    /^scripts\/(app_flavor|assemble_app|build_app|flavor_test|lab|release_config_check|tester)\.sh$/,
    /^scripts\/(tester_tools|hostkit_break_test|startercore_break_test)\.py$/,
    /^scripts\/release\/((test\/)?[\w-]+\.(mjs|sh)|test\/[\w-]+\.test\.mjs|release\.json|action\.yml|README\.md)$/,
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
      if (seen.has(id)) continue;
      inspect(git("cat-file", "blob", id), id);
      seen.add(id);
    }
  }
}

export function plan(sha, tag) {
  assert.match(sha, /^[a-f0-9]{40}$/);
  assert(tag.startsWith("v") && versionPattern.test(tag.slice(1)));
  return ["push", "--atomic", "--no-follow-tags", "https://github.com/" + repo + ".git",
    sha + ":refs/heads/main", sha + ":refs/tags/" + tag];
}

export async function guard({ sha, tag, login, git, api }) {
  const args = plan(sha, tag);
  assert.equal(git("rev-parse", "--is-shallow-repository").trim(), "false");
  assert.equal(git("rev-parse", "HEAD").trim(), sha);
  git("merge-base", "--is-ancestor", sha, args[4].split(":")[0]);
  inspectHistory(git, sha);
  const stamp = JSON.parse(git("show", sha + ":scripts/release/release.json"));
  assert.equal(tag, "v" + stamp.version);
  const path = "/actions/workflows/ci.yml/runs?event=push&branch=main&head_sha=" + sha + "&per_page=1";
  const [ci] = (await api.call(path)).workflow_runs;
  assert(ci && ci.head_sha === sha && ci.head_branch === "main" && ci.event === "push" &&
    ci.status === "completed" && ci.conclusion === "success", "private CI is not green");
  const main = await api.call("/commits/main");
  assert.equal(main.sha, sha, "reviewed SHA is not private main");
  promoted(main, login);
  assert.equal(main.commit.message.split("\n")[0], "Promote Briglia for Mac " + tag);
  return args;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [sha, tag, flag, ...rest] = process.argv.slice(2);
  assert(!rest.length && (!flag || flag === "--push"));
  if (!flag) console.log("Would verify private main, signed promotion, history and CI, then git", ...plan(sha, tag));
  else {
    const git = (...args) => execFileSync("git", ["--no-replace-objects", ...args], {
      encoding: "utf8", maxBuffer: 64 << 20, env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
    });
    assert(process.env.PRIVATE_READ_TOKEN, "missing private CI read credential");
    const api = github({ repository: repo + "-private", token: process.env.PRIVATE_READ_TOKEN });
    git(...await guard({ sha, tag, git, api, login: process.env.PROMOTER }));
  }
}

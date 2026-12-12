import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { lstatSync, readFileSync, writeFileSync, realpathSync, mkdtempSync, symlinkSync, rmSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { homedir, tmpdir } from "node:os";
import { authority } from "../../scripts/release/authority.mjs";
import { production, staging, products, endpoint, stamp } from "../../scripts/release/config.mjs";

// Wrangler copies every message, debug ones included, into a log file. Send that file to /dev/null: a log path that
// ends in ".log" is used as the file itself, while /dev/null on its own would be taken as a folder and fail. The level
// stays at "log" because the version check and the secret list parse wrangler's ordinary output (at "error" it prints
// nothing). None of wrangler's output is ever printed here.
function quietLog() {
  const dir = mkdtempSync(join(tmpdir(), "briglia-authority-deploy-"));
  process.on("exit", () => rmSync(dir, { recursive: true, force: true }));
  symlinkSync("/dev/null", join(dir, "wrangler.log"));
  return join(dir, "wrangler.log");
}

function credentials() {
  const file = join(homedir(), ".claude/services.env");
  const st = lstatSync(file);
  assert(st.isFile() && st.uid === process.getuid() && (st.mode & 0o777) === 0o600);
  const text = readFileSync(file, "utf8");
  const env = { HOME: homedir(), PATH: process.env.PATH, WRANGLER_SEND_METRICS: "false",
    WRANGLER_LOG: "log", WRANGLER_LOG_PATH: quietLog(), CI: "true" };
  for (const name of ["CLOUDFLARE_API_TOKEN", "CLOUDFLARE_ACCOUNT_ID"]) {
    const matches = text.split("\n").filter(line => line.match(new RegExp("^(export )?" + name + "=")));
    assert(matches.length === 1);
    const value = matches[0].split("=")[1].trim().replace(/^(['"])(.*)\1$/, "$2");
    assert(/^[a-zA-Z0-9_-]+$/.test(value));
    env[name] = value;
  }
  return env;
}

function wrangler(env, args, input) {
  const result = spawnSync("./node_modules/.bin/wrangler", args, {
    env, input, stdio: ["pipe", "pipe", "ignore"], encoding: "utf8",
  });
  assert(result.status === 0, "wrangler failed");
  return result.stdout;
}

function initialize(env, receipt) {
  const repo = realpathSync("..");
  assert(!((realpathSync(dirname(resolve(receipt))) + "/").startsWith(repo + "/")));
  const list = JSON.parse(wrangler(env, ["secret", "list"]));
  assert(Array.isArray(list) && list.length === 0, "will not replace live secrets");
  const { privateKey } = generateKeyPairSync("ed25519");
  const jwk = privateKey.export({ format: "jwk" });
  const public_key = Buffer.from(jwk.x, "base64url").toString("hex");
  const key_id = "briglia-update-authority-v1-" + public_key.slice(0, 16);
  const answer = { key_id, public_key };
  // Only the public receipt leaves memory. Review it into release.json.
  writeFileSync(receipt, JSON.stringify(answer) + "\n", { flag: "wx", mode: 0o600 });
  wrangler(env, ["secret", "put", "ANSWER_KEY"], JSON.stringify(jwk));
  wrangler(env, ["secret", "put", "ANSWER_KEY_ID"], key_id);
  return answer;
}

async function live(ctx) {
  const client = authority(ctx);
  await client.checkProof();
  const current = await client.read();
  await client.checkAnswer(current?.state);
  console.log(current ? "Routes and active answer key verified." : "Routes and answer proof verified. Initial state pending.");
}

async function main() {
  const [product, mode, revision, init, receipt, ...extra] = process.argv.slice(2);
  if (!mode) {
    assert(!product || [production, staging].includes(product));
    console.log("Would verify reviewed revision, deploy shared Worker and SQLite Durable Object, then check routes and answer proof for",
      product || "the selected product");
    return;
  }
  assert([production, staging].includes(product));
  assert(!extra.length);
  const config = readFileSync("wrangler.toml", "utf8");
  assert(!/DEV_CLOCK_OFFSET_SECONDS|LOCAL_ONLY|LIMITERS_OPTIONAL/.test(config));
  const ctx = { product, base: endpoint(), keys: products(config)[product].release_keys, answer: stamp.answer };
  if (mode === "--check-live") {
    assert(!revision);
    return live(ctx);
  }
  assert(mode === "--deploy" && /^[0-9a-f]{40}$/.test(revision));
  assert(init ? init === "--initialize" && receipt && !ctx.answer : !receipt && ctx.answer);
  const git = (...args) => execFileSync("git", args, { encoding: "utf8" }).trim();
  assert(git("rev-parse", "HEAD") === revision && !git("status", "--porcelain", "--untracked-files=all"));
  const env = credentials();
  assert(/(?:^|\s)4\.162\.0$/.test(wrangler(env, ["--version"]).trim()));
  wrangler(env, ["deploy", "--config", "wrangler.toml"]);
  if (init) ctx.answer = initialize(env, receipt);
  await live(ctx);
}

// Don't let a subprocess error dump its arguments, environment or buffers.
main().catch(() => {
  console.error("Deployment or live verification incomplete. Check mode, reviewed pins, credentials, revision and Worker settings.");
  process.exitCode = 1;
});

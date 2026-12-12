import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { nodeVersion } from "./config.mjs";

export const fastRows = Object.freeze(["workflows", "fixtures", "starter", "app", "authority-install",
  "authority-tests", "release-tests", "defaults", "assemble", "configuration"]);
const cache = join(homedir(), ".cache", "briglia-mac-prepromote");

export function runFast(run) {
  const rows = {};
  for (const name of fastRows) {
    run(name);
    rows[name] = "OK";
  }
  return rows;
}

export function parseRecord(text, sha, now = Date.now()) {
  assert.match(sha, /^[a-f0-9]{40}$/);
  const record = JSON.parse(text);
  // Only accept the compact encoding we write. Duplicate keys cannot round-trip.
  assert.equal(JSON.stringify(record), text.trim());
  const { written } = record;
  const time = Date.parse(written);
  assert(Number.isFinite(time) && new Date(time).toISOString() === written, "invalid prepromote time");
  assert(time <= now && now - time <= 24 * 60 * 60 * 1000, "prepromote record expired or in the future");
  assert.deepEqual(record, { schema: 1, sha, node: nodeVersion, written,
    rows: Object.fromEntries(fastRows.map(name => [name, "OK"])) });
  return record;
}

export function readRecord(sha) {
  assert.match(sha, /^[a-f0-9]{40}$/);
  return readFileSync(join(cache, sha + ".json"), "utf8");
}

export function recordSuccess(sha, rows, directory = cache) {
  const text = JSON.stringify({ schema: 1, sha, node: process.versions.node, written: new Date().toISOString(), rows }) + "\n";
  parseRecord(text, sha);
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const path = join(directory, sha + ".json");
  const temporary = path + "." + randomUUID();
  try {
    writeFileSync(temporary, text, { flag: "wx", mode: 0o600 });
    renameSync(temporary, path);
  } finally { rmSync(temporary, { force: true }); }
  return path;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [mode, sha, ...rest] = process.argv.slice(2);
  if (!mode) console.log("Would run the CI list. Use prepromote.sh with the full SHA for a local record.");
  else {
    // The build steps resolve node on PATH even when this script was started by absolute path.
    const expected = "v" + nodeVersion;
    const node = spawnSync("node", ["--version"], { encoding: "utf8" });
    if (process.version !== expected || node.status !== 0 || node.stdout.replace(/\n$/, "") !== expected) {
      console.error("Pre-promotion requires Node " + expected + ". Put it first on PATH.");
      process.exit(1);
    }
    assert(!rest.length);
    const checkHead = () => {
      assert.match(sha, /^[a-f0-9]{40}$/);
      assert.equal(execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf8" }).trim(), sha);
    };
    if (mode === "--record") checkHead();
    else assert(mode === "--ci" && sha === undefined);
    const rows = runFast(name => {
      console.log("Running", name);
      execFileSync("scripts/release/build.sh", ["--step", name], { stdio: "inherit" });
    });
    if (mode === "--record") {
      checkHead();
      console.log("Recorded", recordSuccess(sha, rows));
    }
  }
}

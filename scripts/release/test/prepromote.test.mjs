import assert from "node:assert/strict";
import { test } from "node:test";
import { spawnSync } from "node:child_process";
import { readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { scratch } from "../bundle.mjs";
import { nodeVersion, read } from "../config.mjs";
import { fastRows, parseRecord, recordSuccess, runFast } from "../prepromote.mjs";

const sha = "a".repeat(40);
const now = Date.parse("2026-12-12T12:00:00.000Z");
const iso = offset => new Date(now + offset).toISOString();
const rows = Object.fromEntries(fastRows.map(row => [row, "OK"]));

test("testPrepromoteRefusesAnotherNode", () => {
  const shell = fileURLToPath(new URL("../prepromote.sh", import.meta.url));
  const script = fileURLToPath(new URL("../prepromote.mjs", import.meta.url));
  scratch(dir => {
    writeFileSync(join(dir, "node"), '#!/bin/sh\n[ "$1" = "--version" ] || exit 64\necho v26.0.0\n', { mode: 0o700 });
    writeFileSync(join(dir, "git"), "#!/bin/sh\nexit 64\n", { mode: 0o700 });
    for (const [command, ...args] of [[shell, sha], [process.execPath, script, "--record", sha],
      [process.execPath, script, "--ci"]]) {
      const result = spawnSync(command, args, { cwd: dir, encoding: "utf8",
        env: { PATH: dir + ":/usr/bin:/bin", HOME: dir, TMPDIR: dir } });
      assert.equal(result.status, 1);
      assert(result.stderr.includes("requires Node v" + nodeVersion));
      assert.equal(result.stdout, "");
    }
  });
});

test("testTheRecordCarriesItsNodeVersion", () => {
  scratch(dir => {
    const text = readFileSync(recordSuccess(sha, rows, dir), "utf8");
    const record = parseRecord(text, sha);
    assert.equal(record.node, nodeVersion);
    record.node = "26.0.0";
    assert.throws(() => parseRecord(JSON.stringify(record), sha));
    delete record.node;
    assert.throws(() => parseRecord(JSON.stringify(record), sha));
  });
});

test("prepromote requires a closed, fresh record covering exactly the passing CI rows", () => {
  const record = { schema: 1, sha, node: nodeVersion, written: iso(0), rows };
  const parse = r => parseRecord(JSON.stringify(r), sha, now);
  assert.deepEqual(parse(record), record);
  parse({ ...record, written: iso(-86400000) });
  for (const change of [
    r => r.schema++, r => r.sha = "b".repeat(40), r => r.sha = sha.slice(0, 7),
    r => r.written = iso(1), r => r.written = iso(-86400001), r => r.written = "not a time",
    r => r.written = "2026-11-31T12:00:00.000Z", r => delete r.written, r => r.extra = true,
    r => delete r.rows.app, r => r.rows.extra = "OK", r => r.rows.starter = "failed", r => r.rows = [],
  ]) {
    const value = structuredClone(record);
    change(value);
    assert.throws(() => parse(value));
  }
  assert.throws(() => parseRecord('{"schema":2,' + JSON.stringify(record).slice(1), sha, now));
  assert.throws(() => parseRecord("{", sha, now));
});

test("CI and the detached worktree use the same named steps and only complete success writes a private record", () => {
  const build = read("./build.sh"), pre = read("./prepromote.sh");
  assert(build.includes("--ci) exec node scripts/release/prepromote.mjs --ci"));
  assert(pre.includes('git worktree add --detach "$tree" "$1"'));
  assert(pre.includes('cd "$tree"\n  node scripts/release/prepromote.mjs --record "$1"'));
  assert(pre.includes("trap remove_worktree EXIT"));
  const names = ["workflows", "fixtures", "starter", "app", "authority-install", "authority-tests",
    "release-tests", "defaults", "assemble", "configuration"];
  assert.deepEqual(fastRows, names);
  for (const name of names) assert(build.includes("    " + name + ") "));
  scratch(dir => {
    const run = fn => recordSuccess(sha, runFast(fn), dir);
    assert.throws(() => run(name => { if (name === "app") throw new Error("failed"); }), /failed/);
    assert.throws(() => recordSuccess(sha, { ...rows, defaults: "failed" }, dir));
    assert.deepEqual(readdirSync(dir), []);
    const seen = [];
    const path = run(name => seen.push(name));
    assert.deepEqual(seen, names);
    assert.equal(path, join(dir, sha + ".json"));
    assert.deepEqual(readdirSync(dir), [sha + ".json"]);
    assert.equal(statSync(path).mode & 0o777, 0o600);
    assert.deepEqual(parseRecord(readFileSync(path, "utf8"), sha).rows, rows);
  });
});

import assert from "node:assert/strict";
import { readFileSync, readdirSync, lstatSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { sha256 } from "./config.mjs";

export const hostPath = "Contents/MacOS/BrigliaHost";
export const appPath = "Contents/MacOS/Briglia";

export function inventory(path) {
  const files = [];
  function walk(dir) {
    for (const name of readdirSync(join(path, dir))) {
      const file = dir + "/" + name;
      assert(!/[\r\n\\]/.test(name));
      const info = lstatSync(join(path, file));
      if (info.isDirectory()) walk(file);
      else {
        assert(info.isFile(), "unexpected link or special file");
        files.push(file);
      }
    }
  }
  walk(".");
  return files.sort().map(file => sha256(readFileSync(join(path, file))) + "  " + file + "\n").join("");
}

export function scratch(work) {
  const dir = mkdtempSync(join(tmpdir(), "briglia-"));
  try { return work(dir); }
  finally { rmSync(dir, { recursive: true, force: true }); }
}

// Never echo commands, argv or a tool's diagnostic containing credentials.
// Only successful inspection commands have their output consumed.
export function run(tool, ...args) {
  const { HOME, TMPDIR, DEVELOPER_DIR } = process.env;
  const r = spawnSync(tool, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"],
    env: { HOME, TMPDIR, DEVELOPER_DIR, PATH: "/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL: "C" } });
  if (r.error || r.signal || r.status === null) throw new Error("could not run " + tool);
  if (r.status !== 0) throw new Refused(tool + " refused " + args[0]);
  return (r.stdout + "\n" + r.stderr).trim();
}

export class Refused extends Error {}

export function cdhash(runTool, path) {
  const text = runTool("codesign", "-d", "--verbose=4", path);
  const match = text.match(/^CDHash=([0-9a-f]{40})$/m);
  if (!match) throw new Refused("missing CDHash");
  return match[1];
}

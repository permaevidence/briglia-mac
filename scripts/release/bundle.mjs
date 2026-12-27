import assert from "node:assert/strict";
import { readFileSync, readdirSync, lstatSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { sha256 } from "./config.mjs";

export const appEntitlements = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/></dict></plist>
`;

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

// The rights a program is signed with. Without --xml codesign prints a list
// for people, which plutil can't read.
export function signedRights(tool, path) {
  const xml = tool("codesign", "-d", "--entitlements", "-", "--xml", path);
  if (!xml) return {};
  return scratch(dir => {
    const file = join(dir, "signed.plist");
    writeFileSync(file, xml);
    return JSON.parse(tool("plutil", "-convert", "json", "-o", "-", file));
  });
}

// Only explicitly public diagnostics may reach the log. Never echo commands or argv.
export function createRunner(spawn, log = console.log) {
  return function run(tool, ...args) {
    const { HOME, TMPDIR, DEVELOPER_DIR } = process.env;
    const r = spawn(tool, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"],
      env: { HOME, TMPDIR, DEVELOPER_DIR, PATH: "/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL: "C" } });
    const failed = r.error || r.signal || r.status !== 0;
    const stapler = tool === "xcrun" && args[0] === "stapler";
    const credentialTool = tool === "security" || (tool === "xcrun" && args[0] === "notarytool");
    if (tool === "codesign") {
      log("codesign stdout: " + (r.stdout ?? ""));
      log("codesign stderr: " + (r.stderr ?? ""));
    } else if (failed && (stapler || ["tar", "ditto", "hdiutil", "spctl"].includes(tool))) {
      log((stapler ? "xcrun stapler" : tool) + " stderr: " + (r.stderr ?? ""));
    }
    if (r.error || r.signal || r.status === null) throw new Error("could not run " + tool);
    if (r.status !== 0) throw new Refused(tool + " refused" + (credentialTool ? " " + args[0] : ""));
    // Keep diagnostics (including the executable path) out of the signed plist.
    if (tool === "codesign" && args.includes("--entitlements") && args[0] === "-d") return r.stdout.trim();
    // codesign and spctl report inspection results on stderr.
    return credentialTool ? r.stdout.trimEnd() : (r.stdout + "\n" + r.stderr).trim();
  };
}

export const run = createRunner(spawnSync);

export class Refused extends Error {}

export function cdhash(runTool, path) {
  const text = runTool("codesign", "-d", "--verbose=4", path);
  const match = text.match(/^CDHash=([0-9a-f]{40})$/m);
  if (!match) throw new Refused("missing CDHash");
  return match[1];
}

import assert from "node:assert/strict";
import { join, resolve } from "node:path";
import { chmodSync, cpSync, mkdirSync, readFileSync, rmSync, writeFileSync, readdirSync, readlinkSync, symlinkSync } from "node:fs";
import { expectedFiles, bundle, starter, requirement, sha256, staging } from "./config.mjs";
import { run, inventory, appPath, hostPath, scratch, cdhash, signedRights, Refused } from "./bundle.mjs";

// A failed invocation (missing tool, crash, missing input) isn't evidence
// that the verifier rejected a forgery.
export function pair(name, good, forged, check) {
  check(good);
  try { check(forged); }
  catch (error) {
    if (error instanceof Refused) return;
    throw error;
  }
  throw new Error("forgery accepted by " + name);
}

function equal(actual, expected) {
  if (actual !== expected) throw new Refused("candidate mismatch");
}

const displayName = product => product === staging ? "Briglia Staging" : "Briglia";

export function verifyApp(app, record, tool = run, { dmg = false } = {}) {
  scratch(dir => {
    const forged = join(dir, "Briglia.app");
    cpSync(app, forged, { recursive: true });
    const plist = path => join(path, "Contents/Info.plist");
    chmodSync(plist(forged), 0o600);
    const readField = (path, field) => tool("plutil", "-extract", field, "raw", plist(path));
    for (const [field, value] of Object.entries({ CFBundleShortVersionString: record.version,
      CFBundleDisplayName: displayName(record.product),
      CFBundleVersion: String(record.sequence), CFBundleIdentifier: bundle, LSMinimumSystemVersion: "15.0" })) {
      tool("plutil", "-replace", field, "-string", "forged", plist(forged));
      pair(field, app, forged, path => equal(readField(path, field), value));
    }
    // Give the forged app the same surrounding layout so the scan still has to reject its contents.
    if (dmg) symlinkSync("/Applications", join(dir, "Applications"));
    pair("release configuration", app, forged, path =>
      tool("scripts/release_config_check.sh", path, "release", "--unsigned", ...(dmg ? ["--dmg"] : [])));
    pair("bundle inventory", app, forged, path => equal(inventory(path), record.inventory));
    // Keep the paths but invalidate both code objects and the stapled ticket.
    for (const file of [appPath, hostPath]) {
      chmodSync(join(forged, file), 0o700);
      writeFileSync(join(forged, file), "forged");
    }
    rmSync(join(forged, "Contents/CodeResources"), { force: true });
    for (const [id, hash, file] of [[bundle, record.app_cdhash, ""], [starter, record.starter_cdhash, hostPath]]) {
      const check = (name, fn) => pair(name + " " + id, join(app, file), join(forged, file), fn);
      check("signature", path => tool("codesign", "--verify", "--deep", "--strict", path));
      check("requirement", path => tool("codesign", "--verify", "--strict", "-R=" + requirement(id), path));
      check("CDHash", path => equal(cdhash(tool, path), hash));
      // An unreadable executable alone can't detect a dropped requirement
      // or a skipped comparison. Also forge the claims on valid code.
      const signed = join(app, file);
      assert.deepEqual(signedRights(tool, signed), id === bundle ? { "com.apple.security.device.audio-input": true } : {},
        "Unexpected entitlements for " + id);
      pair("identity claim", id, id + ".other", claimed =>
        tool("codesign", "--verify", "--strict", "-R=" + requirement(claimed), signed));
      pair("CDHash claim", hash, hash.replace(/^./, c => c === "0" ? "1" : "0"),
        claimed => equal(cdhash(tool, signed), claimed));
    }
    pair("Gatekeeper", app, forged, path => {
      const result = tool("spctl", "--assess", "--type", "execute", "-vv", path);
      if (!/^source=Notarized Developer ID$/m.test(result)) throw new Refused("not notarized");
    });
    pair("app ticket", app, forged, path => tool("xcrun", "stapler", "validate", path));
  });
}

export function verifyCandidate(record, tool = run) {
  scratch(dir => {
    const [zip, dmg] = expectedFiles(record.version, record.product).map(name => {
      const good = resolve("candidate", name), forged = join(dir, name);
      const bytes = readFileSync(good);
      assert.equal(bytes.length, record.files[name].size);
      bytes[0] ^= 1;
      writeFileSync(forged, bytes);
      pair(name, good, forged, path => equal(sha256(readFileSync(path)), record.files[name].sha256));
      return { good, forged };
    });
    writeFileSync(dmg.forged, "forged");
    pair("DMG signature", dmg.good, dmg.forged, path => tool("codesign", "--verify", "--strict", path));
    pair("DMG ticket", dmg.good, dmg.forged, path => tool("xcrun", "stapler", "validate", path));
    const unpacked = join(dir, "unpacked"), mount = join(dir, "mount");
    tool("ditto", "-x", "-k", zip.good, unpacked);
    assert.deepEqual(readdirSync(unpacked), ["Briglia.app"]);
    verifyApp(join(unpacked, "Briglia.app"), record, tool);
    mkdirSync(mount);
    tool("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, dmg.good);
    try {
      // The fixed mount point hides the actual filesystem label.
      const info = join(dir, "volume.plist");
      writeFileSync(info, tool("diskutil", "info", "-plist", mount));
      equal(tool("plutil", "-extract", "VolumeName", "raw", info), displayName(record.product));
      const entries = readdirSync(mount, { withFileTypes: true });
      equal(entries.length, 2);
      equal(entries.find(e => e.name === "Briglia.app")?.isDirectory(), true);
      equal(entries.find(e => e.name === "Applications")?.isSymbolicLink(), true);
      equal(readlinkSync(join(mount, "Applications")), "/Applications");
      verifyApp(join(mount, "Briglia.app"), record, tool, { dmg: true });
    }
    finally { tool("hdiutil", "detach", mount); }
  });
}

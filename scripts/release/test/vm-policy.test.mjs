import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { appPath, hostPath, scratch } from "../bundle.mjs";
import { bundle, starter } from "../config.mjs";

const scan = fileURLToPath(new URL("../../release_config_check.sh", import.meta.url));
const marks = [
  "167d04161da4648bc1a554702ce086f5b27dabdf2bd2ccbad66a59b9e8679785",
  "briglia-disposable-vm-test-release-v1-167d04161da4648b",
  "127.0.0.1:47391", "briglia-mac-vm", "com.permaevidence.briglia.mac.vm",
];

// The existing controls must pass on their own. Only nm needs a stand-in for these inert files.
function fixture(dir, flavor) {
  const app = join(dir, "Scan Fixture.app");
  for (const folder of ["MacOS", "Library/LaunchAgents", "Resources/en.lproj/nested"]) {
    mkdirSync(join(app, "Contents", folder), { recursive: true });
  }
  const plist = (name, fields) => writeFileSync(join(app, "Contents", name),
    '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>' + fields + '</dict></plist>');
  plist("Info.plist", '<key>CFBundleIdentifier</key><string>' + bundle + '</string>');
  plist("Library/LaunchAgents/" + starter + ".plist",
    '<key>Label</key><string>' + starter + '</string>' +
    '<key>AssociatedBundleIdentifiers</key><array><string>' + bundle + '</string></array>' +
    '<key>BundleProgram</key><string>Contents/MacOS/BrigliaHost</string>');
  const vm = flavor === "vm";
  writeFileSync(join(dir, "nm"), "#!/bin/sh\n" + (vm ? "echo '0000 T _LabScript'\n" : "exit 0\n"), { mode: 0o700 });
  const clean = Buffer.from(["briglia-cli-release-v1-94d967bae0867c2e", "/releases/download/v{version}/",
    "1.2.840.113635.100.6.2.6", "1.2.840.113635.100.6.1.13", vm ? "--lab-unregister" : ""].join("\n") + "\n");
  return (file, bytes, expected, message) => {
    for (const target of [appPath, hostPath, "Contents/Resources/en.lproj/nested/fixture.bin"]) {
      writeFileSync(join(app, target), target === file ? Buffer.concat([clean, bytes]) : clean);
    }
    const result = spawnSync(scan, [app, flavor, "--unsigned"], { encoding: "utf8",
      env: { HOME: dir, TMPDIR: dir, PATH: dir + ":/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL: "C" } });
    assert.ifError(result.error);
    const output = result.stdout + result.stderr;
    assert.equal(result.status, expected, output);
    assert(output.includes(message), output);
  };
}

test("testTheReleaseScanFailsOnEachVMMarker", () => {
  scratch(dir => {
    const check = fixture(dir, "release");
    check(null, null, 0, "release-config check:");
    for (const mark of marks) {
      for (const file of [appPath, hostPath, "Contents/Resources/en.lproj/nested/fixture.bin"]) {
        const bytes = Buffer.concat([Buffer.from([255, 0]), Buffer.from(mark), Buffer.from([0, 254])]);
        check(file, bytes, 1, 'FAILED: a release build carries "' + mark + '" (vm)');
      }
      check("Contents/Resources/en.lproj/nested/fixture.bin", Buffer.from(mark, "utf16le"), 1, '"' + mark + '" (vm)');
    }
  });
});

test("the VM control fails if even one marker is missing", () => {
  scratch(dir => {
    const check = fixture(dir, "vm");
    check(appPath, Buffer.from(marks.join("\0")), 0, "vm-config check:");
    for (const missing of marks) {
      const bytes = Buffer.from(marks.filter(mark => mark !== missing).join("\0"));
      check(appPath, bytes, 1, 'FAILED (control): the scan cannot see "' + missing + '" (vm)');
    }
  });
});

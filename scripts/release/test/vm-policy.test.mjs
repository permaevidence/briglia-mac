import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { appPath, hostPath, scratch } from "../bundle.mjs";
import { bundle, starter } from "../config.mjs";

const scan = fileURLToPath(new URL("../../release_config_check.sh", import.meta.url));
const resource = "Contents/Resources/en.lproj/nested/fixture.bin";
const marks = [
  "167d04161da4648bc1a554702ce086f5b27dabdf2bd2ccbad66a59b9e8679785",
  "briglia-disposable-vm-test-release-v1-167d04161da4648b",
  "127.0.0.1:47391", "briglia-mac-vm", "com.permaevidence.briglia.mac.vm",
  "driver-fault-point-", "installFromSettings", "/Users/bri/vmapp/private",
  "http://127.0.0.1:47393/api/accounts/authorize?",
];

// The existing controls must pass on their own. Only nm needs a stand-in for these inert files.
function fixture(dir, flavor, image = null) {
  const app = image ? join(image, "Briglia.app") : join(dir, "Scan Fixture.app");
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
    for (const target of [appPath, hostPath]) {
      writeFileSync(join(app, target), target === file ? Buffer.concat([clean, bytes]) : clean);
    }
    // Keep resources byte-for-byte intact, including a binary plist's header and offsets.
    writeFileSync(join(app, resource), file === resource ? bytes : clean);
    const result = spawnSync(scan, [app, flavor, "--unsigned", ...(image ? ["--dmg"] : [])], { encoding: "utf8",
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

test("the release scan checks the whole disk image without following the Applications link", () => {
  scratch(dir => {
    const image = join(dir, "mounted image");
    const check = fixture(dir, "release", image);
    const refuse = () => check(null, null, 1, "unexpected disk image layout");
    const link = join(image, "Applications");
    refuse();
    mkdirSync(link);
    refuse();
    rmSync(link, { recursive: true });
    writeFileSync(link, "/Applications");
    refuse();
    rmSync(link);
    for (const target of ["/Applications/", "../Applications", "/Applications\n"]) {
      symlinkSync(target, link);
      refuse();
      rmSync(link);
    }
    symlinkSync("/Applications", link);
    check(null, null, 0, "release-config check:");
    check(appPath, Buffer.from(marks[0]), 1, '"' + marks[0] + '" (vm)');
    const extra = join(image, ".DS_Store");
    writeFileSync(extra, "extra");
    refuse();
    rmSync(extra);
    const app = join(image, "Briglia.app"), other = join(dir, "other.app");
    renameSync(app, other);
    symlinkSync(other, app);
    refuse();
  });
});

test("release refuses real stories and standalone commands without VM policy text", () => {
  scratch(dir => {
    const check = fixture(dir, "release");
    check(resource, Buffer.from("install\0stopUsingApp\0checkForUpdates\0quit\0keepAwake\0cancelEarlierSignIn"),
      0, "release-config check:");
    check(resource, Buffer.from("snapshot available\0compress files"), 0, "release-config check:");
    for (const mark of ["showUpdateNotice", "keepAwakeOff", "keepAwakeOn", "setupAwake", "awakeBeforeOffChecked",
      "awakeOffChecked", "iphoneContinue", "pairing-consent", "telegramPaired", "vm-model", "--lab-script", "--lab-out",
      "routerKeyRendered", "chooserRendered", "routerSelected", "localActive", "routerActive", "vmLocalBinding"]) {
      check(resource, Buffer.from(mark), 1, '"' + mark + '"');
    }
    check(appPath, Buffer.from("setupAwake", "utf16le"), 1, '"setupAwake"');
    for (const story of ["14_look.lab", "b7_1_v4a_01_install.lab", "b7_4_v2_03_crash.lab",
      "b7_8_v8_nokey.lab", "b7_8_v8_haskey.lab", "b7_8_v8_reinstall.lab"]) {
      const contents = readFileSync(new URL("../../../App/Lab/" + story, import.meta.url));
      check(resource, contents, 1, '"story command"');
    }
    for (const [file, line] of [[hostPath, "vm showUpdateNotice"], [appPath, "vm terminalCommand"],
      [resource, "vm install"], [resource, "vm telegramAccept"],
      [appPath, "wait 45 provider=routerKeyRendered"], [appPath, "wait 45 provider=chooserRendered"],
      [appPath, "assert provider=routerSelected"],
      [appPath, "settings keepAwakeOff"], [hostPath, "settings keepAwakeOn"], [resource, "setup keepAwake on"],
      [resource, "sleep 8"], [resource, "shot 01-main"]]) {
      check(file, Buffer.from(line), 1, '"story command"');
      check(file, Buffer.from(line, "utf16le"), 1, '"story command"');
      check(file, Buffer.concat([Buffer.of(1), Buffer.from(line, "utf16le").swap16()]), 1, '"story command"');
    }
    for (const line of ["setup keepAwake off", "setup acceptTerms", "settings general", "settings agentMailEdit",
      "press stop", "banner move", "answer yes start", "answer no", "sleep 0.5", "wait 1.5 row=6", "cancelEarlier",
      "other\0shot on\0text", "answer no\0other"]) {
      check(resource, Buffer.from(line), 1, '"story command"');
    }
    writeFileSync(join(dir, "Scan Fixture.app", resource + ".lab"), "quit\n");
    check(null, null, 1, '"packaged lab story"');
  });
});

test("release checks each binary plist string and preserves UTF-16 string boundaries", () => {
  scratch(dir => {
    const check = fixture(dir, "release");
    const binaryPlist = value => execFileSync("/usr/bin/plutil", ["-convert", "binary1", "-o", "-", "-"], {
      input: '<plist version="1.0"><dict><key>items</key><array><string>' + value + '</string></array></dict></plist>',
    });
    for (const line of ["press stop", "shot on"]) {
      check(resource, binaryPlist(line), 1, '"story command"');
      const strings = Buffer.from("other\0" + line + "\0text", "utf16le");
      check(resource, strings, 1, '"story command"');
      check(resource, Buffer.concat([Buffer.of(1), strings.swap16()]), 1, '"story command"');
    }
    check(resource, binaryPlist("snapshot available"), 0, "release-config check:");
    check(resource, binaryPlist("compress files"), 0, "release-config check:");
    check(resource, Buffer.from("snapshot available\0compress files", "utf16le"), 0, "release-config check:");
    check(resource, Buffer.from("sh\0ot on\0pre\0ss stop", "utf16le"), 0, "release-config check:");
  });
});

test("release refuses standalone VM conditions while allowing shared production words", () => {
  scratch(dir => {
    const check = fixture(dir, "release");
    check(resource, Buffer.from("reinstalled\0answered\0earlier\0manifest:not_current\0ready\0clean\0off"), 0, "release-config check:");
    check(resource, Buffer.from("restoredStarter=off", "utf16le"), 1, '"story command"');
    check(resource, Buffer.from("provider=routerSelected", "utf16le"), 1, '"story command"');
    for (const condition of ["guest=reinstalled", "guest=answered", "signin=earlier", "notice=manifest:not_current",
      "updateCheck=ready", "updateDisplay=clean", "restoredStarter=off",
      "setup=openrouter-key", "setup=provider-choice", "provider=routerKeyRendered", "provider=chooserRendered",
      "provider=routerSelected", "provider=localActive", "provider=routerActive",
      "signin=paste", "notice=network:state", "notice=network:eligibility_503", "notice=up_to_date", "offer=1.0.2",
      "found=installed", "reinstall=copied", "reinstall=interference", "install=interrupted", "packs=ready", "leave=done", "media=openrouter",
      "provider=router", "pairing=consent", "pairing=paired", "action=installUpdate", "failure=proof_b", "transaction=rolled_back"]) {
      check(resource, Buffer.from(condition), 1, '"story command"');
    }
  });
});

test("release refuses VM driver names independently in resources and symbols", () => {
  for (const type of ["VMStory", "VMRun", "vmRecoveryNoticeIsClean", "vmSetupTrace", "vmRouterKeyMounted",
    "vmRouterPickerMounted", "vmRouterModelFieldMounted", "vmRouterDefault", "localActive"]) {
    scratch(dir => {
      const check = fixture(dir, "release");
      check("Contents/Resources/en.lproj/nested/fixture.bin", Buffer.from(type), 1, '"' + type + '"');
      writeFileSync(join(dir, "nm"), "#!/bin/sh\necho '0000 T _" + type + "'\n");
      check(null, null, 1, '"' + type + '"');
    });
  }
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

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
  "updateRow=legacy-offer", "skipSetupRouterKey", "setupServerActive",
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
  const vm = flavor === "vm" || flavor === "vm-b7";
  const tester = flavor === "tester";
  const symbols = tester ? ["LabScript", "labProbe", "labRoot"] : vm ? ["LabScript"] : [];
  writeFileSync(join(dir, "nm"), "#!/bin/sh\n" + symbols.map(s => "echo '0000 T _" + s + "'\n").join("") +
    'if [ -n "$EXTRA_SYMBOL" ]; then echo "0000 T _$EXTRA_SYMBOL"; fi\n', { mode: 0o700 });
  const clean = Buffer.from(["briglia-cli-release-v1-94d967bae0867c2e", "/releases/download/v{version}/",
    "1.2.840.113635.100.6.2.6", "1.2.840.113635.100.6.1.13", vm || tester ? "--lab-unregister" : "",
    ...(tester ? ["com.permaevidence.briglia.mac.test", ".local/briglia-tester", "bin/briglia-tester"] : [])
  ].join("\n") + "\n");
  return (file, bytes, expected, message, symbol = "", extra = []) => {
    for (const target of [appPath, hostPath]) {
      writeFileSync(join(app, target), target === file ? Buffer.concat([clean, bytes]) : clean);
    }
    // Keep resources byte-for-byte intact, including a binary plist's header and offsets.
    writeFileSync(join(app, resource), file === resource ? bytes : clean);
    const result = spawnSync(scan, [app, flavor, "--unsigned", ...(image ? ["--dmg"] : []), ...extra], { encoding: "utf8",
      env: { HOME: dir, TMPDIR: dir, PATH: dir + ":/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL: "C", EXTRA_SYMBOL: symbol } });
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
      "updateRow", "skipSetupRouterKey", "vm-cli-socket.log", "slash-upgrade",
      "awakeOffChecked", "iphoneContinue", "pairing-consent", "telegramPaired", "vm-model", "--lab-script", "--lab-out",
      "routerKeyRendered", "chooserRendered", "routerSelected", "localActive", "routerActive", "vmLocalBinding"]) {
      check(resource, Buffer.from(mark), 1, '"' + mark + '"');
    }
    check(appPath, Buffer.from("setupAwake", "utf16le"), 1, '"setupAwake"');
    for (const story of ["14_look.lab", "b7_1_v4a_01_install.lab", "b7_4_v2_03_crash.lab",
      "b7_5_v1_05_latest.lab", "b7_9_v9f_01_legacy.lab", "b7_9_v9f_02_install.lab", "b7_9_v9f_03_recover.lab",
      "b7_8_v8_nokey.lab", "b7_8_v8_haskey.lab", "b7_8_v8_reinstall.lab",
      "b7_10_v10_02_add.lab", "b7_10_v10_04_crash.lab", "b7_10_v10_07_delete.lab", "b7_10_v10_13_app_update.lab",
      "b7_10_v10_17_restart_asked.lab"]) {
      const contents = readFileSync(new URL("../../../App/Lab/" + story, import.meta.url));
      check(resource, contents, 1, '"story command"');
    }
    for (const [file, line] of [[hostPath, "vm showUpdateNotice"], [appPath, "vm terminalCommand"],
      [resource, "vm install"], [resource, "vm telegramAccept"],
      [resource, "vm skipSetupRouterKey"], [appPath, "assert updateRow=legacy-offer"],
      [hostPath, "wait 60 updateRow=legacy"],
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
    // Functions of the ordinary app that share a name with a guest helper or a driver command.
    check(appPath, Buffer.from("observeTurn\0sameIntent\0terminalCommands"), 0, "release-config check:");
    for (const symbol of ["$s9BrigliaUI10BreeMotionV11observeTurnyy", "$s7HostKit15DisplayActivityV10sameIntentySb",
      "$s9BrigliaUI10LeaveRulesO16terminalCommandsySay"]) {
      check(null, null, 0, "release-config check:", symbol);
    }
    check(resource, Buffer.from("restoredStarter=off", "utf16le"), 1, '"story command"');
    check(resource, Buffer.from("provider=routerSelected", "utf16le"), 1, '"story command"');
    check(resource, Buffer.from("updateRow=legacy", "utf16le"), 1, '"story command"');
    for (const condition of ["guest=reinstalled", "guest=answered", "signin=earlier", "notice=manifest:not_current",
      "updateCheck=ready", "updateDisplay=clean", "restoredStarter=off",
      "updateRow=legacy", "updateRow=legacy-offer", "setup=openrouter-skip", "provider=setupServerActive",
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
    "vmSocketCategory", "vmSocketRecord",
    "vmRouterPickerMounted", "vmRouterModelFieldMounted", "vmRouterDefault", "localActive", "15terminalCommand"]) {
    scratch(dir => {
      const check = fixture(dir, "release");
      check("Contents/Resources/en.lproj/nested/fixture.bin", Buffer.from(type), 1, '"' + type + '"');
      writeFileSync(join(dir, "nm"), "#!/bin/sh\necho '0000 T _" + type + "'\n");
      check(null, null, 1, '"' + type + '"');
    });
  }
});

for (const flavor of ["release", "tester"]) {
  test(flavor + " refuses guest story ids in content, filenames and numbered evidence directories", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const nested = join(dir, "Scan Fixture.app/Contents/Resources/en.lproj/nested");
      for (const [step, id] of [[1, "5_v1_05_latest"], [2, "9_v9f_01_legacy"],
        [3, "9_v9f_02_install"], [4, "9_v9f_03_recover"]]) {
        const failure = 'FAILED: a ' + flavor + ' build carries "' + id + '" (vm)';
        check(resource, Buffer.from(id), 1, failure);
        const file = join(nested, id + ".log");
        writeFileSync(file, "");
        check(null, null, 1, failure);
        rmSync(file);
        for (const number of [step, 12]) {
          const folder = join(nested, number + "-" + id);
          mkdirSync(folder);
          check(null, null, 1, failure);
          rmSync(folder, { recursive: true });
        }
      }
      check(null, null, 0, flavor + "-config check:");
    });
  });

  test(flavor + " refuses the guest provider and other paths on its listener independently", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const failure = 'FAILED: a ' + flavor + ' build carries "127.0.0.1:47393" (vm)';
      for (const path of ["/v1", "/v1/models", "/v1/chat/completions", "/bot", "/telegram/bot",
        "/.well-known/openid-configuration", "/jwks", "/revoke", "/api/accounts/authorize",
        "/api/accounts/oauth/token", ""]) {
        check(resource, Buffer.from("http://127.0.0.1:47393" + path), 1, failure);
      }
      check(appPath, Buffer.from("http://127.0.0.1:47393/v1", "utf16le"), 1, failure);
    });
  });

  test(flavor + " refuses isolated VM commands, conditions and driver literals", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const failure = mark => 'FAILED: a ' + flavor + ' build carries "' + mark + '" (vm)';
      for (const line of ["vm install", "vm skipSetupRouterKey", "vm server", "vm serverSave",
        "vm providerClose", "vm showUpdateNotice", "vm openrouter", "vm serverModels", "vm checkForUpdates",
        "vm telegramAccept", "cancelEarlier", "answer yes installUpdate", "assert updateRow=legacy-offer",
        "assert provider=routerSelected", "assert updateDisplay=clean", "wait 45 provider=ready", "wait 45 provider=checking",
        "wait 150 provider=setupServerActive", "wait 60 updateRow=legacy", "wait 20 action=start",
        "wait 40 version=1.0.2", "action=start", "version=1.0.2", "offer=1.0.2", "transaction=verified",
        "transaction=complete", "updateCheck=ready", "updateDisplay=clean", "restoredStarter=off",
        "guest=reinstalled", "signin=earlier", "notice=network:state", "reinstall=copied", "install=interrupted",
        "packs=ready", "leave=done", "media=openrouter", "provider=ready", "pairing=consent", "failure=proof_b"]) {
        check(resource, Buffer.from(line), 1, failure("story command"));
      }
      check(hostPath, Buffer.from("vm server", "utf16le").swap16(), 1, failure("story command"));
      check(resource, Buffer.from("setup next\nvm server\nquit"), 1, failure("story command"));
      for (const mark of ["vm-model", "showUpdateNotice", "routerFile", "serverFile", "telegramFile",
        "providerAdd", "providerClose", "serverSave", "routerSave", "voiceKey", "routerKeyRendered",
        "chooserRendered", "routerSelected", "localActive", "routerActive", "vmLocalBinding", "interruptChild",
        "pasteCallback", "iphoneContinue", "simulateScan", "pairedDone", "pairing-consent", "telegramBegin",
        "telegramStart", "telegramAccept", "telegramReject", "telegramWait", "telegramPaired", "15terminalCommand",
        "setupAwake", "awakeBeforeOffChecked", "awakeOffChecked"]) {
        check(resource, Buffer.from(mark), 1, failure(mark));
      }
    });
  });

  test(flavor + " refuses each VM-only update marker, symbol and staged signing descriptor", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const failure = mark => 'FAILED: a ' + flavor + ' build carries "' + mark + '" (vm)';
      check(null, null, 0, flavor + "-config check:");
      if (flavor === "tester") {
        check(resource, Buffer.from("--lab-script\n--lab-out\nsetup next\nwait 10 row=6\npress stop\nshot main\nquit"),
          0, "tester-config check:");
      }
      for (const mark of ["updateRow", "updateRow=legacy-offer", "skipSetupRouterKey", "setupServerActive",
        "setup=openrouter-skip", "vm-cli-socket.log", "slash-upgrade", "vm-v9f-record-sockets",
        "b7-cli-", "STAGED.json", "cli-latest.json", "cli-socket.log", "latest-installed", "legacy-after",
        "shot legacy", "b7_5_v1_05_latest", "b7_9_v9f_", "v1_latest", "legacy_cli", "legacy_socket",
        "legacyOwner", "cliFile", "stage_cli.mjs", "cli.mjs", "B7_CLI_ID", "B7_CLI_PUBLIC_HEX",
        "10_v10_", "several.sh", "several.mjs", "v10-engines", "workMended", "passwordAccepted", "vmAssistant",
        "vmPasswordAccepted"]) {
        check(resource, Buffer.from(mark), 1, failure(mark));
      }
      check(resource, Buffer.from("updateRow=legacy", "utf16le"), 1, failure("updateRow"));
      check(appPath, Buffer.from("updateRow=unknown"), 1, failure("updateRow"));
      check(hostPath, Buffer.from("setup=openrouter-skip", "utf16le").swap16(), 1, failure("setup=openrouter-skip"));
      check(appPath, Buffer.from("provider=setupServerActive"), 1, failure("setupServerActive"));
      check(hostPath, Buffer.from("b7-cli-0123456789abcdef"), 1, failure("b7-cli-"));
      for (const name of ["vmSocketCategory", "vmSocketRecord", "vmSocketEnabled"]) {
        check(resource, Buffer.from(name), 1, failure(name));
        check(null, null, 1, failure(name), name);
      }
      const descriptor = JSON.stringify({ keyId: "independent", pub: "ab".repeat(32) });
      for (const encoding of ["utf8", "utf16le"]) {
        check(resource, Buffer.from(descriptor, encoding), 1, failure("staged CLI public key"));
      }
      writeFileSync(join(dir, "Scan Fixture.app/Contents/Resources/en.lproj/nested/STAGED.json"), "{}");
      check(null, null, 1, failure("staged CLI public key"));
    });
  });
}

test("tester accepts shared LabScript settings, waits and actions", () => {
  scratch(dir => {
    const check = fixture(dir, "tester");
    check(resource, Buffer.from("--lab-status\nsettings keepAwakeOff\nsettings keepAwakeOn\nsetup keepAwake on\n" +
      "wait 15 found=installed\nwait 10 setup=done\nwait 10 awake=working\nanswer yes start\nanswer no\n" +
      "banner move\nsleep 0.5\nshot main\nquit"), 0, "tester-config check:");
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

test("the B7 build requires the CLI socket recorder alongside the test policy", () => {
  scratch(dir => {
    const check = fixture(dir, "vm-b7");
    const controls = [...marks, String.raw`^[0-9]+\.[0-9]+\.[0-9]+-dev$`, "vm-v9f-record-sockets", "b7-cli-"];
    check(appPath, Buffer.from(controls.join("\0")), 1, 'cannot see "vm-cli-socket.log"');
    check(appPath, Buffer.from([...controls, "vm-cli-socket.log"].join("\0")), 0, "vm-b7-config check:");
    for (const missing of ["vm-v9f-record-sockets", "b7-cli-"]) {
      const present = [...controls.filter(mark => mark !== missing), "vm-cli-socket.log"];
      check(appPath, Buffer.from(present.join("\0")), 1, 'cannot see "' + missing + '"');
    }
  });
});

const v9Commands = ["v9HoldProviderTurn", "v9SubmitPhoneRequest", "v9WaitingObserved"];
const v9Policy = ["b7-cli-v9-guest-key-", "http://127.0.0.1:47391/v9-cli"];
const v9Guest = ["guest=v9-provider-busy", "guest=v9-resumed"];
const v9Rows = ["both", "off", "saved", "installed", "managed", "waiting", "done", "partial"].map(s => "updateRow=v9-" + s);
const v9Stories = ["a_both", "a_recover", "b_busy", "c_phone", "d_off", "d_saved", "d_start", "e_partial", "e_retry"];

test("V9 preparation requires each unified row and driver command in the signed VM build", () => {
  scratch(dir => {
    const check = fixture(dir, "vm-b7");
    const v9 = [...v9Commands, ...v9Rows, ...v9Policy, ...v9Guest];
    const controls = [...marks, String.raw`^[0-9]+\.[0-9]+\.[0-9]+-dev$`, "vm-v9f-record-sockets", "b7-cli-", "vm-cli-socket.log"];
    const bytes = omit => Buffer.from([...controls, ...v9.filter(s => s !== omit)].join("\0"));
    check(appPath, bytes(), 0, "vm-b7-config check:", "", ["--v9"]);
    for (const mark of v9) check(appPath, bytes(mark), 1, 'cannot see "' + mark + '"', "", ["--v9"]);
  });
});

for (const flavor of ["release", "tester"]) {
  test(flavor + " refuses V9 driver, guest controls and signing inputs independently", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      check(null, null, 0, flavor + "-config check:");
      check(null, null, 1, '"vmUnifiedRow"', "vmUnifiedRow");
      for (const mark of ["vmUnifiedRow", ...v9Commands, ...v9Rows, ...v9Policy, ...v9Guest, "b7-v9-", "v9-pin.json", "v9-pair",
        "v9-cli", "b7-v9-engine", "prepare_v9.py", "v9.sh", "v9.mjs", "v9-evidence.mjs", "v9_probe",
        "v9_story", "v9_complete", "V9 held turn", "v9 order verified", "starter_killed_daemon_alive",
        "daemon_ended", "127.0.0.1:47394", "127.0.0.1:47395", "v9-hold", "v9-submit", "v9-observed",
        "v9-device", "v9-relays", "v9-inflight", "v9-release", "v9-released", "v9-disconnected",
        "v9-result.json", "v9-phone.json", "v9-recovery.json", "v9-rollback.json", "v9-waited", "v9-retry",
        "v9_observer", "--v9", "v9-busy", "v9-provider-busy", "v9-resumed", "v9-first", "v9-second", "v9-old",
        "v9-new", "v9-deferred", "v9-finished", "v9-selection", "v9-settled", "v9-turn", "v9-stage", "v9-baseline",
        "v9-finish", "v9-0.2.84", "v9-0.2.85", "v9-phone", ...v9Rows.map(s => s.split("=")[1])]) {
        check(resource, Buffer.from(mark, "utf16le"), 1, '"' + mark + '" (vm)');
      }
      for (const command of [...v9Commands.map(s => "vm " + s), ...v9Rows, ...v9Guest]) {
        check(hostPath, Buffer.from(command), 1, '"story command"');
      }
      check(resource, Buffer.from(JSON.stringify({ pub: "aa".repeat(32), keyId: "renamed" })), 1, '"staged CLI public key"');
    });
  });
  test(flavor + " refuses each V9 script, bare story id and evidence directory", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const nested = join(dir, "Scan Fixture.app/Contents/Resources/en.lproj/nested");
      for (const story of v9Stories) {
        const id = "9_v9" + story, name = "b7_" + id + ".lab";
        const fail = '"' + id.slice(0, 6) + '" (vm)';
        check(resource, readFileSync(new URL("../../../App/Lab/" + name, import.meta.url)), 1, '"story command"');
        check(resource, Buffer.from(id), 1, fail);
        writeFileSync(join(nested, name), "");
        check(null, null, 1, fail);
        rmSync(join(nested, name));
        const folder = join(nested, "12-" + id);
        mkdirSync(folder);
        check(null, null, 1, fail);
        rmSync(folder, { recursive: true });
      }
    });
  });
}

const v9Runs = [["V9a", "both"], ["V9b", "busy"], ["V9c", "phone"], ["V9c", "starter_killed_daemon_alive"],
  ["V9c", "daemon_ended"], ["V9d", "off"], ["V9e", "partial"]];
const v9Helpers = ["V9Interruption", "V9InterruptionTests", "V9Tests", "V9_GUEST", "B7_V9_DAEMON_SHA256",
  "observe_busy", "v9Clock", "v9Reply", "check_v9_observations", "observeInterruption", "phoneExecution",
  "phoneAudit", "busyArtifact", "beforeBusyArtifact", "observeBusy", "function observeTurn", "turnRequest", "idleSpan",
  "function sameIntent", "beforeMac", "v9Downloads", "v9PublicEvidence", "v9Write", "v9_payload", "v9_public_files",
  "v9_transfer", "test_v9_", "testV9", "testVMStoryV9", "v9ChannelChecks", "v9InterruptionChecks", "v9ExportChecks"];
const v9Private = ["launch", "cut", "once", "interrupted", "restart", "ended", "accepted", "turn-end",
  "checking", "clock-error", "artifact", "public"].map(name => "v9-" + name);
const v9Fields = [["heldMillis", "idleMillis"], ["artifactID", "artifactMillis"], ["endWork", "checkingWork"],
  ["checkingID", "checkingOwner"], ["checkingOwner", "checkingImage"], ["shown", "stored", "chatEnds", "reconciled"],
  ["endedBy", "endedDaemon"], ["orphanImage", "seenImage"], ["restartIntent", "updateHandover"],
  ["successor", "newImage"], ["starter", "newDaemon", "survived"], ["interruption", "replacement", "endedBy"]];

test("V9 observer preparation requires the interruption command in the main executable", () => {
  scratch(dir => {
    const check = fixture(dir, "vm-b7");
    const controls = [...marks, String.raw`^[0-9]+\.[0-9]+\.[0-9]+-dev$`, "vm-v9f-record-sockets", "b7-cli-",
      "vm-cli-socket.log", ...v9Commands, ...v9Rows, ...v9Policy, ...v9Guest];
    const args = ["--v9", "--v9-observers"];
    const bytes = Buffer.from([...controls, "--v9-interrupt"].join("\0"));
    check(appPath, bytes, 0, "vm-b7-config check:", "", args);
    check(appPath, Buffer.from(controls.join("\0")), 1, "missing --v9-interrupt", "", args);
    for (const file of [hostPath, resource]) check(file, bytes, 1, "missing --v9-interrupt", "", args);
  });
});

for (const flavor of ["release", "tester"]) {
  test(flavor + " refuses V9 archives and all seven retained run prefixes without a parent marker", async () => {
    const { gzipSync } = await import("node:zlib");
    scratch(dir => {
      const check = fixture(dir, flavor);
      const nested = join(dir, "Scan Fixture.app/Contents/Resources/en.lproj/nested");
      check(resource, Buffer.from("0.2.84\0" + "0.2.85\0briglia-macos-arm64.tar.gz\0revision\0V9f-legacy-b7-"), 0,
        flavor + "-config check:");
      for (const name of ["0.2.84.tgz", "0.2.85.tgz"]) {
        const path = join(nested, name);
        writeFileSync(path, gzipSync("inert"));
        check(null, null, 1, '"' + name + '" (vm)');
        rmSync(path);
        check(hostPath, Buffer.from(name, "utf16le").swap16(), 1, '"' + name + '" (vm)');
      }
      const header = Buffer.alloc(512);
      header.write("b7-v9-engine");
      check(resource, gzipSync(header), 1, '"V9 evidence"');
      check(resource, gzipSync("ordinary"), 0, flavor + "-config check:");
      for (const [suite, scenario] of v9Runs) {
        const prefix = suite + "-" + scenario + "-b7-";
        const path = join(nested, prefix + "a".repeat(32));
        mkdirSync(path);
        check(null, null, 1, '"' + prefix + '" (vm)');
        rmSync(path, {recursive: true});
        check(appPath, Buffer.from(prefix), 1, '"' + prefix + '" (vm)');
      }
      check(null, null, 0, flavor + "-config check:");
    });
  });

  test(flavor + " refuses renamed V9 results and scoped observer evidence in bytes and plists", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const plist = fields => execFileSync("/usr/bin/plutil", ["-convert", "binary1", "-o", "-", "-"], {
        input: '<plist version="1.0"><array><dict>' + fields + '</dict></array></plist>',
      });
      const shared = ["binding", "single", "Stamp", "Launch", "Sample", "Request", "Restart", "End", "launched",
        "persisted", "ended", "orphan", "handover", "delivered", "exited", "chat-end", "show", "stored",
        "image", "generation", "target", "writer", "original", "exit", "ack", "completed",
        ...v9Fields.flat().map(field => JSON.stringify({[field]: 1}))];
      check(resource, Buffer.from(shared.join("\0")), 0, flavor + "-config check:");
      check(resource, Buffer.from('[{"suite":"V9a"},{"scenario":"both"},{"suite":"V9d","scenario":"busy"}]'),
        0, flavor + "-config check:");
      check(resource, plist("<key>suite</key><string>V9c</string><key>scenario</key><string>other</string>"),
        0, flavor + "-config check:");
      for (const [suite, scenario] of v9Runs) {
        const reversed = '{\n "scenario" : "' + scenario + '", "extra": {},\t"suite" : "' + suite + '"\n}';
        check(resource, Buffer.from(JSON.stringify({suite, scenario})), 1, '"V9 evidence"');
        check(appPath, Buffer.from(JSON.stringify({scenario, suite}).slice(1, -1)), 1, '"V9 evidence"');
        check(resource, Buffer.from(reversed, "utf16le"), 1, '"V9 evidence"');
        check(hostPath, Buffer.concat([Buffer.of(1), Buffer.from(reversed, "utf16le").swap16()]), 1, '"V9 evidence"');
        check(resource, plist("<key>scenario</key><string>" + scenario + "</string><key>suite</key><string>" +
          suite + "</string>"), 1, '"V9 evidence"');
      }
      for (const fields of v9Fields) {
        const text = JSON.stringify({nested: Object.fromEntries(fields.map(k => [k, 1]))});
        check(resource, Buffer.from(text), 1, '"V9 evidence"');
      }
      for (const command of ["status\nchat\nquit\n", String.raw`status\nchat\nquit\n`]) {
        check(appPath, Buffer.from(command, "utf16le"), 1, '"V9 evidence"');
      }
    });
  });

  test(flavor + " refuses independent V9 observer names, resources and symbols", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const nested = join(dir, "Scan Fixture.app/Contents/Resources/en.lproj/nested");
      check(null, null, 0, flavor + "-config check:");
      for (const mark of [...v9Private, "--v9-interrupt", "--v9-observers", "V9Interruption.swift", "V9InterruptionTests.swift",
        "v9-channel.fixture.mjs", ...v9Helpers]) {
        const failure = '"' + mark + '" (vm)';
        check(resource, Buffer.from(mark, "utf16le"), 1, failure);
        if (v9Helpers.includes(mark)) check(null, null, 1, failure, mark);
        else {
          const path = join(nested, mark);
          writeFileSync(path, "");
          check(null, null, 1, failure);
          rmSync(path);
        }
      }
      check(null, null, 0, flavor + "-config check:");
    });
  });

  test(flavor + " refuses B7_V9_SOURCE and v9BusyChannelChecks independently", () => {
    scratch(dir => {
      const check = fixture(dir, flavor);
      const nested = join(dir, "Scan Fixture.app/Contents/Resources/en.lproj/nested");
      for (const mark of ["B7_V9_SOURCE", "v9BusyChannelChecks"]) {
        const failure = 'FAILED: a ' + flavor + ' build carries "' + mark + '" (vm)';
        check(null, null, 0, flavor + "-config check:");
        check(resource, Buffer.from(mark), 1, failure);
        check(resource, Buffer.from(mark, "utf16le"), 1, failure);
        check(resource, Buffer.from(mark, "utf16le").swap16(), 1, failure);
        const path = join(nested, mark);
        writeFileSync(path, "");
        check(null, null, 1, failure);
        rmSync(path);
        check(null, null, 1, failure, mark);
        check(null, null, 0, flavor + "-config check:");
      }
    });
  });
}

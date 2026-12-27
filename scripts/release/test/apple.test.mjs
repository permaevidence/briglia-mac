// All Apple and filesystem-tool invocations here are in-process stubs.
// No PATH changes, keychain, mounts, developer tools or Apple traffic.
// Only testRealToolsReadTheSignedRights asks the real codesign and plutil,
// about a small copy that it signs without a certificate.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { test } from "node:test";
import { join, basename } from "node:path";
import { cpSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, readlinkSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { bundle, expectedFiles, requirement, team, starter, sha256, read, releaseTag, stamp } from "../config.mjs";
import { appEntitlements, createRunner, inventory, scratch, signedRights, Refused, appPath, hostPath } from "../bundle.mjs";
import { digest } from "../github.mjs";
import { signCandidate, signingTools } from "../sign.mjs";
import { verifyCandidate, pair } from "../verify.mjs";

const ctx = { product: "briglia-mac-staging", sequence: 17, version: "2.0.1" };
const commit = "a".repeat(40);
const env = { GITHUB_SHA: commit, P12_BASE64: "dGVzdA==", P12_PASSWORD: "test", ASC_PRIVATE_KEY: "test",
  ASC_KEY_ID: "test", ASC_ISSUER_ID: "test" };
const identities = `${"A".repeat(40)} Developer ID Application: test (${team})\n  1 valid identities found`;
const initialKeychains = ["/Users/test/Library/Keychains/login.keychain-db", "/Library/Keychains/Other Keys.keychain-db"];
const fields = { CFBundleShortVersionString: ctx.version, CFBundleVersion: "17",
  CFBundleIdentifier: bundle, CFBundleDisplayName: "Briglia Staging", LSMinimumSystemVersion: "15.0" };
function inFolder(testBody, product = ctx.product) {
  scratch(dir => {
    const old = process.cwd();
    process.chdir(dir);
    try {
      const app = "Briglia.app";
      mkdirSync(join(app, "Contents/MacOS"), { recursive: true });
      for (const file of [appPath, hostPath]) writeFileSync(join(app, file), "test executable");
      writeFileSync(join(app, "Contents/Info.plist"), JSON.stringify({ ...fields,
        CFBundleDisplayName: product === "briglia-mac" ? "Briglia" : "Briglia Staging" }));
      writeFileSync("assembly.tar", "fake archive");
      const build = { ...ctx, product, commit, archive: digest(Buffer.from("fake archive")), inventory: sha256(inventory(app)) };
      testBody(app, build);
    } finally { process.chdir(old); }
  });
}

function tools(app, fail = false, product = ctx.product) {
  const events = [], controls = [];
  const search = { paths: [...initialKeychains] };
  let secret, mount, volume, destination;
  function refuse(tool) {
    controls.push(tool);
    throw new Refused("stub refused");
  }
  function stub(tool, ...args) {
    const last = args.at(-1);
    events.push([tool, args[0], last]);
    if (tool === "tar") {
      cpSync(app, join(last, app), { recursive: true });
      writeFileSync(join(last, "assembly.sha256"), inventory(app));
    } else if (tool === "security") {
      if (args[0] === "import") secret = args[1];
      if (args[0] === "list-keychains") {
        assert.deepEqual(args.slice(1, 3), ["-d", "user"]);
        if (args.length === 3) return search.paths.map(path => `    "${path}"  \n`).join("\n");
        assert.equal(args[3], "-s");
        search.paths = args.slice(4);
      }
      if (args[0] === "find-identity") return identities;
      if (args[0] === "delete-keychain") search.atDeletion = [...search.paths];
    } else if (tool === "ditto") {
      if (args[0] === "-c") writeFileSync(last, "ZIP");
      else if (args[0] === "-x") {
        assert.deepEqual(args, ["-x", "-k", join(process.cwd(), "candidate", expectedFiles(ctx.version, product)[0]), last]);
        cpSync(app, join(last, app), { recursive: true });
      } else cpSync(app, last, { recursive: true });
    } else if (tool === "hdiutil") {
      if (args[0] === "create") {
        volume = args[args.indexOf("-volname") + 1];
        const source = args[args.indexOf("-srcfolder") + 1];
        assert.deepEqual(readdirSync(source).sort(), ["Applications", "Briglia.app"]);
        assert(lstatSync(join(source, app)).isDirectory());
        destination = readlinkSync(join(source, "Applications"));
        assert.equal(destination, "/Applications");
        writeFileSync(last, "DMG");
      } else if (args[0] === "attach") {
        mount = args[4];
        assert.deepEqual(args, ["attach", "-readonly", "-nobrowse", "-mountpoint", mount,
          join(process.cwd(), "candidate", expectedFiles(ctx.version, product)[1])]);
        cpSync(app, join(mount, app), { recursive: true });
        symlinkSync(destination, join(mount, "Applications"));
      } else {
        assert.deepEqual(args, ["detach", mount]);
        mount = undefined;
      }
    } else if (tool === "diskutil") {
      assert.deepEqual(args, ["info", "-plist", mount]);
      return JSON.stringify({ VolumeName: volume });
    } else if (tool === "xcrun" && args[0] === "notarytool") {
      assert(args.includes("--wait"));
      if (fail) throw new Error("stub notary refusal");
      return '{"status":"Accepted"}';
    } else if (tool === "plutil") {
      const text = readFileSync(last, "utf8");
      // Like the real one: a list for people is refused.
      const plist = text === appEntitlements ? { "com.apple.security.device.audio-input": true } : JSON.parse(text);
      if (args[0] === "-convert") return JSON.stringify(plist);
      if (args[0] === "-extract") {
        assert.deepEqual(args, ["-extract", args[1], "raw", last]);
        return plist[args[1]];
      }
      assert.deepEqual(args, ["-replace", args[1], "-string", "forged", last]);
      writeFileSync(last, JSON.stringify({ ...plist, [args[1]]: args[3] }));
    } else if (tool === "scripts/release_config_check.sh") {
      const [path] = args;
      assert.deepEqual(args, [path, "release", "--unsigned", ...(mount ? ["--dmg"] : [])]);
      if (JSON.parse(readFileSync(join(path, "Contents/Info.plist"))).CFBundleIdentifier !== bundle) refuse(tool);
    } else if (tool === "codesign" && args[0] === "--force") {
      assert(args.includes("--timestamp") && args.includes("runtime"));
      const rights = args.indexOf("--entitlements");
      if (last.endsWith(".app")) {
        assert(rights >= 0);
        const plist = readFileSync(args[rights + 1], "utf8");
        assert.match(plist, /<key>com\.apple\.security\.device\.audio-input<\/key><true\/>/);
        assert.equal(plist.match(/<key>/g).length, 1);
      } else assert.equal(rights, -1);
      // macOS 15 also needs the explicit --keychain on the user search list.
      const index = args.indexOf("--keychain");
      if (index < 0 || !search.paths.includes(args[index + 1])) {
        throw new Refused("The specified item could not be found in the keychain.");
      }
    } else if (tool === "xcrun" && args[1] === "staple") {
      assert.equal(args[0], "stapler");
    } else {
      const host = basename(last) === "BrigliaHost";
      const file = last.endsWith(".app") ? join(last, appPath) : last;
      if (tool === "spctl") assert.deepEqual(args, ["--assess", "--type", "execute", "-vv", last]);
      else if (tool === "xcrun") assert.deepEqual(args, ["stapler", "validate", last]);
      else {
        assert.equal(tool, "codesign");
        if (args[1] === "--entitlements") {
          assert.deepEqual(args, ["-d", "--entitlements", "-", "--xml", last]);
          return host ? "" : appEntitlements;
        }
        if (args[0] === "-d") assert.deepEqual(args, ["-d", "--verbose=4", last]);
        else if (args[2]?.startsWith("-R=")) {
          const id = host ? starter : bundle;
          assert.deepEqual(args, ["--verify", "--strict", args[2], last]);
          if (args[2] === "-R=" + requirement(id + ".other")) throw new Refused("wrong identity");
          assert.equal(args[2], "-R=" + requirement(id));
        } else if (last.endsWith(".dmg")) assert.deepEqual(args, ["--verify", "--strict", last]);
        else assert.deepEqual(args, ["--verify", "--deep", "--strict", last]);
      }
      if (readFileSync(file, "utf8") === "forged") refuse(tool);
      if (tool === "spctl") return "source=Notarized Developer ID";
      if (tool === "codesign" && args[0] === "-d") return "CDHash=" + (host ? "a" : "b").repeat(40);
    }
    return "";
  }
  return { stub, events, controls, search, cleaned: () => secret && !existsSync(secret) &&
    events.some(([name, arg]) => name === "security" && arg === "delete-keychain") };
}

function captureLog(t) {
  const lines = [];
  t.mock.method(console, "log", (...args) => lines.push(args));
  t.mock.method(console, "error", (...args) => lines.push(args));
  return lines;
}

test("testCodesignOutputIsAlwaysPrinted", t => {
  const lines = captureLog(t);
  for (const status of [0, 1]) {
    const stdout = "public output " + status, stderr = "public diagnostic " + status;
    const run = createRunner((tool, args, options) => {
      const { HOME, TMPDIR, DEVELOPER_DIR } = process.env;
      assert.deepEqual(options.env, { HOME, TMPDIR, DEVELOPER_DIR, PATH: "/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL: "C" });
      return { status, stdout, stderr };
    });
    const sign = () => run("codesign", "--force", "unprinted-argument");
    if (status === 0) assert.equal(sign(), stdout + "\n" + stderr);
    else assert.throws(sign, Refused);
    assert.deepEqual(lines.splice(0), [["codesign stdout: " + stdout], ["codesign stderr: " + stderr]]);
  }
});

test("testCredentialToolsStaySilent", t => {
  const lines = captureLog(t);
  const secret = "sentinel-secret";
  for (const status of [0, 1]) {
    const privateTool = createRunner(() => ({ status, stdout: secret + "-out", stderr: secret + "-err" }));
    for (const [tool, command] of [["security", "import"], ["xcrun", "notarytool"]]) {
      const invoke = () => privateTool(tool, command, secret + "-argument");
      if (status === 0) invoke();
      else assert.throws(invoke, { message: tool + " refused " + command });
      assert.deepEqual(lines, []);
    }
    const publicTool = createRunner(() => ({ status, stdout: "unused output", stderr: "diagnostic" }));
    for (const name of ["tar", "ditto", "hdiutil", "spctl", "xcrun stapler"]) {
      const invoke = () => publicTool(...name.split(" "), "unprinted-argument");
      if (status === 0) invoke();
      else assert.throws(invoke, Refused);
      assert.deepEqual(lines.splice(0), status === 0 ? [] : [[name + " stderr: diagnostic"]]);
    }
  }
});

test("testTheKeychainNeverLocksDuringSigning", () => {
  inFolder((app, build) => {
    const fake = tools(app), calls = [];
    signCandidate(ctx, build, "--test", (tool, ...args) => {
      calls.push([tool, ...args]);
      return fake.stub(tool, ...args);
    }, env);
    const dir = calls[0].at(-1), chain = join(dir, "temporary.keychain-db");
    const pass = calls[1][3];
    assert.deepEqual(calls.slice(1, 9), [
      ["security", "create-keychain", "-p", pass, chain],
      ["security", "set-keychain-settings", chain],
      ["security", "unlock-keychain", "-p", pass, chain],
      ["security", "import", join(dir, "identity.p12"), "-k", chain, "-P", env.P12_PASSWORD, "-T", "/usr/bin/codesign"],
      ["security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", pass, chain],
      ["security", "list-keychains", "-d", "user"],
      ["security", "list-keychains", "-d", "user", "-s", chain, ...initialKeychains],
      ["security", "find-identity", "-v", "-p", "codesigning", chain],
    ]);
    assert.deepEqual(calls.slice(9, -2).map(call => call.slice(0, 2)), [
      ["codesign", "--force"], ["codesign", "--force"], ["ditto", "-c"],
      ["xcrun", "notarytool"], ["xcrun", "stapler"], ["ditto", "-c"], ["ditto", join(dir, app)],
      ["hdiutil", "create"], ["codesign", "--force"], ["xcrun", "notarytool"], ["xcrun", "stapler"],
      ["codesign", "-d"], ["codesign", "-d"],
    ]);
    for (const call of calls.filter(([tool, arg]) => tool === "codesign" && arg === "--force")) {
      assert.deepEqual(call.slice(2, 9), ["--options", "runtime", "--timestamp", "--keychain", chain, "--sign", "A".repeat(40)]);
    }
    assert.deepEqual(calls.slice(-2), [
      ["security", "list-keychains", "-d", "user", "-s", ...initialKeychains],
      ["security", "delete-keychain", chain],
    ]);
    assert.deepEqual(fake.search.atDeletion, initialKeychains);
    assert.deepEqual(fake.search.paths, initialKeychains);
    assert(fake.cleaned());
  });
  inFolder((app, build) => {
    const fake = tools(app);
    assert.throws(() => signCandidate(ctx, build, "--test", (tool, ...args) => {
      if (tool === "security" && args[0] === "set-keychain-settings") throw new Refused("settings failed");
      return fake.stub(tool, ...args);
    }, env), /settings failed/);
    const chain = fake.events[1][2];
    assert.deepEqual(fake.events.slice(1), [["security", "create-keychain", chain], ["security", "delete-keychain", chain]]);
  });
});

test("testTheSearchListIsRestoredWhenSigningFails", t => {
  const lines = captureLog(t);
  inFolder((app, build) => {
    const fake = tools(app);
    const refusal = new Refused("codesign refused");
    const sign = () => signCandidate(ctx, build, "--test", (tool, ...args) => {
      if (tool === "codesign") throw refusal;
      return fake.stub(tool, ...args);
    }, env);
    assert.throws(sign, error => error === refusal);
    const chain = fake.events[1][2];
    assert.deepEqual(fake.search.atDeletion, initialKeychains);
    assert.deepEqual(fake.events.at(-1), ["security", "delete-keychain", chain]);
    assert(fake.cleaned());
    assert.deepEqual(lines, [[identities]]);
  });
});

test("testACleanupFailureNeverMasksTheError", t => {
  const lines = captureLog(t);
  const restore = "could not restore the keychain search list";
  const remove = "could not delete the temporary keychain";
  for (const { failure, failRestore, failDelete, expected } of [
    { failure: "codesign", failRestore: true, failDelete: true, expected: [identities, restore, remove] },
    { failRestore: true, expected: [identities, restore] },
    { failDelete: true, expected: [identities, remove] },
    { failure: "read", expected: [] },
    { failure: "set", expected: [] },
  ]) {
    inFolder((app, build) => {
      const fake = tools(app), writes = [], deletions = [];
      const original = new Refused("original refusal");
      const sign = () => signCandidate(ctx, build, "--test", (tool, ...args) => {
        if (tool === "codesign" && failure === "codesign") throw original;
        if (tool === "security" && args[0] === "list-keychains") {
          if (args.length === 3 && failure === "read") throw original;
          if (args[3] === "-s") {
            writes.push(args.slice(4));
            if (writes.length === 2 && failRestore) throw new Error("private restore diagnostic");
            if (writes.length === 1 && failure === "set") {
              fake.stub(tool, ...args); // The write took effect before security failed.
              throw original;
            }
          }
        }
        if (tool === "security" && args[0] === "delete-keychain") {
          deletions.push(args[1]);
          if (failDelete) throw new Error("private delete diagnostic");
        }
        return fake.stub(tool, ...args);
      }, env);
      if (failure) assert.throws(sign, error => error === original);
      else assert.equal(sign().commit, commit);
      const chain = fake.events[1][2];
      assert.deepEqual(writes, failure === "read" ? [] : [[chain, ...initialKeychains], initialKeychains]);
      assert.deepEqual(deletions, [chain]);
      if (!failRestore) assert.deepEqual(fake.search.paths, initialKeychains);
      if (!failDelete) assert(fake.cleaned());
      assert.deepEqual(lines.splice(0), expected.map(line => [line]));
    });
  }
});

test("testFindIdentityIsPrintedBeforeTheFirstSignature", t => {
  const lines = captureLog(t);
  inFolder((app, build) => {
    const fake = tools(app);
    const security = createRunner((tool, args) => ({
      status: 0, stdout: fake.stub(tool, ...args), stderr: "private diagnostic",
    }));
    let beforeSigning;
    signCandidate(ctx, build, "--test", (tool, ...args) => {
      if (tool === "security") return security(tool, ...args);
      if (tool === "codesign") beforeSigning ??= lines.slice();
      return fake.stub(tool, ...args);
    }, env);
    assert.deepEqual(beforeSigning, [[identities]]);
    assert.deepEqual(lines, [[identities]]);
  });
});

test("testNotaryJSONComesFromStdoutAlone", t => {
  const lines = captureLog(t);
  const rejected = { id: "submission-id", status: "Invalid", message: "signature rejected" };
  for (const response of [{ status: "Accepted" }, rejected, null]) {
    inFolder((app, build) => {
      const fake = tools(app);
      const notary = createRunner(() => ({
        status: 0, stdout: response ? JSON.stringify({ ...response, privateField: "never print" }) : "private malformed output",
        stderr: "noisy stderr",
      }));
      const sign = () => signCandidate(ctx, build, "--test", (tool, ...args) =>
        tool === "xcrun" && args[0] === "notarytool" ? notary(tool, ...args) : fake.stub(tool, ...args), env);
      if (response?.status === "Accepted") {
        assert.doesNotThrow(sign);
        assert.equal(fake.events.filter(([tool, first]) => tool === "xcrun" && first === "stapler").length, 2);
        assert.deepEqual(lines.splice(0), [[identities]]);
      } else {
        assert.throws(sign, { message: response ? "notarization not accepted" : "invalid notarytool response" });
        assert.deepEqual(lines.splice(0), response ? [[identities], [JSON.stringify(rejected)]] : [[identities]]);
        assert(!fake.events.some(([tool, first]) => tool === "xcrun" && first === "stapler"));
      }
      assert(fake.cleaned());
    });
  }
});

test("testARejectedNotarizationPrintsOnlyTheLogIssues", t => {
  const lines = captureLog(t);
  const uuid = "12345678-9abc-4def-8ABC-0123456789ab";
  const credentials = { ...env, ASC_KEY_ID: "private-key-id", ASC_ISSUER_ID: "private-issuer" };
  const issues = [
    { severity: "error", path: "Briglia.app/Contents/MacOS/Briglia", message: "Invalid signature" },
    { severity: "warning", path: "Briglia.app", message: "First line\nSecond line" },
  ];
  const log = JSON.stringify({ jobId: "private job", issues: issues.map(issue =>
    ({ ...issue, code: "private code", docUrl: "private URL", architecture: "private architecture" })) });
  const nested = JSON.stringify({ issues: [issues[0], { ...issues[1], message: { extra: "private field" } }] });
  for (const { id, status, stdout, expected } of [
    { id: uuid, status: 0, stdout: log, expected: issues.map(issue => JSON.stringify(issue)) },
    { id: uuid, status: 1, stdout: log, expected: ["notary log unavailable"] },
    { id: uuid, status: 0, stdout: "private malformed log", expected: ["notary log unavailable"] },
    { id: uuid, status: 0, stdout: '{"issues":"private malformed issues"}', expected: ["notary log unavailable"] },
    { id: uuid, status: 0, stdout: nested, expected: ["notary log unavailable"] },
    { id: uuid + "-extra", expected: [] },
  ]) {
    inFolder((app, build) => {
      const fake = tools(app), calls = [];
      const rejected = { id, status: "Invalid", message: "signature rejected" };
      const first = [[identities], [JSON.stringify(rejected)]];
      let beforeLog;
      const notary = createRunner((tool, args) => {
        calls.push([tool, ...args]);
        if (args[1] === "submit") {
          return { status: 0, stdout: JSON.stringify({ ...rejected, extra: "private field" }), stderr: "private stderr" };
        }
        beforeLog = lines.slice();
        return { status, stdout, stderr: "private log stderr" };
      });
      const sign = () => signCandidate(ctx, build, "--test", (tool, ...args) =>
        tool === "xcrun" && args[0] === "notarytool" ? notary(tool, ...args) : fake.stub(tool, ...args), credentials);
      assert.throws(sign, { message: "notarization not accepted" });
      const dir = fake.events[0][2];
      const auth = ["--key", join(dir, "AuthKey.p8"), "--key-id", credentials.ASC_KEY_ID, "--issuer", credentials.ASC_ISSUER_ID];
      const submit = ["xcrun", "notarytool", "submit", join(dir, "submit.zip"), "--wait", "--output-format", "json", ...auth];
      assert.deepEqual(calls, id === uuid ? [submit, ["xcrun", "notarytool", "log", id, ...auth]] : [submit]);
      if (id === uuid) assert.deepEqual(beforeLog, first);
      assert.deepEqual(lines.splice(0), [...first, ...expected.map(line => [line])]);
      assert(fake.cleaned());
    });
  }
});

test("the release stamp does not reuse the failed staging-v0.1.1 tag", () => {
  assert.notEqual(releaseTag(stamp.product, stamp.version), "staging-v0.1.1");
});

test("testTheCISignerRefusesToRunOutsideActions", () => {
  assert.throws(() => signingTools("--execute", null, {}), /GitHub Actions/);
  assert.throws(() => signingTools("--test"));
  assert.throws(() => signingTools("--other", null, { GITHUB_ACTIONS: "true" }));
  inFolder((app, build) => {
    const fake = tools(app, true);
    assert.throws(() => signCandidate(ctx, build, "--test", fake.stub, env), /stub notary refusal/);
    assert(fake.cleaned());
    const changed = tools(app);
    writeFileSync(join(app, hostPath), "different");
    assert.throws(() => signCandidate(ctx, build, "--test", changed.stub, env));
    assert(!changed.events.some(([name]) => name === "security"));
  });
});

test("testTheCandidateVerifierFailsEveryForgedCopyControl", () => {
  inFolder((app, build) => {
    const fake = tools(app);
    const record = signCandidate(ctx, build, "--test", fake.stub, env);
    assert(fake.cleaned());
    const signed = fake.events.filter(([tool, first]) => tool === "codesign" && first === "--force");
    assert.deepEqual(signed.map(e => basename(e[2])), ["BrigliaHost", "Briglia.app", expectedFiles(ctx.version, ctx.product)[1]]);
    verifyCandidate(record, fake.stub);
    for (const [tool, count] of Object.entries({ codesign: 13, spctl: 2, xcrun: 3, "scripts/release_config_check.sh": 2 })) {
      assert.equal(fake.controls.filter(item => item === tool).length, count);
    }
    assert.throws(() => pair("ignored control", 1, 2, () => {}), /forgery accepted/);
    assert.throws(() => pair("broken tool", 1, 2, x => { if (x === 2) throw new Error("missing"); }), /missing/);
    assert.throws(() => verifyCandidate(record, (name, ...args) => name === "spctl" ?
      "source=Notarized Developer ID" : fake.stub(name, ...args)), /forgery accepted by Gatekeeper/);
  });
});

test("testRealToolsReadTheSignedRights", { skip: process.platform !== "darwin" }, () => {
  const run = createRunner(spawnSync, () => {});
  scratch(dir => {
    const rights = join(dir, "rights.plist"), app = join(dir, "app"), host = join(dir, "host");
    writeFileSync(rights, appEntitlements);
    for (const file of [app, host]) cpSync("/usr/bin/true", file);
    run("codesign", "--force", "--sign", "-", "--entitlements", rights, app);
    run("codesign", "--force", "--sign", "-", host);
    let found;
    assert.doesNotThrow(() => { found = signedRights(run, app); }, "plutil can't read what codesign printed");
    assert.deepEqual(found, { "com.apple.security.device.audio-input": true });
    assert.deepEqual(signedRights(run, host), {});
  });
});

test("testOnlyTheAppHasAudioInput", () => {
  inFolder((app, build) => {
    const fake = tools(app);
    const record = signCandidate(ctx, build, "--test", fake.stub, env);
    const input = { "com.apple.security.device.audio-input": true };
    for (const [host, rights] of [[false, {}], [false, { ...input, surplus: true }], [true, input]]) {
      assert.throws(() => verifyCandidate(record, (tool, ...args) => {
        if (tool === "codesign" && args[1] === "--entitlements" && host === (basename(args.at(-1)) === "BrigliaHost")) {
          return JSON.stringify(rights);
        }
        return fake.stub(tool, ...args);
      }), /Unexpected entitlements/);
    }
  });
});

test("the mounted image must contain only the app and the exact Applications link", () => {
  inFolder((app, build) => {
    const fake = tools(app);
    const record = signCandidate(ctx, build, "--test", fake.stub, env);
    verifyCandidate(record, fake.stub);
    for (const change of [
      (root, link) => rmSync(link),
      (root, link) => { rmSync(link); mkdirSync(link); },
      (root, link) => { rmSync(link); writeFileSync(link, "/Applications"); },
      (root, link) => { rmSync(link); symlinkSync("/Applications/", link); },
      (root, link) => { rmSync(link); symlinkSync("../Applications", link); },
      root => writeFileSync(join(root, ".DS_Store"), "extra"),
      root => mkdirSync(join(root, "Extra")),
      root => rmSync(join(root, app), { recursive: true }),
      root => {
        rmSync(join(root, app), { recursive: true });
        symlinkSync(join(process.cwd(), app), join(root, app));
      },
    ]) {
      assert.throws(() => verifyCandidate(record, (tool, ...args) => {
        const result = fake.stub(tool, ...args);
        if (tool === "hdiutil" && args[0] === "attach") change(args[4], join(args[4], "Applications"));
        return result;
      }), /candidate mismatch/);
      assert.deepEqual(fake.events.at(-1).slice(0, 2), ["hdiutil", "detach"]);
    }
  });
});

test("testTheStagingAppShowsBrigliaStaging", () => {
  const assembly = read("../assemble_app.sh");
  assert(assembly.includes('if [[ $GITHUB_REF == refs/tags/staging-v* ]]; then DISPLAY_NAME="Briglia Staging"; fi'));
  assert(assembly.includes("<key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>"));
  assert(assembly.includes("<key>CFBundleName</key><string>$NAME</string>"));
  inFolder((app, build) => {
    const fake = tools(app);
    let volume;
    const record = signCandidate(ctx, build, "--test", (tool, ...args) => {
      if (tool === "hdiutil" && args[0] === "create") volume = args[args.indexOf("-volname") + 1];
      return fake.stub(tool, ...args);
    }, env);
    assert.equal(volume, "Briglia Staging");
    assert.deepEqual(Object.keys(record.files).sort(), ["Briglia-Staging-2.0.1.dmg", "Briglia-Staging-2.0.1.zip"]);
    verifyCandidate(record, fake.stub);
    assert.throws(() => verifyCandidate(record, (tool, ...args) =>
      tool === "plutil" && args[0] === "-extract" && args[1] === "CFBundleDisplayName" ?
        "Briglia" : fake.stub(tool, ...args)), /candidate mismatch/);
  });
});

test("production and staging refuse each other's app and mounted volume names", () => {
  for (const [product, wrong] of [["briglia-mac", "Briglia Staging"], ["briglia-mac-staging", "Briglia"]]) {
    inFolder((app, build) => {
      const fake = tools(app, false, product);
      const record = signCandidate({ ...ctx, product }, build, "--test", fake.stub, env);
      verifyCandidate(record, fake.stub);
      for (const field of ["CFBundleDisplayName", "VolumeName"]) {
        assert.throws(() => verifyCandidate(record, (tool, ...args) =>
          tool === "plutil" && args[0] === "-extract" && args[1] === field ?
            wrong : fake.stub(tool, ...args)), /candidate mismatch/);
      }
      assert.deepEqual(fake.events.at(-1).slice(0, 2), ["hdiutil", "detach"]);
    }, product);
  }
});

// All Apple and filesystem-tool invocations here are in-process stubs.
// No PATH changes, keychain, mounts, developer tools or Apple traffic.
import assert from "node:assert/strict";
import { test } from "node:test";
import { join, basename } from "node:path";
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { bundle, expectedFiles, requirement, team, starter, sha256, read } from "../config.mjs";
import { inventory, scratch, Refused, appPath, hostPath } from "../bundle.mjs";
import { digest } from "../github.mjs";
import { signCandidate, signingTools } from "../sign.mjs";
import { verifyCandidate, pair } from "../verify.mjs";

const ctx = { product: "briglia-mac-staging", sequence: 17, version: "2.0.1" };
const commit = "a".repeat(40);
const env = { GITHUB_SHA: commit, P12_BASE64: "dGVzdA==", P12_PASSWORD: "test", ASC_PRIVATE_KEY: "test",
  ASC_KEY_ID: "test", ASC_ISSUER_ID: "test" };
const fields = { CFBundleShortVersionString: ctx.version, CFBundleVersion: "17",
  CFBundleIdentifier: bundle, CFBundleDisplayName: "Briglia Staging", LSMinimumSystemVersion: "14.0" };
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
  let secret, mount, volume;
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
      if (args[0] === "find-identity") return `${"A".repeat(40)} Developer ID Application: test (${team})`;
    } else if (tool === "ditto") {
      if (args[0] === "-c") writeFileSync(last, "ZIP");
      else if (args[0] === "-x") {
        assert.deepEqual(args, ["-x", "-k", join(process.cwd(), "candidate", expectedFiles(ctx.version, product)[0]), last]);
        cpSync(app, join(last, app), { recursive: true });
      } else cpSync(app, last, { recursive: true });
    } else if (tool === "hdiutil") {
      if (args[0] === "create") {
        volume = args[args.indexOf("-volname") + 1];
        writeFileSync(last, "DMG");
      } else if (args[0] === "attach") {
        mount = args[4];
        assert.deepEqual(args, ["attach", "-readonly", "-nobrowse", "-mountpoint", mount,
          join(process.cwd(), "candidate", expectedFiles(ctx.version, product)[1])]);
        cpSync(app, join(mount, app), { recursive: true });
      } else assert.deepEqual(args, ["detach", mount]);
    } else if (tool === "diskutil") {
      assert.deepEqual(args, ["info", "-plist", mount]);
      return JSON.stringify({ VolumeName: volume });
    } else if (tool === "xcrun" && args[0] === "notarytool") {
      assert(args.includes("--wait"));
      if (fail) throw new Error("stub notary refusal");
      return '{"status":"Accepted"}';
    } else if (tool === "plutil") {
      const plist = JSON.parse(readFileSync(last));
      if (args[0] === "-extract") {
        assert.deepEqual(args, ["-extract", args[1], "raw", last]);
        return plist[args[1]];
      }
      assert.deepEqual(args, ["-replace", args[1], "-string", "forged", last]);
      writeFileSync(last, JSON.stringify({ ...plist, [args[1]]: args[3] }));
    } else if (tool === "scripts/release_config_check.sh") {
      const [path] = args;
      assert.deepEqual(args, [path, "release", "--unsigned"]);
      if (JSON.parse(readFileSync(join(path, "Contents/Info.plist"))).CFBundleIdentifier !== bundle) refuse(tool);
    } else if (tool === "codesign" && args[0] === "--force") {
      assert(args.includes("--timestamp") && args.includes("runtime"));
    } else if (tool === "xcrun" && args[1] === "staple") {
      assert.equal(args[0], "stapler");
    } else {
      const host = basename(last) === "BrigliaHost";
      const file = last.endsWith(".app") ? join(last, appPath) : last;
      if (tool === "spctl") assert.deepEqual(args, ["--assess", "--type", "execute", "-vv", last]);
      else if (tool === "xcrun") assert.deepEqual(args, ["stapler", "validate", last]);
      else {
        assert.equal(tool, "codesign");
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
  return { stub, events, controls, cleaned: () => secret && !existsSync(secret) &&
    events.some(([name, arg]) => name === "security" && arg === "delete-keychain") };
}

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

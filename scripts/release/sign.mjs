import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { join, resolve } from "node:path";
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { bundle, starter, team, expectedFiles, staging } from "./config.mjs";
import { scratch, hostPath, inventory, run, cdhash } from "./bundle.mjs";
import { digest } from "./github.mjs";

// A test must supply its own in-process stand-in. No PATH lookup or
// fallback to the system tools in test mode.
export function signingTools(flag, stub, env = process.env) {
  if (flag === "--test") {
    assert(typeof stub === "function" && stub !== run);
    return stub;
  }
  assert(flag === "--execute" && env === process.env && env.GITHUB_ACTIONS === "true" &&
    env.GITHUB_EVENT_NAME === "push" && env.GITHUB_JOB === "tap-1",
    "CI signer requires GitHub Actions");
  return run;
}

export function signCandidate(ctx, build, flag, stub, env = process.env) {
  const tool = signingTools(flag, stub, env);
  return scratch(dir => {
    const { product, version, sequence } = ctx;
    const { commit } = build;
    assert.equal(env.GITHUB_SHA, commit);
    assert.equal(build.product, product);
    assert.equal(build.sequence, sequence);
    assert.equal(build.version, version);
    const archive = resolve("assembly.tar");
    assert.deepEqual(digest(readFileSync(archive)), build.archive);
    tool("tar", "-xf", archive, "-C", dir);
    const app = join(dir, "Briglia.app");
    const list = readFileSync(join(dir, "assembly.sha256"), "utf8");
    assert.equal(digest(Buffer.from(list)).sha256, build.inventory);
    assert.equal(inventory(app), list);

    for (const name of ["P12_BASE64", "P12_PASSWORD", "ASC_PRIVATE_KEY", "ASC_KEY_ID", "ASC_ISSUER_ID"]) {
      assert(env[name], "missing " + name);
    }
    const p12 = join(dir, "identity.p12"), asc = join(dir, "AuthKey.p8"), chain = join(dir, "temporary.keychain-db");
    const pass = randomBytes(32).toString("hex");
    const security = (...args) => tool("security", ...args);
    const sign = (...args) => tool("codesign", "--force", "--options", "runtime", "--timestamp",
      "--keychain", chain, "--sign", identity, ...args);
    const zip = output => tool("ditto", "-c", "-k", "--keepParent", app, output);
    function notarize(upload, target) {
      const response = tool("xcrun", "notarytool", "submit", upload, "--wait", "--output-format", "json",
        "--key", asc, "--key-id", env.ASC_KEY_ID, "--issuer", env.ASC_ISSUER_ID);
      assert.equal(JSON.parse(response).status, "Accepted");
      tool("xcrun", "stapler", "staple", target);
    }
    let identity;
    writeFileSync(p12, Buffer.from(env.P12_BASE64, "base64"), { mode: 0o600 });
    writeFileSync(asc, env.ASC_PRIVATE_KEY, { mode: 0o600 });
    security("create-keychain", "-p", pass, chain);
    try {
      security("unlock-keychain", "-p", pass, chain);
      security("import", p12, "-k", chain, "-P", env.P12_PASSWORD, "-T", "/usr/bin/codesign");
      security("set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", pass, chain);
      const identities = security("find-identity", "-v", "-p", "codesigning", chain);
      const matches = identities.split("\n").filter(line => line.includes("Developer ID Application:") && line.includes("(" + team + ")"));
      assert.equal(matches.length, 1, "expected this team's Developer ID");
      identity = matches[0].match(/\b[A-F0-9]{40}\b/i)[0];
      const host = join(app, hostPath);
      sign("-i", starter, host);
      sign("-i", bundle, app);
      const submission = join(dir, "submit.zip");
      zip(submission);
      notarize(submission, app);
      mkdirSync("candidate");
      const [zipName, dmgName] = expectedFiles(version, product);
      const dmg = resolve("candidate", dmgName);
      zip(resolve("candidate", zipName));
      const image = join(dir, "image");
      mkdirSync(image);
      tool("ditto", app, join(image, "Briglia.app"));
      const volume = product === staging ? "Briglia Staging" : "Briglia";
      tool("hdiutil", "create", "-format", "UDZO", "-volname", volume, "-srcfolder", image, dmg);
      sign(dmg);
      notarize(dmg, dmg);
      const files = {};
      for (const name of [zipName, dmgName]) files[name] = digest(readFileSync(join("candidate", name)));
      return { product, version, sequence, commit, files, app_cdhash: cdhash(tool, app),
        starter_cdhash: cdhash(tool, host), inventory: inventory(app) };
    } finally {
      security("delete-keychain", chain);
    }
  });
}

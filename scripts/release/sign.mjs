import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { join, resolve } from "node:path";
import { readFileSync, writeFileSync, mkdirSync, symlinkSync } from "node:fs";
import { bundle, starter, team, expectedFiles, staging } from "./config.mjs";
import { scratch, hostPath, appEntitlements, inventory, run, cdhash } from "./bundle.mjs";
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
    function printNotaryIssues(id, credentials) {
      try {
        const { issues } = JSON.parse(tool("xcrun", "notarytool", "log", id, ...credentials));
        // Check the whole log before printing so nested fields cannot slip through.
        if (!Array.isArray(issues) || !issues.every(issue =>
          typeof issue?.severity === "string" && typeof issue.message === "string" &&
          (issue.path == null || typeof issue.path === "string"))) {
          throw new Error("invalid notary log");
        }
        for (const { severity, path, message } of issues) {
          console.log(JSON.stringify({ severity, path, message }));
        }
      } catch {
        console.log("notary log unavailable");
      }
    }
    function notarize(upload, target) {
      const credentials = ["--key", asc, "--key-id", env.ASC_KEY_ID, "--issuer", env.ASC_ISSUER_ID];
      const response = tool("xcrun", "notarytool", "submit", upload, "--wait", "--output-format", "json", ...credentials);
      let result;
      try { result = JSON.parse(response); }
      catch { throw new Error("invalid notarytool response"); } // Parse errors can quote the input.
      if (result?.status !== "Accepted") {
        const { id, status, message } = result ?? {};
        console.log(JSON.stringify({ id, status, message }));
        if (typeof id === "string" && /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id)) {
          printNotaryIssues(id, credentials);
        }
        throw new Error("notarization not accepted");
      }
      tool("xcrun", "stapler", "staple", target);
    }
    let identity, previousKeychains;
    writeFileSync(p12, Buffer.from(env.P12_BASE64, "base64"), { mode: 0o600 });
    writeFileSync(asc, env.ASC_PRIVATE_KEY, { mode: 0o600 });
    try {
      security("create-keychain", "-p", pass, chain);
      security("set-keychain-settings", chain);
      security("unlock-keychain", "-p", pass, chain);
      security("import", p12, "-k", chain, "-P", env.P12_PASSWORD, "-T", "/usr/bin/codesign");
      security("set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", pass, chain);
      // Save the list before attempting the change, even if the write later fails.
      previousKeychains = security("list-keychains", "-d", "user").split("\n")
        .map(line => line.trim()).filter(Boolean).map(path => path.replace(/^"(.*)"$/, "$1"));
      security("list-keychains", "-d", "user", "-s", chain, ...previousKeychains);
      const identities = security("find-identity", "-v", "-p", "codesigning", chain);
      console.log(identities);
      const matches = identities.split("\n").filter(line => line.includes("Developer ID Application:") && line.includes("(" + team + ")"));
      assert.equal(matches.length, 1, "expected this team's Developer ID");
      identity = matches[0].match(/\b[A-F0-9]{40}\b/i)[0];
      const host = join(app, hostPath);
      sign("-i", starter, host);
      const rights = join(dir, "Briglia.entitlements");
      writeFileSync(rights, appEntitlements);
      sign("-i", bundle, "--entitlements", rights, app);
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
      // Keep the drag destination beside the app, with no Finder metadata or GUI scripting.
      symlinkSync("/Applications", join(image, "Applications"));
      const volume = product === staging ? "Briglia Staging" : "Briglia";
      tool("hdiutil", "create", "-format", "UDZO", "-volname", volume, "-srcfolder", image, dmg);
      sign(dmg);
      notarize(dmg, dmg);
      const files = {};
      for (const name of [zipName, dmgName]) files[name] = digest(readFileSync(join("candidate", name)));
      return { product, version, sequence, commit, files, app_cdhash: cdhash(tool, app),
        starter_cdhash: cdhash(tool, host), inventory: inventory(app) };
    } finally {
      if (previousKeychains !== undefined) {
        try { security("list-keychains", "-d", "user", "-s", ...previousKeychains); }
        catch { console.error("could not restore the keychain search list"); }
      }
      try { security("delete-keychain", chain); }
      catch { console.error("could not delete the temporary keychain"); }
    }
  });
}

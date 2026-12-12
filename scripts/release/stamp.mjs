// Run only in the disposable build checkout, after the development-policy tests.
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { context } from "./config.mjs";

const mode = process.argv[2];
if (!mode) {
  console.log("Would stamp this tag's reviewed policy, sequence and version in a CI checkout.");
} else {
  assert.equal(process.env.GITHUB_ACTIONS, "true");
  const { product, version, sequence, keys: [key], base } = context();
  assert.equal(process.env.BRIGLIA_STAMP, String(sequence));
  function edit(name, replacements) {
    const path = new URL("../../App/Sources/HostKit/" + name + ".swift", import.meta.url);
    let source = readFileSync(path, "utf8");
    for (const [before, after] of replacements) {
      assert.equal(source.split(mode === "--read" ? after : before).length, 2, name + " stamp");
      source = source.replace(before, after);
    }
    if (mode === "--stamp") writeFileSync(path, source);
  }
  assert(["--stamp", "--read"].includes(mode));
  edit("Flavor", [
    ["static let releaseSequence = 0", "static let releaseSequence = " + sequence],
    ['static let releaseVersion = "0.0.0"', `static let releaseVersion = "${version}"`],
  ]);
  edit("Update/UpdatePolicy", [
    ['product: "briglia-mac", manifestChannel: "briglia-mac", releaseKeys: []',
     `product: "${product}", manifestChannel: "briglia-mac", releaseKeys: [UpdateKey(keyID: "${key.key_id}", publicKeyHex: "${key.public_key_hex}")!]`],
    ["https://briglia-update-authority.invalid", base],
  ]);
  console.log(version);
}

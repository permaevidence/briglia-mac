import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { signedManifest } from "../documents.mjs";
import { fixture } from "./helpers.mjs";

test("the signed app offer advertises Flavor.hostAPIMax", async () => {
  const { ctx, signer, evidence } = await fixture();
  const { manifest } = await signedManifest(ctx, signer, evidence);
  const swift = readFileSync(new URL("../../../App/Sources/HostKit/Flavor.swift", import.meta.url), "utf8");
  assert.equal(manifest.host_api, Number(swift.match(/\bhostAPIMax\s*=\s*(\d+)/)[1]));
});

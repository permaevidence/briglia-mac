// Generates public cross-check data only. Private fixture keys never leave memory.
import { writeFileSync } from "node:fs";
import { fixture } from "./helpers.mjs";
import { initial, promote, withdraw, signedState, signedManifest } from "../documents.mjs";

if (!["--write", "--stdout"].includes(process.argv[2])) {
  console.log("Would generate test-only signed fixtures for HostKitTests.");
} else {
  const { signer, ctx, evidence } = await fixture();
  const older = { version: "1.2.2", sequence: 1 };
  const files = Object.fromEntries(Object.entries(evidence.files).map(([name, data]) =>
    [name.replace(ctx.version, older.version), data]));
  const first = await signedManifest({ ...ctx, ...older }, signer,
    { ...evidence, ...older, files, app_cdhash: "d".repeat(40) });
  const promoted = promote(initial(ctx), first);
  const withdrawn = withdraw(promoted, promoted.current, "test withdrawal");
  const manifest = await signedManifest(ctx, signer, evidence);
  const state = promote(withdrawn, manifest);
  const data = {
    testKey: ctx.keys[0].public_key_hex, keyID: signer.id,
    manifest: manifest.envelope, manifestDigest: manifest.digest, payload: JSON.stringify(manifest.manifest),
    previous: await signedState(ctx, signer, promoted, withdrawn),
    state: await signedState(ctx, signer, withdrawn, state), statePayload: JSON.stringify(state),
  };
  if (process.argv[2] === "--stdout") process.stdout.write(JSON.stringify(data));
  else writeFileSync(new URL("../../../App/Tests/HostKitTests/Resources/ReleaseTools.json", import.meta.url), JSON.stringify(data));
}

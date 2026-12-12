// The authority in the real Workers runtime (workerd, installed with wrangler): Ed25519 through WebCrypto, the
// Durable Object's storage and serialization, routing by service binding. No network (globalOutbound = deny).
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { webcrypto } from "node:crypto";

const ROOT = fileURLToPath(new URL("..", import.meta.url));
const WORKERD = join(ROOT, "node_modules", ".bin", "workerd");

async function pair(prefix) {
  const p = await webcrypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
  const raw = Buffer.from(await webcrypto.subtle.exportKey("raw", p.publicKey)).toString("hex");
  return { jwk: await webcrypto.subtle.exportKey("jwk", p.privateKey), public_hex: raw, key_id: `${prefix}-${raw.slice(0, 16)}` };
}

test("workerd: commit, an eligible answer, a withdrawal, the next answer refuses, a concurrent race has one winner, and the rollover", { timeout: 60_000 }, async () => {
  assert.ok(existsSync(WORKERD), "workerd is installed with wrangler");
  const release = await pair("briglia-mac-release-v1");
  const answer = await pair("briglia-update-authority-v1");
  const product = { release_keys: [{ key_id: release.key_id, public_key_hex: release.public_hex }], delay_seconds: 14400, bundle_id: "com.permaevidence.briglia.mac" };
  const products = JSON.stringify({ "briglia-mac": product, "briglia-mac-g2": { ...product, predecessor: "briglia-mac" } });
  const dir = mkdtempSync(join(tmpdir(), "briglia-authority-workerd-"));
  const esc = (s) => JSON.stringify(s);
  try {
    const config = join(dir, "authority.capnp");
    writeFileSync(config, `using Workerd = import "${join(ROOT, "node_modules/workerd/workerd.capnp")}";
const config :Workerd.Config = (
 services = [
  (name = "driver", worker = (
   modules = [
    (name = "main.js", esModule = embed "${join(ROOT, "test/workerd/driver.js")}"),
    (name = "authority.js", esModule = embed "${join(ROOT, "src/authority.js")}")
   ],
   compatibilityDate = "2026-11-01", globalOutbound = "deny",
   bindings = [
    (name = "AUTHORITY", service = "authority"),
    (name = "RELEASE", text = ${esc(JSON.stringify(release))}),
    (name = "ANSWER_PUBLIC", text = ${esc(JSON.stringify({ key_id: answer.key_id, public_hex: answer.public_hex }))})
   ]
  )),
  (name = "authority", worker = (
   modules = [
    (name = "worker.js", esModule = embed "${join(ROOT, "src/worker.js")}"),
    (name = "authority.js", esModule = embed "${join(ROOT, "src/authority.js")}")
   ],
   compatibilityDate = "2026-11-01", globalOutbound = "deny",
   durableObjectNamespaces = [(className = "ProductState", uniqueKey = "briglia-authority-test")],
   durableObjectStorage = (inMemory = void),
   bindings = [
    (name = "STATE", durableObjectNamespace = "ProductState"),
    (name = "PRODUCTS", text = ${esc(products)}),
    (name = "ANSWER_KEY", text = ${esc(JSON.stringify(answer.jwk))}),
    (name = "ANSWER_KEY_ID", text = ${esc(answer.key_id)}),
    (name = "LOCAL_ONLY", text = "1"),
    (name = "LIMITERS_OPTIONAL", text = "1")
   ]
  )),
  (name = "deny", network = (allow = []))
 ]
);
`);
    const run = spawnSync(WORKERD, ["test", "-I", "/", config], { encoding: "utf8", timeout: 50_000 });
    const output = (run.stdout || "") + (run.stderr || "");
    const line = output.split("\n").find((l) => l.includes("RESULT "));
    assert.ok(line, "no RESULT line:\n" + output.slice(0, 3000));
    const out = JSON.parse(line.slice(line.indexOf("RESULT ") + 7));
    assert.equal(out.put1, 200);
    assert.equal(out.put2, 200);
    assert.deepEqual(out.ask1, { status: 200, eligible: true, reason: "ok", nonceOk: true, state_sequence: 2 });
    assert.equal(out.put3, 200);
    assert.deepEqual(out.ask2, { status: 200, eligible: false, reason: "withdrawn", nonceOk: true, state_sequence: 3 });
    assert.deepEqual(out.get, { status: 200, cache: "no-store" });
    // Two distinct commits against the same expected sequence, sent at once: exactly one wins, and it is the stored one.
    assert.deepEqual([...out.race].sort(), [200, 409]);
    assert.equal(out.raceStoredIsTheWinner, true);
    // The rollover in the real runtime: a successor's first commit reads its closed predecessor's Durable Object.
    assert.equal(out.close, 200);
    assert.equal(out.g2first, 200);
    assert.equal(out.g2promote, 200);
    assert.deepEqual(out.g2ask, { status: 200, eligible: true, reason: "ok", nonceOk: true, state_sequence: 2 });
    assert.equal(out.closedAsk.reason, "closed");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

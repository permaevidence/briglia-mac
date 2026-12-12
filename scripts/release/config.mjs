import assert from "node:assert/strict";
import { readFileSync, appendFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { productConfig } from "../../authority/src/authority.js";

export const production = "briglia-mac", staging = "briglia-mac-staging";
export const repo = "permaevidence/briglia-mac";
export const bundle = "com.permaevidence.briglia.mac", starter = bundle + ".host", team = "D3NH2BPWCU";
export const versionPattern = /^\d{1,5}\.\d{1,5}\.\d{1,5}$/;
export const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
export const read = path => readFileSync(new URL(path, import.meta.url), "utf8");
const pin = read("./node-version");
assert.match(pin, /^\d+\.\d+\.\d+\n$/, "node-version must contain one exact Node version and a newline");
export const nodeVersion = pin.slice(0, -1);
export const stamp = JSON.parse(read("./release.json"));
export const output = (name, value) => {
  const text = typeof value === "string" ? value : JSON.stringify(value);
  assert(!/[\r\n]/.test(text));
  appendFileSync(process.env.GITHUB_OUTPUT, `${name}=${text}\n`);
};

export function products(toml = read("../../authority/wrangler.toml")) {
  const raw = toml.match(/^PRODUCTS = '([^']+)'$/m)?.[1];
  const table = JSON.parse(raw);
  assert.deepEqual(Object.keys(table).sort(), [production, staging]);
  for (const product of [production, staging]) {
    const config = productConfig({ PRODUCTS: raw }, product);
    assert(config && config.release_keys.length === 1 && !config.predecessor, "missing release public pin");
    assert.equal(config.bundle_id, bundle);
    assert.equal(config.delay_seconds, 14400);
    assert.equal(config.release_keys[0].key_id, product + "-release-v1");
  }
  assert.notEqual(table[production].release_keys[0].public_key_hex, table[staging].release_keys[0].public_key_hex);
  return table;
}

export function productForTag(tag) {
  assert.equal(typeof tag, "string");
  if (tag.startsWith("staging-v") && versionPattern.test(tag.slice("staging-v".length))) return staging;
  if (tag.startsWith("v") && versionPattern.test(tag.slice(1))) return production;
  assert.fail("invalid release tag");
}

export function releaseTag(product, version) {
  assert([production, staging].includes(product));
  assert.match(version, versionPattern);
  return (product === staging ? "staging-v" : "v") + version;
}

export function selection(env, spec = stamp) {
  const { version, sequence } = spec;
  assert.equal(env.GITHUB_REPOSITORY, repo);
  assert.match(env.GITHUB_REF, /^refs\/tags\//);
  const tag = env.GITHUB_REF.slice("refs/tags/".length);
  const product = productForTag(tag);
  assert.equal(spec.product, product, "product differs from reviewed stamp");
  assert.equal(tag, releaseTag(product, version));
  assert(Number.isSafeInteger(sequence) && sequence > 0 && sequence < 1e15);
  return product;
}

export function endpoint() {
  assert(/^https:\/\/[a-z0-9.-]+$/.test(stamp.authority) && !stamp.authority.endsWith(".invalid"), "set authority URL");
  return stamp.authority;
}

export function context() {
  const product = selection(process.env);
  assert.match(stamp.answer?.key_id ?? "", /^[a-z0-9-]{1,80}$/, "missing reviewed answer id");
  assert.match(stamp.answer?.public_key ?? "", /^[a-f0-9]{64}$/, "missing reviewed answer pin");
  return { ...stamp, product, base: endpoint(), keys: products()[product].release_keys };
}

export function expectedFiles(version, product) {
  assert([production, staging].includes(product) && versionPattern.test(version));
  const prefix = product === staging ? "Briglia-Staging-" : "Briglia-";
  return ["zip", "dmg"].map(ext => `${prefix}${version}.${ext}`);
}

export const publicURL = (version, file) => `https://github.com/${repo}/releases/download/v${version}/${file}`;
export const requirement = id => `identifier "${id}" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "${team}"`;

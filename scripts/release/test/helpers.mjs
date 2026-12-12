// Test-only, throwaway Ed25519 keys. Only public halves and signed
// envelopes ever go into fixtures.
import { createPrivateKey } from "node:crypto";
import { createServer } from "node:http";
import { once } from "node:events";
import { setup } from "../../../authority/test/helpers.js";
import worker from "../../../authority/src/worker.js";
import { authority } from "../authority.mjs";
import { production, expectedFiles } from "../config.mjs";
import { releaseKey } from "../documents.mjs";
import { github, digest } from "../github.mjs";

export async function fixture(product = production) {
  const { env, release, answer } = await setup();
  const version = "1.2.3", sequence = 2;
  const keys = [{ key_id: product + "-release-v1", public_key_hex: release.publicHex }];
  const config = JSON.parse(env.PRODUCTS);
  env.PRODUCTS = JSON.stringify({ [product]: { ...config[production], release_keys: keys } });
  const ctx = { product, version, sequence, keys, base: "https://authority.test",
    answer: { key_id: answer.keyId, public_key: answer.publicHex } };
  const secret = createPrivateKey({ key: release.jwk, format: "jwk" }).export({ format: "pem", type: "pkcs8" });
  const signer = releaseKey(ctx, { RELEASE_KEY: secret });
  const send = (url, opts) => worker.fetch(new Request(url, opts), env);
  const client = authority(ctx, send);
  const assets = Object.fromEntries(expectedFiles(version, product).map(name => [name, Buffer.from("fixture " + name)]));
  const files = Object.fromEntries(Object.entries(assets).map(([name, bytes]) => [name, digest(bytes)]));
  const evidence = { version, sequence, product, commit: "a".repeat(40), app_cdhash: "b".repeat(40),
    starter_cdhash: "c".repeat(40), files };
  return { ctx, signer, client, send, assets, evidence, secret };
}

export async function loopback(t, route) {
  const server = createServer(async (req, res) => {
    try {
      const url = new URL(req.url, "http://127.0.0.1");
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const path = url.pathname.replace(/^\/repos\/permaevidence\/briglia-mac(-private)?/, "");
      const reply = await route(path, url.searchParams, req, Buffer.concat(chunks));
      res.statusCode = reply?.statusCode ?? 200;
      if (reply?.statusCode && reply.headers) res.setHeaders(new Headers(reply.headers));
      if (res.statusCode === 302) res.setHeader("Location", reply.location);
      res.end(Buffer.isBuffer(reply) ? reply : JSON.stringify(reply));
    } catch { res.writeHead(500).end(); }
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const api = "http://127.0.0.1:" + server.address().port;
  return { ...github({ api, token: "test-only" }), base: api };
}

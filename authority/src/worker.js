// Briglia update authority, the Worker's main module: routing and rate limits only. Owner: Perma Evidence SA.
// Everything else is in ./authority.js (a Workers main module may export only handlers and Durable Object classes).
import { json, readBody, productConfig, clockNow, deploymentProof, PRODUCT, MAX_ENVELOPE_BYTES } from "./authority.js";
export { ProductState } from "./authority.js";

// ---------------------------------------------------------------- the Worker (routing and rate limits)

// A missing limiter is a misconfiguration (fail closed), except in the local lab runtime, which may run without them.
async function limited(limiter, key, env) {
  if (!limiter) return !(env.LOCAL_ONLY === "1" && env.LIMITERS_OPTIONAL === "1");
  try {
    const { success } = await limiter.limit({ key });
    return !success;
  } catch {
    return true; // a failing limiter fails closed: the app treats 429 as "couldn't check"
  }
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const ip = request.headers.get("cf-connecting-ip") || "unknown";
    if (await limited(env.IP_LIMITER, ip, env)) return json(429, { error: "rate_limited" });
    const proof = url.pathname.match(/^\/v1\/answer-proof\/([a-z0-9-]{1,40})$/);
    if (proof && request.method === "GET") {
      if (!productConfig(env, proof[1])) return json(404, { error: "unknown_product" });
      try { clockNow(env); } catch { return json(500, { error: "misconfigured" }); }
      return deploymentProof(env, proof[1], url.searchParams.get("nonce"));
    }
    let product, inner;
    const stateMatch = url.pathname.match(/^\/v1\/state\/([a-z0-9-]{1,40})$/);
    if (stateMatch && (request.method === "GET" || request.method === "PUT")) {
      product = stateMatch[1];
      if (request.method === "PUT" && await limited(env.PUT_LIMITER, ip, env)) return json(429, { error: "rate_limited" });
      inner = `https://do/state?product=${product}`;
    } else if (url.pathname === "/v1/eligibility" && request.method === "POST") {
      // The product is read from the body inside the Durable Object; route by the query parameter the client sends too.
      product = url.searchParams.get("product") || "";
      inner = `https://do/eligibility?product=${product}`;
    } else {
      return json(404, { error: "not_found" });
    }
    if (!PRODUCT.test(product) || !productConfig(env, product)) return json(404, { error: "unknown_product" });
    try { clockNow(env); } catch { return json(500, { error: "misconfigured" }); }
    let body;
    if (request.method !== "GET") {
      const text = await readBody(request, MAX_ENVELOPE_BYTES + 1024);
      if (text === null) return json(413, { error: "too_large" });
      body = text;
    }
    const stub = env.STATE.get(env.STATE.idFromName(product));
    return stub.fetch(new Request(inner, { method: request.method, headers: { "content-type": "application/json" }, body }));
  },
};

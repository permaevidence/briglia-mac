# Briglia update authority: contract

Owner: Perma Evidence SA. Design: `BRIGLIA_MAC_APP_BETA_B_DESIGN.md` §8.2–§8.3, §18 N5–N7 and §19 (private docs).

The authority answers two questions that signed files cannot answer:
- is this exact release **still current and not withdrawn**, now?
- has it been public for the product's **delay** (4 h for `briglia-mac`), by a clock the Mac doesn't control?

It never signs or withdraws a release. Protected CI commits release-key-signed state, and the authority only relays that state and adds its clock.

## Endpoints

Every response carries `Cache-Control: no-store`. Every refusal is JSON `{ "error": "<code>" }`. The app treats any non-200 answer, a timeout of 10 s, or an unverifiable answer as **"couldn't check"**: no offer and no install.

**Every document** (a state, an envelope, a commit request, an eligibility request) is JSON in which no object repeats a member name, and every number is a plain integer of at most 15 digits: no fraction, exponent, sign on zero or leading zero. JSON.parse then reads exactly the digits that were signed or sent.

### `GET /v1/state/<product>`

Returns the **committed state envelope**, byte for byte as committed. It is `ada-release-envelope-v1` on channel `briglia-update-authority-state`, signed with the product's release key. A `404 no_state` means nothing has been committed yet.

The app verifies it with the **release key** (independent of any authority key). It refuses a sequence below the highest it has stored for that product, then stores the new one. The key list overrides compiled-in authority keys, and retirements are permanent.

### `PUT /v1/state/<product>`

The body is `{ "envelope": "<state envelope>", "expected_sequence": <int|null> }`. The authority accepts it, atomically inside the product's Durable Object, only if all of these hold.

**The envelope** authenticates with a configured release public key on channel `briglia-update-authority-state` (otherwise `403 <reason>`).

**The state** parses strictly (otherwise `400 state_*`):
- **One byte form:** the payload is exactly the compact JSON of what it says (`JSON.stringify` of its own parse): no other spacing, no escapes where none are needed, no byte-order mark.
- **Types first:** every field has its JSON type before any format check, and timestamps round-trip exactly.
- **Fields:** exactly `schema`, `product`, `sequence`, `issued`, `current`, `highest_promoted_sequence`, `promoted`, `withdrawn`, `authority_keys`, `previous_product`, `next_product`.
- **Promotions:** exactly four fields (`sequence`, `manifest_sha256`, `app_cdhash`, `starter_cdhash`); sequences strictly increase; **one promotion per manifest digest**, so a withdrawn digest can never come back at a higher sequence.
- **Numbering:** `highest_promoted_sequence` is the newest promotion's sequence. Without promotions it is where the product's numbering starts.
- **Current:** `{manifest_sha256, sequence, version, published}`, the newest promotion, never withdrawn.
- **Withdrawals:** `{version, sequence, manifest_sha256, reason}`. Each names a promotion by sequence and digest, at most once per digest. A version is three parts of at most five digits; a reason is at most 100 printable ASCII characters without `"` or `\`.
- **Keys:** unique ids **and unique public material**, so a retired key can never return under another id. At least one is active.
- **The chain:** `previous_product` and `next_product` are null or another product's id.
- **Capacity:** the payload, with its sequence counted at 15 digits, **plus the reserve** fits in 64 KiB (the shared verifier's payload limit). The reserve is 256 bytes for each promotion not withdrawn yet (the largest withdrawal entry and its comma), and 40 bytes while the product is open (closing it). Otherwise `400 state_over_capacity`.

**Compare-and-swap:** `expected_sequence` equals the committed sequence (`null` when nothing is committed). Otherwise `409 expected_sequence_mismatch`, with the committed sequence, so the caller re-reads, rebuilds and re-signs.

**An equal sequence** is accepted only as an idempotent retry of the same authenticated payload under the same key, however the outer envelope is formatted: `200 {"committed", "idempotent": true}`. Anything else is `409 same_sequence_different_contents`.

**The first state** introduces a product (`409 first_state_*`, `predecessor_*`, `lineage_*`):
- its keys and where its numbering starts, and nothing else: no promotion, no withdrawal, `current` null, `next_product` null;
- its sequence is at most 10^9;
- `previous_product` is exactly the `predecessor` the configuration binds this product to, or null for a product the configuration binds to none;
- **without a predecessor**, its numbering starts at most at 10^12;
- **with a predecessor:**
  - that product's committed state names this one as its `next_product`, and so on up the lineage (every ancestor closed in favour of the next), at most 32 ancestors;
  - the numbering continues exactly where the predecessor's ends, with at least 10^6 of room left;
  - its keys fit the lineage (below).

  A closed product is final, so these facts never change afterwards.

**The lineage** (a successor's ancestors) is checked at its start, at every later commit that adds a promotion or a key, and when it closes (`409 lineage_*`). A lineage that cannot be read refuses the commit (`lineage_unreadable`). A **withdrawal reads nothing outside its own product**, so it is never held up by another product's Durable Object or configuration. Ancestors are closed, so their promotions and keys never change:
- **keys:** a key id and its public material stay paired across the whole lineage, and a key any ancestor retired is never active again;
- **digests:** a manifest digest any ancestor promoted is never promoted again. A release withdrawn anywhere upstream, before or after, can therefore never become current further down.

**Later states** follow the committed one (`409 <reason>`):
- the sequence is higher by at most 10^9;
- `previous_product` never changes, and `next_product` never changes once set;
- **carried forward by value** (every field): promotions and withdrawals; authority keys are never dropped, and a retired key never becomes active;
- **a promotion** is exactly one new entry, newer than all history by at most 1000 (a failed candidate leaves a gap), and it becomes `current` in the same commit. Without a promotion the numbering stays where it is;
- **`current`** otherwise stays as it is, or becomes `null` in the same commit that withdraws it. A new withdrawal of the current release carries its version;
- **a closed product** (`next_product` set) is final: it only withdraws its own releases. No promotion, no key change;
- **closing** in favour of a product requires:
  - the configuration binds that product to this one as its predecessor (`successor_not_bound`);
  - that product's own Durable Object answers explicitly that it has no committed state. A committed state refuses closing (`successor_already_started`); a failed or unrecognised answer, or none, refuses it too (`successor_unreadable`), and the product stays open. It cannot start before this commit lands;
  - it would have at most 32 ancestors (`lineage_too_deep`);
- **every commit changes something:** a promotion, a withdrawal, a key added or retired, or closing (`409 no_change`).

**What this guarantees.** From any accepted state these commits always fit:
- **withdrawing any release not withdrawn yet** (the current one included);
- **closing the product.**

Each consumes only its own reserve. Everything else (a promotion, a key change) is accepted only while those reserves stay free. Content only grows, inside the capacity, and every commit adds content, so a product holds at most a few thousand commits. The state sequence (at most 10^9 per step) therefore never nears its 15-digit limit. A product holds at most about 180 promotions (when each is withdrawn before the next, its reserve is spent on its withdrawal), so its numbering (at most 1000 per promotion) uses at most about 180,000 of its 10^6 room.

**The rollover.** When a product is full, CI configures its successor (`briglia-mac-g2`, bound to `briglia-mac`; then `-g3`, and so on), closes the product in its favour, commits the successor's first state, and continues there. The app follows the chain (below). A successor's numbering continues its predecessor's, so the app's single release floor keeps working.

**The bound, accepted:** a lineage holds at most 32 ancestors, so the 33rd product cannot close: some 4,000 to 6,000 releases in all, depending on how many are withdrawn.

The reply is `200 {"committed": <sequence>, "room_bytes": <bytes left after the reserve>}`, plus `"capacity_warning": true` while fewer than 16 KiB are left (about 34 promotions): time to plan the rollover.

Anyone may PUT, because only a validly signed state that follows these rules can change anything. Writes are rate-limited more tightly than reads.

### `POST /v1/eligibility?product=<product>`

The body is `{ product, kind: "update", manifest_sha256, sequence, version, nonce, client: { bundle_id, version } }`. The nonce is 32 random bytes in canonical base64url without padding. Unknown fields, another `kind`, or a product that does not match the query give `400 malformed_request`.

The answer is an `ada-release-envelope-v1` envelope on channel `briglia-update-authority`, signed with the authority's **answer key**, whose `keyId` the state lists. The payload:

```
{ schema: 1, product, kind, manifest_sha256, sequence, version, nonce, client_bundle_id,
  state_sequence, eligible, reason, published, eligible_at, issued_at, expires_at }
```

- **`reason`:**
  - `ok`;
  - `too_new` (current, but the authority's clock is before `eligible_at = published + delay`);
  - `withdrawn` (whatever sequence the digest is asked with);
  - `not_current` (promoted earlier, still listed);
  - `unknown_release`;
  - `closed` (the product is closed: ask its successor);
  - `wrong_client` (bundle id).

  `eligible` is true only with `ok`.
- **`expires_at` = `issued_at` + 5 minutes.** The app also enforces its own 5-minute maximum with a monotonic clock that counts sleep, from sending the request through its decision.
- **The authority refuses to answer** (`503 answer_key_not_active`) unless its own key is **active** in the committed state with the same public key. `503 no_state` means nothing is committed yet.

**What the app requires of an answer:**
- the `keyId` is active in the state it fetched **in the same check**;
- it echoes the nonce, digest, sequence, product, kind and bundle id;
- `state_sequence` equals the fetched state's sequence;
- `eligible` is true;
- it is used within the window and only once.

The app asks when it shows an offer, and again under `update.lock` immediately before the swap.

## The chain, for the app (B6)

- **Following it:** the app starts at the product it was built with. While the verified state has a `next_product`, it fetches and verifies that product's state the same way. That state must have:
  - the same release keys;
  - `product` equal to the name it followed;
  - `previous_product` equal to the product it came from.

  The app goes at most 32 steps and never visits a product twice. A mismatch, a cycle, or a product still closed after the last step means "couldn't check". The last product is where it asks for eligibility and takes `current`.
- **Each product has its own** stored state floor.
- **The release floor is one number,** because numbering continues across the chain.
- **Withdrawals:** a release withdrawn in **any** product of the chain is refused.
- **Self check:** a copy checks itself against the product where its build was promoted.
- **Failure:** a step that cannot be fetched or verified means "couldn't check".

## What the app reads besides (B6)

The app's checks live in `App/Sources/HostKit/Update/`. Two definitions there bind what CI publishes (B8):

- **`manifest_sha256`** is the SHA-256 (lowercase hex) of the manifest envelope's **signed payload bytes**, not of the envelope file, so the envelope's own formatting never changes a release's digest.
- **The app manifest** (`macapp-manifest.sig.json`, `ada-release-envelope-v1` on channel `briglia-mac`, signed with the app release key) is one JSON object with exactly these members: `schema` (1), `channel`, `sequence`, `version` (`x.y.z`, each part at most five digits), `published` and `expires` (UTC to the second), `platforms` with exactly `macos-arm64-zip` and `macos-arm64-dmg` (each exactly `url`, `sha256`, `size`; the URL exactly `https://github.com/permaevidence/briglia-mac/releases/download/v<version>/Briglia-<version>.zip` or `.dmg`), `team_id`, `bundle_id`, `starter_id`, `app_cdhash` and `starter_cdhash` (40 lowercase hex), `min_macos` (`14.0` or `14.0.1`), and `host_api` (an integer of at least 1). Its sequence, version, digest and code hashes must match the state's `current` and its promotion.
- The manifest's own times are checked against the answer's `issued_at` (the authority's clock), never against the Mac's, so a Mac whose clock is wrong still reaches the answer that tells it so.

## The self check (no endpoint)

A copy of the app checks itself against the **verified state** alone: its own `app_cdhash` must be in `promoted` and not withdrawn (design §18 N7).

## Configuration

| Name | Kind | What |
|---|---|---|
| `PRODUCTS` | var (JSON) | Per product: `release_keys` (`[{key_id, public_key_hex}]`, each validated: a malformed pin disables the product), `delay_seconds`, `bundle_id`, and for a successor `predecessor` (the one product it continues). Production: `briglia-mac`; its successors are added when needed. Staging: `briglia-mac-staging` (its own staging release key) |
| `ANSWER_KEY` | secret | The answer key, an Ed25519 JWK (`kty`, `crv`, `d`, `x`). It is generated in memory and piped into `wrangler secret put`, never written to a file or a log, and has no backup: a lost or exposed key is replaced, and the old one is retired in the next state |
| `ANSWER_KEY_ID` | secret | Its key id |
| `STATE` | Durable Object | `ProductState`, one per product, by name. A successor's first commit reads its predecessor's committed state through an internal route the Worker never exposes |
| `IP_LIMITER`, `PUT_LIMITER` | rate limit | Per address. A refused, failing **or missing** limiter answers `429` |
| `DEV_CLOCK_OFFSET_SECONDS`, `LOCAL_ONLY`, `LIMITERS_OPTIONAL` | **local lab runtime only** | A clock offset, and running without limiters, for lab runs. Without `LOCAL_ONLY=1` the clock offset makes the Worker refuse every request (`500 misconfigured`) and a missing limiter answers `429`. The deploy script refuses a configuration that has any of them |

## Tests

- `node --test test/`: the contract above, including a product filled until it cannot promote and then withdrawn and closed with the largest entries, the rollover, the lineage down to a third generation, and a chain at its 32-ancestor bound. One test runs in the real Workers runtime (workerd), including a concurrent compare-and-swap race and a successor reading its predecessor.
- `node tools/break-test.mjs`: planted bugs, each one caught by an assertion **in the test it names**, plus two controls.

### Deployment check

`GET /v1/answer-proof/<product>?nonce=<32 random bytes in base64url>` is a rate-limited, read-only proof of possession before bootstrap. Its payload is exactly `{product, nonce}` on the separate channel `briglia-update-authority-deploy`. It cannot authorize an update. Once state exists the deployment check also verifies a fresh eligibility answer against the active key in that signed state.

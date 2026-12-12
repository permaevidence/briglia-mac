# Briglia for Mac release operations

## Offline review

Use Node 24 and the existing Swift build slot. Generate the disposable Swift test resource with
`node scripts/release/test/swift-fixtures.mjs --write` before running the App units. No private fixture key is saved.
The other local checks are `node scripts/release/check_workflows.mjs`,
`node --test scripts/release/test/*.test.mjs`, `bash scripts/release/test/defaults.sh`,
the StarterCore units and `npm test` in authority with its pinned development dependencies installed.
The shell and Node release tests use local files, injected Apple tool stubs, an in-memory Worker and loopback HTTP.
Do not use the release execution flags in tests.

## Owner setup

Before any account change, the coordinator asks Matteo once for approval of this list.
Print it with `node scripts/release/step.mjs owner-steps`. Release and withdrawal taps remain separate.

1. **GitHub.** With Matteo’s approval, the helper creates `permaevidence/briglia-mac-private` for development and `permaevidence/briglia-mac` for public inspection and immutable releases. Actions defaults to read-only. Only publication and withdrawal jobs get contents write access. Archive or delete the repositories to stop use. Public copies cannot be recalled.
2. **GitHub.** With Matteo’s approval, the helper installs the promotion App, sets up private read and public write credentials and registers the committer’s signing key. To ship only reviewed changes, private `main` requires review and passing CI. Only the App can change public `main` and `v*` tags. To undo, revoke access, remove the key and App, and restore prior rules.
3. **GitHub.** With Matteo’s approval, the helper sets `PROMOTER`, `PROMOTION_APP_ID`, `MATTEO` and `MAC_PRODUCT=briglia-mac-staging`. The helper creates three environments limited to `v*` tags with admin bypass off. Matteo alone reviews `tap-1-apple-signing` and `tap-2-publish-release`. Keyless `mac-publish` runs automatically to keep releases at two taps. Remove the environments and variables to undo.
4. **Cloudflare.** With Matteo’s approval, the helper pins separate public release keys for staging and production, then uses a scoped token to deploy `briglia-update-authority` with rate limits and one SQLite Durable Object per product. The helper initializes the answer key and verifies both products. Each product’s first tap 2 commits a separate keys-only state before promotion so the app can verify answers. To undo before first use, remove the Worker and storage and revoke the token. Committed history cannot be rolled back.
5. **Apple and GitHub.** With Matteo’s approval, the helper exports the existing Developer ID Application identity as an encrypted p12 and sets `P12_BASE64` and `P12_PASSWORD` in tap 1 for signing. Matteo receives the offline backup and password separately. The helper deletes the export. Remove both secrets to stop CI signing.
6. **GitHub.** With Matteo’s approval, the helper sets `STAGING_RELEASE_KEY` and `PRODUCTION_RELEASE_KEY` only in tap 2 to sign each product’s manifests and states, gives Matteo encrypted offline backups and erases working copies. Remove the secrets to stop signing. Existing signatures remain valid.
7. **Apple and GitHub, after B8 acceptance.** Matteo himself creates a Developer-role team key in App Store Connect and enters `ASC_PRIVATE_KEY` (.p8 contents), `ASC_KEY_ID` and `ASC_ISSUER_ID` in tap 1 for notarization. Revoke the key in App Store Connect and delete all three secrets to undo.

## Operator details

For step 2, the public tag ruleset restricts creation, updates and deletion with no exclusions.
Only the promotion GitHub App may bypass it. Grant that App permission to publish reviewed workflow changes.
Keep `PRIVATE_READ_TOKEN` (private Actions and contents read) and the public Git write credential
outside both repositories and workflows. Use the promotion host’s Git credential helper for the latter.
The guard checks every reachable commit, message, path and blob, including removed files.
Test runners may ship. Review the full history for privacy and licensing before promotion.

For step 3, use the verified committer login, numeric App id and Matteo’s reviewer login.
Confirm the read-only workflow token can see environment settings, deployment policies and tag rules,
including bypass details. Missing evidence stops the release before the build.

For steps 4 and 6, generate two independent Ed25519 keys once in private temporary storage.
Review their raw lowercase hex public halves and fixed ids in `authority/wrangler.toml`.
Use PKCS#8 PEM for the GitHub secrets. Set the Worker HTTPS address in `release.json`.
Keep `CLOUDFLARE_ACCOUNT_ID` and scoped `CLOUDFLARE_API_TOKEN` in the owner’s mode-600
`~/.claude/services.env`. Use the pinned Wrangler locally. From a clean reviewed revision, run
`authority/tools/deploy.sh briglia-mac-staging --deploy <full-SHA> --initialize <absolute-new-public-receipt>`
once. The shared deployment applies the migration and pipes `ANSWER_KEY` and `ANSWER_KEY_ID` to Wrangler.
Review the public receipt into `release.json` as `answer`. Never rerun initialization after a partial upload.
Later deploys omit `--initialize` and preserve secrets. Use `authority/tools/deploy.sh <product> --check-live`
for both products, first for the deployment proof, then for signed state and eligibility after each first tap 2.

For step 7, use App Store Connect › Users and Access › Integrations › Team Keys.
The full workflow requires notarization. There is no unsigned or unnotarized publication switch.

## Each release

Review `release.json` with the product, a fresh three-part version and an increasing sequence.
The version must be unused across **both** products because they share public tags. Set `MAC_PRODUCT`
to match. Only a matching release tag can default to production. Never use a staging tag for production.
The build stamps the compiled policy, version, sequence and bundle fields in the disposable checkout only.
The development build's empty release-key list stays unchanged.

Sign the reviewed private main commit with first line `Promote Briglia for Mac vX.Y.Z`.
Every commit last changing a workflow or its protections action must also be a signed promotion.
After push CI passes, provide the same `PROMOTER` on the promotion host. Review
`scripts/release/promote.sh <full-SHA> vX.Y.Z`. Only appending `--push` performs the checks
and atomic public main and tag push. No automatic push occurs from CI.

Matteo approves signing first. The verified ZIP and DMG become an immutable pre-release.
After the anonymous check, he approves publication. The first run for a product commits a separate
keys-only state at the beginning of tap 2 and checks the active answer before promoting anything.
A manifest expires after 365 days. Production makes `meta-vX.Y.Z` latest. Staging metadata stays
a pre-release, selected by the version in the signed staging state.

If confirmation is interrupted, resume the failed job with the same verified evidence.
Reconcile the authority and release id before taking any action. Never recreate the candidate
or move latest back based on a failed read. Watch for authority capacity warnings.
A product rollover needs a separately reviewed successor configuration and transition.

Dispatch withdrawal on a protected tag for the selected product with a version and printable reason.
Matteo approves once. The authority commit takes effect immediately.
An immutable `withdraw-vX.Y.Z-s<state-sequence>` pre-release mirrors the state without changing latest.

At the end of B9, after independent and public verification of the first notarized staging candidate,
remove the Developer ID identity, dedicated keychain, exports and residual working keys from the Mac mini.
Verify their absence. Arrange Apple Development signing for future lab/tester copies and CI staging
Developer ID builds for VM copies. Those changes belong to B9.

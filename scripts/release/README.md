# Briglia for Mac release operations

## Offline review

Put the exact Node version in `scripts/release/node-version` first on `PATH` and use the existing Swift build slot.
Generate the disposable Swift test resource with
`node scripts/release/test/swift-fixtures.mjs --write` before running the App units. No private fixture key is saved.
The other local checks are `node scripts/release/check_workflows.mjs`,
`node --test scripts/release/test/*.test.mjs`, `bash scripts/release/test/defaults.sh`,
the StarterCore units and `npm test` in authority with its pinned development dependencies installed.
The shell and Node release tests use local files, injected Apple tool stubs, an in-memory Worker and loopback HTTP.
Do not use the release execution flags in tests.

## Owner setup

Before any account change, the coordinator asks Matteo once for approval of this list.
Print it with `node scripts/release/step.mjs owner-steps`. Release and withdrawal taps remain separate.

1. **GitHub.** Use `permaevidence/briglia-mac-private` for development pushes only. Use `permaevidence/briglia-mac` for never-published staging drafts and immutable public releases. Actions defaults to read-only. Only publication, staging verification and withdrawal jobs get contents write access. Public copies cannot be recalled.
2. **GitHub.** no App: the owner account promotes through the guarded script; rulesets as listed. Protect `v*` and `staging-v*` against creation, update and deletion with only repository admins (role 5, always) allowed to bypass. Protect `main` against deletion and non-fast-forward pushes with no bypass.
3. **GitHub.** Set `PROMOTER` to `permaevidence` and `MATTEO` to `matteoiannius-beep`, Matteo’s phone-only account (id 338251426), never signed in on this Mac. Require that one reviewer on `tap-1-apple-signing` and `tap-2-publish-release` with prevent self-review on. Keyless `mac-publish` has no reviewer. Turn admin bypass off and allow only `v*` and `staging-v*` tags on all three environments. Remove the environments and variables to undo.
4. **Cloudflare.** With Matteo’s approval, the helper pins separate public release keys for staging and production, then uses a scoped token to deploy `briglia-update-authority` with rate limits and one SQLite Durable Object per product. The helper initializes the answer key and verifies both products. Each product’s first tap 2 commits a separate keys-only state before promotion so the app can verify answers. To undo before first use, remove the Worker and storage and revoke the token. Committed history cannot be rolled back.
5. **Apple and GitHub.** With Matteo’s approval, the helper exports the existing Developer ID Application identity as an encrypted p12 and sets `P12_BASE64` and `P12_PASSWORD` in tap 1 for signing. Matteo receives the offline backup and password separately. The helper deletes the export. Remove both secrets to stop CI signing.
6. **GitHub.** With Matteo’s approval, the helper sets `STAGING_RELEASE_KEY` and `PRODUCTION_RELEASE_KEY` only in tap 2 to sign each product’s manifests and states, gives Matteo encrypted offline backups and erases working copies. Remove the secrets to stop signing. Existing signatures remain valid.
7. **Apple and GitHub, after B8 acceptance.** Matteo himself creates a Developer-role team key in App Store Connect and enters `ASC_PRIVATE_KEY` (.p8 contents), `ASC_KEY_ID` and `ASC_ISSUER_ID` in tap 1 for notarization. Revoke the key in App Store Connect and delete all three secrets to undo.
8. **GitHub.** Set `CI_AUTORUN=true` only on the public repository `permaevidence/briglia-mac`. Leave it unset on `permaevidence/briglia-mac-private`. Remove the public variable to stop automatic tests.

## Operator details

CI, release and withdrawal repeat the Node pin in each `actions/setup-node` step.
`check_workflows.mjs` checks those versions against `scripts/release/node-version` and accepts only
the reviewed commits for `actions/checkout` v4.4.0, `actions/setup-node` v4.4.0,
`actions/upload-artifact` v4.6.2 and `actions/download-artifact` v4.3.0.
The sole exception is `permaevidence/briglia-mac/scripts/release@main`, which follows the protected
`main` branch guarded by the promotion check.

For step 2, activate the public tag ruleset on both `refs/tags/v*` and `refs/tags/staging-v*`
with no exclusions. Activate the `main` ruleset on `refs/heads/main`.
Keep `PRIVATE_READ_TOKEN` (private contents read, plus Actions read for confidential releases) and the public Git write credential
outside both repositories and workflows. Use the promotion host’s Git credential helper for the latter.
The guard checks every reachable commit, message, path and blob, including removed files.
Test runners may ship. Review the full history for privacy and licensing before promotion.

For step 3, confirm the read-only workflow token can see environment settings, deployment policies
and both rulesets including bypass details. Missing evidence stops the release before the build.
An admin can edit reviewer lists. The check compares both the login and the pinned user id.
Public CI and authorization check published releases with `node scripts/release/check_releases.mjs --check`.
The write jobs also see drafts. They check before candidate publication, during staging verification,
before and after tap 2 writes, and before withdrawal.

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

For step 8, confirm the variable on public and its absence on private. Private main pushes skip
every job. Manual dispatch runs the tests there. Only public CI checks the release list.

## Each release

Review `release.json` with the product, a fresh three-part version and an increasing sequence.
Only `staging-vX.Y.Z` selects `briglia-mac-staging` and only `vX.Y.Z` selects `briglia-mac`.
The reviewed product and version must match the tag.
The build stamps the compiled policy, version, sequence and bundle fields in the disposable checkout only.
The development build's empty release-key list stays unchanged.

Use the first line `Promote Briglia for Mac <tag>` on the reviewed private main commit.
Set both Git author and committer to `Perma Evidence SA <permaevidence@protonmail.com>`.
These self-asserted fields check consistency. Promotion commits need no signature. Each workflow
and its protections action must last have changed in a promotion or the pinned public root commit.
Set `PROMOTER=permaevidence` on the promotion host. Check out the full candidate with complete history,
including the current public main commit.

Run `scripts/release/prepromote.sh <full-SHA>` through the local build slot. It runs the same named
steps as `scripts/release/build.sh --ci` in a temporary detached worktree, including heavy Swift tests
and the authority’s networked `npm install`. Only a complete pass writes the mode-0600 record at
`~/.cache/briglia-mac-prepromote/<full-SHA>.json`. Rerun for any missing, incomplete or expired record.
Records last 24 hours. Pre-promotion requires the pinned Node version and records it in `node`.
Rerun pre-promotion if that field is missing or differs from the pin.

Preview `scripts/release/promote.sh <full-SHA> <tag>` without credentials. Append `--push` to verify
the record, history, public ancestry and private main, then push public main alone. The promoter
waits up to 90 minutes for successful public push CI on that exact main commit. It rechecks public
main and pushes only the tag. A failed check leaves the commit on public main without a release tag.
After a successful CI rerun, use `--tag-only` in place of `--push` to resume with the same SHA and tag.
This checks the record again and verifies the promotion on public main. An ordinary tag-only
resume needs no private read token.

For a confidential release, manually dispatch private `ci.yml` at the candidate and wait for success.
Add `--confidential` to both the initial push and any tag-only resume. Both CI runs are required.
The commit becomes public when main is pushed. CI itself never pushes.

Matteo approves signing first. The first run for a product commits a separate keys-only state
at the beginning of tap 2 and checks the active answer before promoting anything.
A manifest expires after 365 days. For production, the verified ZIP and DMG become an immutable
pre-release. After the anonymous check, Matteo approves publication of `meta-vX.Y.Z` as latest.

Staging stays a draft titled `STAGING TEST BUILD — not for use`. The staging write token reads its ZIP and DMG
by asset ID. Tap 2 commits staging state and adds `Briglia-Staging-macapp-manifest.sig.json` and
`Briglia-Staging-state.sig.json` to that draft. Never publish it. The app cannot fetch draft updates.
Signed-in GitHub users can download public run artifacts until deletion or expiry. Both staging
artifacts have one-day retention. After verification and run completion, review
`node scripts/release/step.mjs staging-cleanup X.Y.Z`. Append `--delete` with a `GH_TOKEN` that has
Actions and contents write access. Cleanup requires exactly one release run for the draft’s tag and
commit. It deletes and verifies removal of all its artifacts, then the draft and tag. Log the output.
Each dry run commits real, permanent states for `briglia-mac-staging` at the live authority.
Use a new staging version and sequence every time.

If confirmation is interrupted, resume the failed job with the same verified evidence.
Reconcile the authority and release id before taking any action. Never recreate the candidate
or move latest back based on a failed read. Watch for authority capacity warnings.
A product rollover needs a separately reviewed successor configuration and transition.

Dispatch withdrawal on a protected production tag with a version and printable reason.
Matteo approves once. The authority commit takes effect immediately.
An immutable `withdraw-vX.Y.Z-s<state-sequence>` pre-release mirrors the state without changing latest.

At the end of B9, after independent verification of the first notarized staging draft,
remove the Developer ID identity, dedicated keychain, exports and residual working keys from the Mac mini.
Verify their absence. Arrange Apple Development signing for future lab/tester copies and CI staging
Developer ID builds for VM copies. Those changes belong to B9.

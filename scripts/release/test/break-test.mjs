// Planted bugs for the release tools (Beta B, B8), written by the reviewer after acceptance, independently of the
// build. Each bug is applied alone to a scratch copy of the repository, the release tests are run, and the bug counts
// as caught only when at least one of the named tests fails on an AssertionError while every test of the unbroken
// suite still ran (same names, none cancelled, no timeout). Anything else is INCONCLUSIVE and fails the run like an
// escape. The control must come out inconclusive. Nothing here touches an account: the tests run print-only, with
// stand-ins and loopback servers. Modelled on authority/tools/break-test.mjs.
//
//   node scripts/release/test/break-test.mjs                 all bugs and the control
//   node scripts/release/test/break-test.mjs R2 R5           only these
//   node scripts/release/test/break-test.mjs --check-anchors every anchor occurs exactly once
import { cpSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync, symlinkSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, basename } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const ROOT = fileURLToPath(new URL("../../..", import.meta.url));
const P = "scripts/release/promote.mjs";
const PR = "scripts/release/protections.mjs";
const W = "scripts/release/check_workflows.mjs";
const A = "scripts/release/authority.mjs";
const D = "authority/tools/deploy.mjs";
const C = "scripts/release/config.mjs";
const V = "scripts/release/verify.mjs";
const G = "scripts/release/github.mjs";
const CR = "scripts/release/check_releases.mjs";
const CL = "scripts/release/cleanup.mjs";
const PP = "scripts/release/prepromote.mjs";
const RY = ".github/workflows/release.yml";
const BU = "scripts/release/bundle.mjs";
const SG = "scripts/release/sign.mjs";
const SCAN = "scripts/release_config_check.sh";

// A failure in either named test would count as caught. Plant each shared rule
// separately so each flavour has to catch its own omission.
const updateMarkers = " refuses each VM-only update marker, symbol and staged signing descriptor";
const storyIds = " refuses guest story ids in content, filenames and numbered evidence directories";
const guestListener = " refuses the guest provider and other paths on its listener independently";
const isolatedCommands = " refuses isolated VM commands, conditions and driver literals";
const observerNames = " refuses independent V9 observer names, resources and symbols";

function omitMark(id, flavor, mark, test = updateMarkers, array = "VM_TEXT") {
  const anchor = 'if [[ $FLAVOR == release || $FLAVOR == tester ]]; then VM_TEXT+=("${VM_ONLY[@]}"); fi';
  // zsh :# removes only the exact array element, leaving overlapping marks intact.
  const filter = `${array}=("\${(@)${array}:#${mark}}")`;
  return [id, SCAN, anchor, `${anchor}\nif [[ $FLAVOR == ${flavor} ]]; then ${filter}; fi`,
    `the ${flavor} scan omits the ${mark} marker`, [flavor + test]];
}

function omitTesterCommand(id, name) {
  return [id, SCAN, 'rb"vm [a-z][A-Za-z]+"',
    `rb"vm (?!${name}\\b)[a-z][A-Za-z]+" if sys.argv[2] == "tester" else rb"vm [a-z][A-Za-z]+"`,
    `the tester scan no longer recognises vm ${name} as a story command`, ["tester" + isolatedCommands]];
}

// [id, file, anchor (exactly once), replacement, what it breaks, the test(s) whose assertion must catch it | "control"]
export const BREAKS = [
  ["R1", P, 'console.log("Would verify private main, owner promotion, history and prepromote record"',
    'console.log("Verify private main, owner promotion, history and prepromote record"',
    "the promotion's default no longer only prints", ["testThePromotionPushesOnlyMainAndTheTagAndOnlyWithPush"]],
  ["R2", P, '  assert(!forbidden.some(pattern => pattern.test(text)), "forbidden content in history at " + id);',
    "  void text, id;", "forbidden content let through the published history",
    ["promotion refuses forbidden messages and deleted blobs even with a clean tip"]],
  ["R3", PR, '    assert.equal(env.can_admins_bypass, false, name + " admin bypass");\n', "",
    "an environment with admin bypass accepted", ["testTheProtectionsCheckFailsOnAnyMissingReviewerBypassOrTagRule"]],
  ["R4", W, '  assert(!/secrets/i.test(JSON.stringify(copy)), "secret outside the permitted environment step");\n', "",
    "a secret outside its environment accepted", ["testNoSecretIsReachableOutsideItsEnvironment"]],
  ["R5", A, 'if (res.status === 409 && ["expected_sequence_mismatch", "same_sequence_different_contents"].includes(result.error)) continue;',
    "if (false) continue;", "a lost compare-and-swap not read, rebuilt and signed again",
    ["testALostCompareAndSwapIsReadBuiltAndSignedAgain"]],
  ["R6", D, 'console.log("Would verify reviewed revision, deploy shared Worker and SQLite Durable Object, then check routes and answer proof for",',
    'console.log((process.env.ANSWER_KEY || "") + "Would verify reviewed revision, deploy shared Worker and SQLite Durable Object, then check routes and answer proof for",',
    "the deploy tool printing a key", ["testDeployPrintsOnlyWithoutTheFlagAndNeverPrintsAKey"]],
  ["R7", C, '  assert.equal(spec.product, product, "product differs from reviewed stamp");\n', "",
    "staging and production mixed", ["testStagingAndProductionNeverMix"]],
  ["R8", V, '      check("CDHash", path => equal(cdhash(tool, path), hash));\n', "",
    "a candidate whose CDHash is not compared", ["testTheCandidateVerifierFailsEveryForgedCopyControl"]],
  ["RV1", "scripts/release_config_check.sh", "refuse=(labtext labcode driver tester testpolicy vm) ;;",
    "refuse=(labtext labcode driver tester testpolicy) ;;", "a release build carrying the VM policy passes the scan",
    ["testTheReleaseScanFailsOnEachVMMarker"]],
  ["RV2", "scripts/release_config_check.sh", "    for name in files:", "    for name in ([] if 'Resources' in root else files):",
    "the VM scan skips nested resources", ["testTheReleaseScanFailsOnEachVMMarker"]],
  ["RV3", "scripts/release_config_check.sh", '("ascii", "utf-16le", "utf-16be")', '("ascii",)',
    "the VM scan misses UTF-16 marks", ["testTheReleaseScanFailsOnEachVMMarker"]],
  ["B7R1", SCAN, "if story_command(data):",
    'if (name.lower().endswith(".lab") or b"\\n" not in data) and story_command(data):',
    "a multiline story renamed as a binary resource escapes the content check",
    ["release refuses real stories and standalone commands without VM policy text"]],
  ["B7R2", SCAN, '    if data.startswith(b"bplist00") and plist_command(plistlib.loads(data)):\n        return True\n', "",
    "a binary plist length byte hides the start of a command in a string",
    ["release checks each binary plist string and preserves UTF-16 string boundaries"]],
  ["B7R3", SCAN, "if command.search(run[0][offset::2]):", 'if command.search(data.replace(b"\\0", b"")):',
    "stripping all NULs joins adjacent UTF-16 strings and hides a command after another word",
    ["release checks each binary plist string and preserves UTF-16 string boundaries"]],
  ["B7R4", SCAN, "guest=(?:reinstalled|answered)", "guest=answered",
    "a standalone guest=reinstalled condition passes the scan",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  ["VF10", SCAN, "|updateCheck=ready", "",
    "a standalone updateCheck=ready condition passes the scan",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  ["VF11", SCAN, "|updateDisplay=clean", "",
    "a standalone updateDisplay=clean condition passes the scan",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  ["VF12", SCAN, ' "vmRecoveryNoticeIsClean"', "",
    "the recovery notice helper passes the scan in release resources and symbols",
    ["release refuses VM driver names independently in resources and symbols"]],
  ["VG14", SCAN, "|restoredStarter=off", "",
    "a standalone restoredStarter=off condition passes the release scan",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  ["VH10", SCAN, "pairing=(?:choose|consent|starting", "pairing=(?:choose|starting",
    "a standalone pairing=consent condition passes the release scan",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  ["VH11", SCAN, ' "iphoneContinue"', "",
    "a standalone iphoneContinue command passes the release scan",
    ["release refuses real stories and standalone commands without VM policy text"]],
  ["VI7", SCAN, ' "pairing-consent"', "",
    "a standalone pairing-consent shot name passes the release scan",
    ["release refuses real stories and standalone commands without VM policy text"]],
  ["VI8", SCAN, "reinstall=(?:broken|copied|interference)", "reinstall=(?:broken|copied)",
    "a standalone reinstall=interference condition passes the release scan",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  ["VN19", SCAN, ' "vmRouterPickerMounted"', "",
    "the release scan misses the setup model picker marker in resources and symbols",
    ["release refuses VM driver names independently in resources and symbols"]],
  ["VN20", SCAN, ' "vmRouterModelFieldMounted"', "",
    "the release scan misses the setup custom model field marker in resources and symbols",
    ["release refuses VM driver names independently in resources and symbols"]],
  // Marks narrowed because the ordinary app has functions with the same names.
  ...[["RC1", "function observeTurn"], ["RC2", "function sameIntent"], ["RC3", "15terminalCommand"]].map(([id, mark]) =>
    [id, SCAN, `"${mark}"`, `"${mark.replace(/^function |^15/, "")}"`, `the release scan refuses the app's own function for ${mark}`,
      ["release refuses standalone VM conditions while allowing shared production words"]]),
  omitMark("RC4", "release", "function observeTurn", observerNames, "VM_CODE"),
  omitMark("RC5", "release", "function sameIntent", observerNames, "VM_CODE"),
  omitMark("RC6", "release", "15terminalCommand", isolatedCommands),
  // M4a: VM-only markers in release and tester bundles.
  omitMark("VS1", "release", "updateRow"),
  omitMark("VS2", "tester", "updateRow"),
  omitMark("VS3", "release", "setup=openrouter-skip"),
  omitMark("VS4", "tester", "setup=openrouter-skip"),
  omitMark("VS5", "release", "vm-cli-socket.log"),
  omitMark("VS6", "tester", "vm-cli-socket.log"),
  omitMark("VS7", "release", "slash-upgrade"),
  omitMark("VS8", "tester", "slash-upgrade"),
  omitMark("VS9", "release", "vmSocketCategory", updateMarkers, "VM_CODE"),
  omitMark("VS10", "tester", "vmSocketCategory", updateMarkers, "VM_CODE"),
  omitMark("VS11", "release", "vmSocketRecord", updateMarkers, "VM_CODE"),
  omitMark("VS12", "tester", "vmSocketRecord", updateMarkers, "VM_CODE"),
  ["VS13", SCAN, '    rb"|updateRow=legacy(?:-offer)?"\n', "",
    "the release scan no longer recognises standalone legacy update row conditions",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  ["VS14", SCAN, "openrouter-key|openrouter-skip|provider-choice", "openrouter-key|provider-choice",
    "the release scan no longer recognises setup=openrouter-skip as a story condition",
    ["release refuses standalone VM conditions while allowing shared production words"]],
  omitMark("VS15", "release", "b7-cli-"),
  omitMark("VS16", "tester", "b7-cli-"),
  ["VS17", SCAN, "or staged_key(data):", 'or (sys.argv[2] != "release" and staged_key(data)):',
    "the release scan accepts a renamed staged public-key descriptor", ["release" + updateMarkers]],
  ["VS18", SCAN, "or staged_key(data):", 'or (sys.argv[2] != "tester" and staged_key(data)):',
    "the tester scan accepts a renamed staged public-key descriptor", ["tester" + updateMarkers]],
  omitMark("VS19", "release", "5_v1_05_latest", storyIds),
  omitMark("VS20", "tester", "5_v1_05_latest", storyIds),
  omitMark("VS21", "release", "9_v9f_01_legacy", storyIds),
  omitMark("VS22", "tester", "9_v9f_01_legacy", storyIds),
  omitMark("VS23", "release", "9_v9f_02_install", storyIds),
  omitMark("VS24", "tester", "9_v9f_02_install", storyIds),
  omitMark("VS25", "release", "9_v9f_03_recover", storyIds),
  omitMark("VS26", "tester", "9_v9f_03_recover", storyIds),
  ["VS27", SCAN, "for entry in dirs + files:",
    'for entry in [d for d in dirs if sys.argv[2] != "release" or not re.match("[0-9]+-", d)] + files:',
    "the release scan skips numbered evidence directory names", ["release" + storyIds]],
  ["VS28", SCAN, "for entry in dirs + files:",
    'for entry in [d for d in dirs if sys.argv[2] != "tester" or not re.match("[0-9]+-", d)] + files:',
    "the tester scan skips numbered evidence directory names", ["tester" + storyIds]],
  omitMark("VS29", "release", "127.0.0.1:47393", guestListener),
  omitMark("VS30", "tester", "127.0.0.1:47393", guestListener),
  omitTesterCommand("VS31", "server"),
  omitTesterCommand("VS32", "serverSave"),
  omitTesterCommand("VS33", "providerClose"),
  omitTesterCommand("VS34", "showUpdateNotice"),
  omitTesterCommand("VS35", "skipSetupRouterKey"),
  omitMark("VS36", "tester", "vm-model", isolatedCommands),
  omitMark("VS37", "release", "vm-v9f-record-sockets"),
  omitMark("VS38", "tester", "vm-v9f-record-sockets"),
  ["S1", PR, "  assert(MATTEO !== PROMOTER && MATTEO !== owner, \"the owner and promoter cannot review\");\n  assert.equal(PROMOTER, owner);\n  assert.equal(MATTEO, reviewer.login);\n  for (const name of [\"tap-1-apple-signing\", \"mac-publish\", \"tap-2-publish-release\"]) {\n    const path = \"/environments/\" + name;\n    const env = await call(path);\n    assert.equal(env.can_admins_bypass, false, name + \" admin bypass\");\n    assert.equal(env.deployment_branch_policy?.custom_branch_policies, true);\n    assert.equal(env.deployment_branch_policy.protected_branches, false);\n    const reviewers = env.protection_rules.filter(r => r.type === \"required_reviewers\");\n    if (name === \"mac-publish\") {\n      assert.equal(reviewers.length, 0, \"automatic publication must not require a third tap\");\n    } else {\n      assert.equal(reviewers.length, 1);\n      const list = reviewers[0].reviewers;\n      assert.equal(reviewers[0].prevent_self_review, true, name + \" self-review\");\n      assert(list.length === 1 && list[0].type === \"User\" && list[0].reviewer.id === reviewer.id &&\n        list[0].reviewer.login === MATTEO, name + \" reviewer\");", "  assert.equal(PROMOTER, owner);\n  for (const name of [\"tap-1-apple-signing\", \"mac-publish\", \"tap-2-publish-release\"]) {\n    const path = \"/environments/\" + name;\n    const env = await call(path);\n    assert.equal(env.can_admins_bypass, false, name + \" admin bypass\");\n    assert.equal(env.deployment_branch_policy?.custom_branch_policies, true);\n    assert.equal(env.deployment_branch_policy.protected_branches, false);\n    const reviewers = env.protection_rules.filter(r => r.type === \"required_reviewers\");\n    if (name === \"mac-publish\") {\n      assert.equal(reviewers.length, 0, \"automatic publication must not require a third tap\");\n    } else {\n      assert.equal(reviewers.length, 1);\n      const list = reviewers[0].reviewers;\n      assert.equal(reviewers[0].prevent_self_review, true, name + \" self-review\");\n      assert(list.length === 1 && list[0].type === \"User\" && true &&\n        list[0].reviewer.login === MATTEO, name + \" reviewer\");", "the promoter (the account on this Mac) accepted as tap reviewer", ["only Matteo's pinned phone account can review and self-review is forbidden"]],
  ["S2", PR, "      assert.equal(reviewers[0].prevent_self_review, true, name + \" self-review\");\n", "", "a tap environment without prevent self-review accepted", ["only Matteo's pinned phone account can review and self-review is forbidden"]],
  ["S3", PR, "list[0].reviewer.id === reviewer.id &&", "true &&", "the reviewer matched by login only, not by the pinned id", ["only Matteo's pinned phone account can review and self-review is forbidden"]],
  ["S4", PR, "    assert.equal(person.email, \"permaevidence@protonmail.com\", \"unexpected promotion email\");\n", "", "a promotion commit with another email accepted", ["unlinked author and committer must both carry the reviewed Git identity"]],
  ["S5", PR, "    assert.deepEqual(commit.parents, [], \"publication must be a root commit\");\n", "", "the publication SHA accepted with a parent", ["only the pinned parentless publication counts without the promotion message"]],
  ["S6", CR, "    assert(!tag.startsWith(\"staging-\"), \"published staging tag\");\n", "", "a published staging tag let through", ["testThePublishedStagingReleaseIsRefused"]],
  ["S7", CR, "    assert(!marked, \"published release carries staging names\");\n", "", "a published release with staging names let through", ["testThePublishedStagingReleaseIsRefused", "testAReleaseCarryingStagingNamesIsRefused"]],
  ["S8", CR, "    assert(!marked, \"production release carries staging names\");\n", "", "a v* or meta-v* release with staging names let through", ["testAReleaseCarryingStagingNamesIsRefused"]],
  ["S9", CR, "    assert.equal(name, stagingTitle, \"wrong staging title\");\n", "", "a staging draft with another title let through", ["testAStagingDraftWithTheWrongTitleOrAssetIsRefused"]],
  ["S10", CR, "    assert(assets.every(a => /^Briglia-Staging-.+/.test(a.name)), \"wrong staging asset name\");\n", "", "a staging draft with non-staging asset names let through", ["testAStagingDraftWithTheWrongTitleOrAssetIsRefused"]],
  ["S11", G, "    assert(!tag.startsWith(\"staging-\"), \"cannot publish staging\");\n", "", "the publication path accepts a staging tag", ["testStagingNeverPublishesNeverCreatesMetaAndNeverTouchesLatest"]],
  ["S12", P, "    while (!await ciPassed(readPublicCI, sha, \"push\")) await wait(interval);", "    void readPublicCI;", "the tag pushed without waiting for public CI", ["promotion pushes main alone, waits for public push CI, then checks main and pushes only the tag"]],
  ["S13", P, "    assert(matches.length === 1 && matches[0].conclusion === \"success\", \"CI job did not pass: \" + name);", "    void matches;", "a green CI run with skipped test jobs accepted", ["promotion pushes main alone, waits for public push CI, then checks main and pushes only the tag", "confidential promotion and resume require the record, manual private CI and public push CI"]],
  ["S14", PP, "  assert(time <= now && now - time <= 24 * 60 * 60 * 1000, \"prepromote record expired or in the future\");", "  void time;", "an expired or future prepromote record accepted", ["prepromote requires a closed, fresh record covering exactly the passing CI rows"]],
  ["S15", W, "        assert(!/publish|latest|gh\\s+release\\s+(create|edit)/i.test(step.run), \"historical publication on staging\");", "        void step;", "a historical workflow that publishes on staging let through", ["testNoWorkflowPathPublishesStaging"]],
  ["S16", V, "      CFBundleDisplayName: displayName(record.product),", "      ...(record.product === staging ? { CFBundleDisplayName: \"Briglia Staging\" } : {}),", "the production candidate's display name unchecked", ["production and staging refuse each other's app and mounted volume names"]],
  ["S17", CL, "  const matches = runs.filter(r => r.event === \"push\" && r.head_sha === commit && r.head_branch === tag);", "  const matches = runs.filter(r => r.event === \"push\" && r.head_sha === commit).slice(0, 1);", "staging cleanup deletes artifacts of an ambiguous or wrong run", ["testStagingCleanupDeletesOnlyAStagingDraftAndItsTag"]],
  ["S18", G, "        if (exhausted || retryAfter !== null) {", "        if (true) {", "any 403 on a public read waited out as a rate limit", ["an ordinary public CI 403 fails immediately even with a reset header"]],
  ["S19", RY, "  verify-staging:\n    if: \"startsWith(github.ref, 'refs/tags/staging-v')\"\n    needs: \"publish-candidate\"\n    runs-on: \"macos-15\"\n    permissions: {\"contents\":\"write\"}", "  verify-staging:\n    if: \"startsWith(github.ref, 'refs/tags/staging-v')\"\n    needs: \"publish-candidate\"\n    runs-on: \"macos-15\"\n    permissions: {\"contents\":\"read\"}", "the staging check given a read-only token (it cannot see drafts)", ["testTheWorkflowGraphEnvironmentsPermissionsAndTapNamesAreExactlyTheDesigns"]],
  ["S20", RY, " && needs.verify-staging.result == 'skipped')", ")", "tap 2 runs for a release whose staging check did not skip", ["testTheWorkflowGraphEnvironmentsPermissionsAndTapNamesAreExactlyTheDesigns"]],
  // Ruleset visibility: each token checks what it can see; the guard checks the owner's view before any tag.
  ["T1", PR, "actors.length === 1 && actors[0]?.actor_type === \"RepositoryRole\"", "actors.length >= 1 && actors[0]?.actor_type === \"RepositoryRole\"", "the guard accepts an extra bypass actor beside the admin role", ["testTheGuardRefusesATagUnlessTheOwnerSeesExactlyTheAdminBypass"]],
  ["T2", PR, "      assert(!requireBypassActors, \"the owner token cannot read the ruleset's bypass actors\");\n", "", "the guard accepts bypass actors the owner token cannot see", ["testTheGuardRefusesATagUnlessTheOwnerSeesExactlyTheAdminBypass"]],
  ["T3", P, "  await protections(options.ownerApi, { MATTEO: options.matteo, PROMOTER: options.login }, { requireBypassActors: true });\n", "", "the tag pushed without the owner's protections check", ["testTheGuardRefusesATagUnlessTheOwnerSeesExactlyTheAdminBypass", "promotion pushes main alone, waits for public push CI, then checks main and pushes only the tag"]],
  ["T4", PR, "        log(`Bypass actors of ruleset ${JSON.stringify(rule.name)} are not visible to this job's token; ` +\n          \"the promotion guard verified them with the owner's token before the tag was pushed.\");\n", "", "the release check silent about bypass actors its token cannot see", ["testTheReleaseCheckAcceptsHiddenBypassActorsAndSaysSo"]],
  ["T5", PR, "      if (!notified.has(item.id)) {", "      if (true) {", "the not-visible line repeated for a ruleset listed twice", ["testTheReleaseCheckAcceptsHiddenBypassActorsAndSaysSo"]],
  ["T6", "scripts/release/action.yml", "        node-version: \"24.23.0\"", "        node-version: \"24\"", "the release check's composite action on an unpinned Node", ["testTheCompositeActionUsesThePinnedNode"]],
  ["T7", PR, "      assert.deepEqual(rule.bypass_actors, [], \"main protections unconfirmed\");\n", "", "visible bypass actors on main accepted", ["testTheMainRulesetIsRequired", "testTheGuardRefusesATagUnlessTheOwnerSeesExactlyTheAdminBypass"]],
  // Signing on macOS 15: the keychain on the search list, cleanup that never masks the error, public diagnostics only.
  ["K1", SG, "      security(\"list-keychains\", \"-d\", \"user\", \"-s\", chain, ...previousKeychains);\n", "", "the temporary keychain never put on the user search list (macOS 15 codesign cannot use it)", ["testNotaryJSONComesFromStdoutAlone", "testACleanupFailureNeverMasksTheError"]],
  ["K2", SG, "        try { security(\"list-keychains\", \"-d\", \"user\", \"-s\", ...previousKeychains); }\n        catch { console.error(\"could not restore the keychain search list\"); }\n", "", "the user search list never restored", ["testTheSearchListIsRestoredWhenSigningFails", "testTheKeychainNeverLocksDuringSigning"]],
  ["K3", SG, "        catch { console.error(\"could not restore the keychain search list\"); }\n", "        catch (error) { throw error; }\n", "a failed restore replaces the original error", ["testACleanupFailureNeverMasksTheError"]],
  ["K4", SG, "        catch { console.error(\"could not restore the keychain search list\"); }\n", "        catch { console.error(\"could not restore the keychain search list\"); return; }\n", "a failed restore skips the deletion and swallows the outcome", ["testACleanupFailureNeverMasksTheError"]],
  ["MR1", SG, "      sign(\"-i\", starter, host);\n      const rights = join(dir, \"Briglia.entitlements\");\n      writeFileSync(rights, appEntitlements);\n", "      const rights = join(dir, \"Briglia.entitlements\");\n      writeFileSync(rights, appEntitlements);\n      sign(\"-i\", starter, \"--entitlements\", rights, host);\n", "the helper signed with the microphone too", ["testOnlyTheAppHasAudioInput"]],
  ["MR2", V, "id === bundle ? { \"com.apple.security.device.audio-input\": true } : {},", "signedRights(tool, signed),", "the signed rights never compared", ["testOnlyTheAppHasAudioInput"]],
  ["K5", SG, "      security(\"set-keychain-settings\", chain);\n", "", "the temporary keychain left to lock itself after 300 s", ["testTheKeychainNeverLocksDuringSigning"]],
  ["K6", BU, "      log(\"codesign stderr: \" + (r.stderr ?? \"\"));\n", "", "codesign's stderr not printed", ["testCodesignOutputIsAlwaysPrinted"]],
  ["K7", BU, "[\"tar\", \"ditto\", \"hdiutil\", \"spctl\"].includes(tool)", "[\"tar\", \"ditto\", \"hdiutil\", \"spctl\", \"security\"].includes(tool)", "a failing security's stderr printed (it can carry credentials)", ["testCredentialToolsStaySilent"]],
  ["K8", BU, "    return credentialTool ? r.stdout.trimEnd() : (r.stdout + \"\\n\" + r.stderr).trim();", "    return (r.stdout + \"\\n\" + r.stderr).trim();", "the notary JSON parsed with notarytool's stderr joined", ["testNotaryJSONComesFromStdoutAlone"]],
  ["K9", SG, "        for (const { severity, path, message } of issues) {\n          console.log(JSON.stringify({ severity, path, message }));\n        }\n", "        for (const issue of issues) console.log(JSON.stringify(issue));\n", "the notary log printed with all its fields", ["testARejectedNotarizationPrintsOnlyTheLogIssues"]],
  ["K10", SG, "      console.log(identities);\n", "", "the signing identity not printed before signing", ["testFindIdentityIsPrintedBeforeTheFirstSignature"]],
  ["K11", SG, "/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id)", "id.length > 0", "the notary log fetched for an id that is not a submission UUID", ["testARejectedNotarizationPrintsOnlyTheLogIssues"]],
  // First run: the candidate verifier and the release scan each check the mounted image.
  ["DM1", V, "      equal(entries.length, 2);\n", "",
    "the candidate verifier accepts extra files beside the app and Applications link",
    ["the mounted image must contain only the app and the exact Applications link"]],
  ["DM2", V, '      equal(readlinkSync(join(mount, "Applications")), "/Applications");\n', "",
    "the candidate verifier accepts an Applications link to another destination",
    ["the mounted image must contain only the app and the exact Applications link"]],
  ["DM3", "scripts/release_config_check.sh", 'set(os.listdir(root)) != {"Briglia.app", "Applications"}',
    'not {"Briglia.app", "Applications"}.issubset(os.listdir(root))',
    "the release scan accepts extra files at the disk image root",
    ["the release scan checks the whole disk image without following the Applications link"]],
  ["DM4", "scripts/release_config_check.sh", 'os.readlink(link) != "/Applications"',
    'os.path.basename(os.readlink(link)) != "Applications"',
    "the release scan accepts a relative link to ../Applications",
    ["the release scan checks the whole disk image without following the Applications link"]],
  ["VA34", P, "still(-dark)?\\.png", "still\\.png",
    "promotion rejects the dark Bree fallback still",
    ["testThePromotionRefusesAnUnreviewedShaAPathOffTheListOrRedCI"]],
  ["MR3", BU, '"-d", "--entitlements", "-", "--xml", path', '"-d", "--entitlements", "-", path',
    "the signed rights asked for in a form that plutil can't read", ["testRealToolsReadTheSignedRights"]],
  ["CC1", P, '        assert(contracts.get(path).includes(id), "unexpected receiver contract blob in " + commit);', "        void id;",
    "shared examples with other contents let through", ["promotion accepts exactly the shared chat examples of the checkout"]],
  ["X1", C, 'export const production = "briglia-mac", staging = "briglia-mac-staging";', "export const production = ",
    "a syntax break (control: must be inconclusive)", "control"],
];

// Parses node's TAP output: top-level results, the error class of each failure, totals.
function parseTap(text) {
  const lines = text.split("\n");
  const results = [];
  for (let i = 0; i < lines.length; i++) {
    const m = /^(ok|not ok) \d+ - (.*)$/.exec(lines[i]);
    if (!m) continue;
    const entry = { ok: m[1] === "ok", name: m[2], errorName: null, failureType: null };
    for (let j = i + 1; j < lines.length && lines[j] !== "  ..."; j++) {
      const n = /^  name: '([A-Za-z]+)'$/.exec(lines[j]);
      if (n) entry.errorName = n[1];
      const f = /^  failureType: '([A-Za-z]+)'$/.exec(lines[j]);
      if (f) entry.failureType = f[1];
    }
    results.push(entry);
  }
  const total = (key) => {
    const m = new RegExp("^# " + key + " (\\d+)$", "m").exec(text);
    return m ? Number(m[1]) : null;
  };
  return { results, tests: total("tests"), cancelled: total("cancelled"), fail: total("fail") };
}

function testFiles(dir) {
  const folder = join(dir, "scripts/release/test");
  return readdirSync(folder).filter((f) => f.endsWith(".test.mjs")).sort().map((f) => join("scripts/release/test", f));
}

function runTests(dir) {
  const r = spawnSync(process.execPath, ["--test", "--test-reporter=tap", ...testFiles(dir)],
    { cwd: dir, encoding: "utf8", timeout: 300_000, env: { PATH: process.env.PATH, HOME: process.env.HOME } });
  return { code: r.status, timedOut: r.error?.code === "ETIMEDOUT", tap: parseTap(r.stdout || "") };
}

// "caught", "escaped" or "inconclusive", with a reason.
function classify(run, baseline, expect) {
  const { tap } = run;
  if (run.timedOut) return ["inconclusive", "the run timed out"];
  const names = tap.results.map((r) => r.name);
  if (tap.tests !== baseline.length || names.length !== baseline.length || names.some((n, i) => n !== baseline[i])) {
    return ["inconclusive", `ran ${tap.tests} tests, not the ${baseline.length} of the unbroken suite`];
  }
  if (tap.cancelled !== 0) return ["inconclusive", `${tap.cancelled} cancelled`];
  const failed = tap.results.filter((r) => !r.ok);
  if (failed.length === 0) return run.code === 0 ? ["escaped", "all tests pass"] : ["inconclusive", `exit ${run.code} with no failing test`];
  const asserted = failed.filter((r) => r.errorName === "AssertionError" && r.failureType === "testCodeFailure" &&
    (!Array.isArray(expect) || expect.some((prefix) => r.name.startsWith(prefix))));
  if (asserted.length === 0) {
    return ["inconclusive", "failures are not the named assertions: " + failed.map((r) => `${r.name} ${r.errorName}/${r.failureType}`).join(", ")];
  }
  const other = failed.length - asserted.length;
  return ["caught", `${asserted.length} assertion failure(s)` + (other ? `, ${other} other` : "")];
}

// The repository's sources without build products, dependencies or git data; the authority's dependencies are linked.
function scratchCopy() {
  const dir = mkdtempSync(join(tmpdir(), "briglia-release-breaks-"));
  const skip = new Set([".git", ".build", ".build-tester", "node_modules", ".swiftpm", "DerivedData"]);
  cpSync(ROOT, dir, { recursive: true, filter: (src) => !skip.has(basename(src)) });
  const modules = join(ROOT, "authority/node_modules");
  if (existsSync(modules)) symlinkSync(modules, join(dir, "authority/node_modules"));
  return dir;
}

if (process.argv[2] === "--check-anchors") {
  let bad = 0;
  for (const [id, file, find, replace] of BREAKS) {
    const n = readFileSync(join(ROOT, file), "utf8").split(find).length - 1;
    if (n !== 1 || find === replace) {
      console.log(`${id}: anchor occurs ${n} times`);
      bad++;
    }
  }
  console.log(`${BREAKS.length - bad} of ${BREAKS.length} anchors occur exactly once`);
  process.exit(bad ? 1 : 0);
}

const only = process.argv.slice(2);
const selected = only.length ? BREAKS.filter(([id]) => only.includes(id)) : BREAKS;
const unknown = only.filter((id) => !BREAKS.some(([b]) => b === id));
if (unknown.length || selected.length === 0) {
  console.error(unknown.length ? "unknown selection: " + unknown.join(" ") : "empty selection");
  process.exit(2);
}

const base = scratchCopy();
const unbroken = runTests(base);
rmSync(base, { recursive: true, force: true });
const baseline = unbroken.tap.results.map((r) => r.name);
if (unbroken.code !== 0 || unbroken.tap.results.some((r) => !r.ok) || baseline.length === 0 || unbroken.tap.tests !== baseline.length) {
  console.error("unbroken suite does not pass cleanly in the scratch copy; nothing to compare against");
  for (const r of unbroken.tap.results.filter((x) => !x.ok)) console.error("  failing: " + r.name);
  process.exit(2);
}
console.log(`unbroken: ${baseline.length} tests pass`);

let caught = 0;
let bugs = 0;
const problems = [];
for (const [id, file, find, replace, what, expect] of selected) {
  const kind = expect === "control" ? "control" : "bug";
  const dir = scratchCopy();
  const path = join(dir, file);
  const text = readFileSync(path, "utf8");
  if (text.split(find).length - 1 !== 1) {
    console.error(`${id}: anchor does not occur exactly once`);
    rmSync(dir, { recursive: true, force: true });
    process.exit(2);
  }
  writeFileSync(path, text.replace(find, () => replace));
  const [verdict, reason] = classify(runTests(dir), baseline, expect);
  rmSync(dir, { recursive: true, force: true });
  if (kind === "control") {
    const ok = verdict === "inconclusive";
    console.log(`${id}: ${ok ? "inconclusive as required" : "CONTROL FAILED, " + verdict} (${reason}) — ${what}`);
    if (!ok) problems.push(id);
    continue;
  }
  bugs++;
  if (verdict === "caught") caught++;
  else problems.push(id);
  console.log(`${id}: ${verdict === "caught" ? "caught" : verdict.toUpperCase()} (${reason}) — ${what}`);
}
console.log(`${caught} of ${bugs} planted bugs caught by assertions; controls ${problems.some((p) => p.startsWith("X")) ? "FAILED" : "ok"}`);
process.exit(problems.length ? 1 : 0);

## B7 app updates inside a disposable virtual Mac

Use a fresh guest and a private temporary directory for each run. The test release key's
public half is compiled into the VM build (`UpdatePolicy.vm`). Its private half is test data
for disposable virtual Macs, but it stays out of every repository (the promotion guard
refuses private key material): it lives on the B7 host as
`~/.cache/briglia-mac-app/vm/test-release-key.private.json` (mode 0600, fields `key_id`,
`public_hex` and an Ed25519 `jwk`). The harness copies it into the guest for the run, and only
the harness inside that guest imports the `jwk`. Never copy the key, policy, authority or test
state into either app bundle or this Mac’s real installation. Never launch the VM build on
this Mac. Delete the guest after the run.

1. Bind the guest’s HTTP listener only to `127.0.0.1:47391`. Route `/v1/` to the
   authority Worker under `workerd` with a fresh private disk directory in the
   clone so idle eviction preserves committed state.
   Configure only `briglia-mac-vm` with bundle ID `com.permaevidence.briglia.mac.vm`,
   `delay_seconds` 14400 and one release pin using the key file’s `key_id` and
   `public_hex` as `public_key_hex`. Generate a separate, guest-only answer key.
2. Follow `authority/test/workerd/driver.js` for the two state commits. Sign the UTF-8
   JSON payload bytes with `signEnvelope` from `authority/src/authority.js`, the key file’s
   key ID and its JWK imported with WebCrypto for Ed25519 signing. Use channel
   `briglia-update-authority-state` for each state. PUT the envelope string and
   `expected_sequence` to `/v1/state/briglia-mac-vm`. Start with expected sequence
   `null`, state sequence 1, the active answer public key, no history and no current release.
3. Read the CDHashes of the **final signed** `Briglia VM.app` and its
   `Contents/MacOS/BrigliaHost` with `codesign -d --verbose=4` inside the guest.
   Use both lowercase hashes, the VM bundle ID and its `.host` starter ID in the
   schema 1 manifest. Include a positive release sequence, version, publication and expiry
   times, team `D3NH2BPWCU`, minimum macOS 15.0, host API 1 and both artifact sizes and
   SHA-256 digests. Serve `Briglia-{version}.zip` and `Briglia-{version}.dmg` under
   `http://127.0.0.1:47391/download/v{version}/` with those exact URLs in the manifest.
   Use `briglia-mac` for both manifest channel fields. Sign with the same test release
   key and serve the envelope at `/macapp-manifest.sig.json` without redirects.
4. Commit state sequence 2 with expected sequence 1. Append the release sequence,
   `manifest_sha256` (SHA-256 of the signed payload bytes), `app_cdhash` and
   `starter_cdhash` to `promoted`. Set `highest_promoted_sequence` to the release
   sequence and `current` to its digest, sequence, version and publication time.
   Keep `withdrawn` empty. The app’s self check needs only this signed state and its
   own promoted CDHash. Update offers still require a fresh answer from
   `/v1/eligibility?product=briglia-mac-vm` and the four-hour wait.

## Running B7

Use the repository root on the B7 build Mac. Only the author runs these commands.
The host needs the existing M6b toolchain, its provisioned `m6b-base`, the shared
build slot, the local `~/Desktop/briglia-mac-cli` tag `v0.2.80`, the cached Node
24.23.0 and the arm64 workerd package. `B7_MODULES` can point at an existing
authority `node_modules` directory. Its default is in the sibling B8 checkout.

**Signing prerequisite.** The author supplies the executable `sign_vm.sh`
at the path below. It receives the assembled app path as its only argument.
Like `scripts/build_app.sh`, it uses the Developer ID in its dedicated
keychain and never uses the login keychain. It signs the starter first as
`com.permaevidence.briglia.mac.vm.host`, then the app as
`com.permaevidence.briglia.mac.vm`, both with hardened runtime and no
timestamp. The harness holds no signing identity or credentials. Preparation
requires the signer, verifies both Apple requirements, team and identifiers
and scans the signed bundle before packaging.

Run V4a first. Each command must succeed before the next run. Teardown can
also be run after an interruption.

```sh
# Start in the root of the private VM test checkout.
export B7_SIGN_VM=$HOME/.cache/briglia-mac-app/vm/sign_vm.sh
B7="$HOME/.cache/briglia-toolchain-m6b/venv/bin/python"
"$B7" scripts/vm/b7.py prepare
"$B7" scripts/vm/b7.py run V4a
"$B7" scripts/vm/b7.py teardown
```

Preparation assembles 1.0.1 and 1.0.2 through `slot.sh` in a scratch tree
under `.build-b7`. The two builds use DRIVER and the B7_GUEST test settings.
They keep the fixed VM update channel and Developer ID requirements. The
staged-copy notarization assessment is disabled for these local copies.
They also enable TEST_RELEASE_POLICY for the signed CLI. M6b packages two
executables from the same v0.2.80 archive. The Terminal installer still uses
numeric 0.2.80 metadata for the 0.2.80-dev executable on the guest file
channel (`rel`). The loopback channel (`cli`) signs that same executable as
0.2.80-dev. Both development fixtures retain M6b's sequence 9001 and
30-day validity, with the original tag's sequence 136 in the executable.
Only the second scratch build stamps sequence 9002 into the CLI. Its
0.2.99 loopback manifest also uses 9002 and expires after seven days.
The loopback signing key exists only in memory during preparation. Both
VM apps pin its public half. Repeat preparation when a required manifest expires.
The default `cli/latest/download/manifest.sig.json` names 0.2.99. Only the
original V1 phone and interruption guests serve the development release at
that URL to preserve their exact version checks and phone lab switches.

Each case gets a new headless clone. The first V4a case is `full`. To run
just that case use `run V4a full`. The suite continues with `too_new`,
`withdrawn`, `not_current`, `retired`, `unreachable`, `late`, `proof_a`,
`proof_b`, `proof_c`, `prepared`, `swapped`, `exchanged`, `verified`,
`switched`, `complete` and `rolled_back`. The first failure stops the suite.

The initial commits are the empty state and 1.0.1. After baseline setup,
promotion 3 makes 1.0.2 current. The late withdrawal commits state 4 as
the ZIP request arrives. Only the guest imports the test release JWK.
The guest generates its own answer key and runs the Worker in workerd
behind the loopback channel. The app and starter hashes come from the
unpacked, signed copies. Non-offer cases require two fresh window publications
and client state requests separate from the fixture's control probes. Proof C
reports the authenticated new peer as a mismatch and requires the production
rollback decision in `proofs.log`. Exit 85 hands the new or restored executable to the next
scripted launch. Exit 86 interrupts a journal write just after persistence,
or the exchange before its journal write in `swapped`. A matching one-shot
marker and the resulting journal are required. The guest checks the final
version, both CDHashes, staging cleanup, proof outcomes and swap-back count.

Use the same prepared artifacts for the remaining suites in order. The host
checks SHA-256 fingerprints of the checkout inputs and staged payload before
reading the test key for any suite. Repeat `prepare` after changing those
inputs. An older empty `ready` file cannot authorize a run.

```sh
"$B7" scripts/vm/b7.py run V1x
"$B7" scripts/vm/b7.py run V3
"$B7" scripts/vm/b7.py run V2
"$B7" scripts/vm/b7.py run V1
"$B7" scripts/vm/b7.py run V5
"$B7" scripts/vm/b7.py run V7
"$B7" scripts/vm/b7.py run V8
"$B7" scripts/vm/b7.py run V9f
"$B7" scripts/vm/b7.py teardown
```

- V1x copies the repair line, verifies the pasteboard and runs it in Terminal.
- V3 waits through actual expiry, cancels and kills the app with a pending
  child, then reopens, cancels the recorded child and exercises daemon paste.
  Only the loopback issuer receives the fake browser request. The final
  optional OpenRouter step checks the media route.
- V2 installs in Terminal, checks that adoption with an active provider
  skips both provider pages, moves the running owner and cycles Off and On.
  The host also requires the exact adoption trace in the first launch's
  scanned log.
  It checks that the same hosted daemon holds an idle-sleep assertion before
  turning keep-awake off, releases it while off and reacquires it when turned
  back on. It then observes the starter recover a killed hosted daemon.
- V1 checks the update channel again at Done, uses the Providers pane,
  confirms background operation and pairs an iPhone over two loopback
  relays and requests one short reply. Subsequent cases interrupt each CLI
  install checkpoint. At `made` and `unpacked`, Repair must offer reinstall
  and preserve items whose identities were never recorded. The other checkpoints
  must reach adoption. The `foreign` case adds a foreign file after `checked` and
  requires reinstall, preservation of that file and cleanup of recorded staging.
  The separate `latest` case completes fresh setup using the keyless loopback
  provider. It verifies both signatures, the latest request and versioned
  download in `channel.log`, the complete release in `cli-install.json` and
  the loopback trust floor. It compares the installed executable with the
  archive and checks its version and bundle. The installed CLI's
  `__release-identity` must independently report the signed version and
  sequence. See the `identity` field in `cli-latest.json`,
  `steps.log` and the story's `latest-installed.png`.
- V9f adopts the development CLI and starts it under the starter. The main
  window shows the legacy row before promotion, offers an app-only action
  after promotion and keeps the legacy row after handoff. The three story
  folders contain the pictures and driver logs. Check `proofs.log` for A/B/C
  and `update.json` for the completed exchange. Only V9f sets
  `private/vm-v9f-record-sockets`, before baseline setup and through handoff.
  Both builds of the B7 app and starter must record the build and request
  category before writing to the CLI socket. Request bodies stay out of the log.
  `cli-socket.log` must include host status traffic from both builds and
  contain no upgrade request, slash command or unknown category.
- V5 deletes the app while On and Off, records background items and survivors,
  restarts the clone and checks the full synthetic bot token and the Terminal
  owner's recovered conversation. Both observer logs must survive. The first
  stage records `PENDING_RESTART`. A separate SSH call checks the handoff and
  schedules a clean macOS shutdown. The host waits for Tart to exit before
  booting the same clone. Only the restart checks can produce `PASS`.
  V7 checks both commands on the result sheet and runs its exact chat command.
- V8 checks provider setup after Terminal installation (`nokey`), with a
  saved but inactive key (`haskey`), after removal and Stop using the app
  (`stopusing`), and after Terminal repair (`checkagain`). Each launch has
  its own setup history in `lab.log`. The driver checks the rendered
  OpenRouter button's default action before choosing it in `haskey`.
  While Off, `stopusing` signs in through the guest's loopback issuer,
  removes the now inactive OpenRouter profile and signs out with
  `subscription logout --official`. It requires an empty provider list
  before and after Stop using the app. A signed-out ChatGPT name can
  remain active without a configured profile. The `reinstall` case keeps
  the data and verifies the same named local server ID, endpoint and model
  across setup and reinstall, including the active Settings row.

The host reads only the test assistant's OpenRouter key at run time. It
scans all returned bytes and each tar member in memory before retaining
anything. The scanner checks an independent synthetic positive control.
A hit discards the entire pull and fails the run. Only V3, V1 phone and
the four V8 OpenRouter cases receive that key, over SSH stdin into a
guest-only 0600 file. The `haskey` case deletes that input before the app
opens. No credential, callback or pairing payload belongs in a story,
command argument or picture.
The driver accepts fixed guest paths for router, custom server and Telegram
input. Use Telegram pairing in a separate clone because its setup probe
redirects to the fake Bot API. Alongside the main and Settings windows, the
driver captures the Pairing window only for `shot pairing-consent` on the
iPhone consent page, before Continue requests a code. No VNC or guest
developer tools are needed.

Results appear in `.build-b7/runs/<suite>-<case>-<clone>/out`. Start with
`result`, `steps.log`, the numbered story folders and `observe.ndjson`.
V4a also records channel decisions and any completed proofs and transactions.
The runner serializes commands in this workspace and records the guest in
`.build-b7/clone` before cloning. Teardown and each new invocation recover
only that marked guest, including an earlier `b7d-<32 hex digits>` clone.
The runner waits for Tart to exit and verifies deletion before clearing the
marker. Other guests in the shared M6b Tart home are left alone. Teardown keeps
scanned evidence and prepared bundles. After all tests, remind
the coordinator that Matteo revokes the test key and the test assistant
needs a replacement.

The author can check driver units, the stripped VM controls, release scan
fixtures and the pull filter independently. The Python tests use the cached
Node (or `node` on PATH) with synthetic data and simulated loopback responses.

```sh
"$HOME/.cache/briglia-mac-app/slot.sh" mac-b7d-tests scripts/flavor_test.sh
"$HOME/.cache/briglia-mac-app/node/node-v24.23.0-darwin-arm64/bin/node" --test scripts/release/test/vm-policy.test.mjs
"$B7" -B scripts/vm/test_b7.py
```

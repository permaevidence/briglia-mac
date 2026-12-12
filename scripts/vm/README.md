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
   authority Worker under `workerd` with in-memory storage (see `authority/test/workerd.test.js`).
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
   times, team `D3NH2BPWCU`, minimum macOS 14.0, host API 1 and both artifact sizes and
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

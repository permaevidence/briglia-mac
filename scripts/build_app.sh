#!/bin/zsh
# Builds and signs the app bundle.
#
#   scripts/build_app.sh lab|release|tester|vm [out-dir]
#
# lab:     "Briglia Lab.app", its own bundle identifier, launchd label and
#          support folder; it can adopt only the stand-in or private CLI copy
#          inside the lab root and can never register against the real install.
#          The only bundle with the verifier's test policy (TEST_RELEASE_POLICY:
#          a lab manifest for a `-dev` CLI, Beta B design §3.2).
# release: "Briglia.app".
# tester:  "Briglia Test.app": the lab build pointed at the separate test
#          assistant in ~/.local/briglia-tester (its executable, its roots,
#          its data root only); its own identifiers; opens nothing outside.
# vm:      "Briglia VM.app", its own identity, fixed local app updates and
#          the script driver, for a disposable virtual Mac only. Never this Mac.
#
# The Swift build is heavy: run this through the shared build slot
# (heavy.sh mac-app-<label> scripts/build_app.sh …). Signing uses the
# Developer ID in its dedicated keychain, never the login keychain, and no
# timestamp server (a local test copy; nothing is sent to Apple).
set -eu
FLAVOR=${1:?lab, release, tester or vm}
HERE=${0:A:h}
unset BRIGLIA_STAMP
OUT=${2:-$HOME/.cache/briglia-mac-app/build/$FLAVOR}
IDENTITY=82AF794188AE7994D0BA19D2F380AA6EFA1C50CF
KEYCHAIN=$HOME/Library/Keychains/briglia-devid.keychain-db

source "$HERE/app_flavor.sh"
"$HERE/assemble_app.sh" "$FLAVOR" "$OUT"
APP="$OUT/$NAME.app"

security unlock-keychain -p "$(cat $HOME/.config/briglia-devid/keychain.pass)" $KEYCHAIN
sign() { codesign --force --options runtime --timestamp=none --keychain $KEYCHAIN -s $IDENTITY "$@" }
sign -i $LABEL "$APP/Contents/MacOS/BrigliaHost"
# The microphone for voice messages: only the app, as in the released one (scripts/release/bundle.mjs).
RIGHTS=$(mktemp -d -t briglia-rights)
/usr/libexec/PlistBuddy -c "Add :com.apple.security.device.audio-input bool true" "$RIGHTS/app.plist" > /dev/null
sign -i $BUNDLE_ID --entitlements "$RIGHTS/app.plist" "$APP"
codesign --verify --strict --deep "$APP"
codesign -d -r- "$APP" 2>&1 | sed -n 1,3p
codesign -d -r- "$APP/Contents/MacOS/BrigliaHost" 2>&1 | sed -n 1,3p

# Check this flavour's required and forbidden marks on the signed copy.
$HERE/release_config_check.sh "$APP" $FLAVOR
echo "built: $APP"

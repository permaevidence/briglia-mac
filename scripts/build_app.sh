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
# vm:      "Briglia.app" with the release identity and behaviour plus the
#          script driver, for a disposable virtual Mac only. Never this Mac.
#
# The Swift build is heavy: run this through the shared build slot
# (heavy.sh mac-app-<label> scripts/build_app.sh …). Signing uses the
# Developer ID in its dedicated keychain, never the login keychain, and no
# timestamp server (a local test copy; nothing is sent to Apple).
set -eu
FLAVOR=${1:?lab or release}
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
sign -i $BUNDLE_ID "$APP"
codesign --verify --strict --deep "$APP"
codesign -d -r- "$APP" 2>&1 | sed -n 1,3p
codesign -d -r- "$APP/Contents/MacOS/BrigliaHost" 2>&1 | sed -n 1,3p

# What a lab build has and a release build must not (and the control: the scan sees it in a lab build).
$HERE/release_config_check.sh "$APP" $FLAVOR
echo "built: $APP"

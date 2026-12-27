#!/bin/zsh
# scripts/assemble_app.sh lab|release|tester|vm <out-dir>
# No identity or keychain. The inventory is beside the app, never sealed inside it.
set -euo pipefail
FLAVOR=${1:?flavour}
HERE=${0:A:h}
REPO=${HERE:h}
OUT=${2:?output directory}
OUT=${OUT:a}
source "$HERE/app_flavor.sh"
VERSION=0.1.0
DISPLAY_NAME=$NAME
if [[ $FLAVOR == release && -n ${BRIGLIA_STAMP:-} ]]; then
  VERSION=$(node "$HERE/release/stamp.mjs" --read)
  if [[ $GITHUB_REF == refs/tags/staging-v* ]]; then DISPLAY_NAME="Briglia Staging"; fi
fi
BUILD=$(git -C $REPO rev-list --count HEAD)
if [[ $FLAVOR == release && -n ${BRIGLIA_STAMP:-} ]]; then BUILD=$BRIGLIA_STAMP; fi

cd $REPO/App
swift build -c release -j 2 --scratch-path .build-$FLAVOR $FLAGS --product Briglia
swift build -c release -j 2 --scratch-path .build-$FLAVOR $FLAGS --product BrigliaHost
BIN=$(swift build -c release --scratch-path .build-$FLAVOR $FLAGS --show-bin-path)

APP="$OUT/$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents"
cp "$BIN/Briglia" "$APP/Contents/MacOS/Briglia"
cp "$BIN/BrigliaHost" "$APP/Contents/MacOS/BrigliaHost"
# No debug map in a bundle: it names every object file by its path on this Mac (the builder's home folder).
strip -S "$APP/Contents/MacOS/Briglia" "$APP/Contents/MacOS/BrigliaHost"
cp Resources/{mascot,ginger,tofu,domino,rigatoni,hugo,mango,verdi}-head.png "$APP/Contents/Resources/"
cp Resources/bree-{start,typing,return}{,-dark}.mp4 Resources/bree-still{,-dark}.png "$APP/Contents/Resources/"
for character in ginger tofu domino rigatoni hugo mango verdi; do
  cp Resources/${character}-{start,typing,return}{,-dark}.mp4 Resources/${character}-still{,-dark}.png "$APP/Contents/Resources/"
done

# The icon, from the one PNG.
ICONSET=$(mktemp -d)/AppIcon.iconset
trap 'rm -rf "${ICONSET:h}"' EXIT
mkdir -p $ICONSET
for size in 16 32 128 256; do
  sips -z $size $size Resources/app-icon.png --out $ICONSET/icon_${size}x${size}.png >/dev/null
  sips -z $((size * 2)) $((size * 2)) Resources/app-icon.png --out $ICONSET/icon_${size}x${size}@2x.png >/dev/null
done
iconutil -c icns $ICONSET -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
  <key>CFBundleExecutable</key><string>Briglia</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>it</string></array>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Perma Evidence SA</string>
  <key>NSMicrophoneUsageDescription</key><string>Briglia uses the microphone to record voice messages for transcription.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Briglia keeps the projects it works on in Documents › Briglia, and opens the documents you ask it to work on.</string>
  <key>NSDesktopFolderUsageDescription</key><string>Briglia opens the files on your Desktop that you ask it to work on.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Briglia opens the files in Downloads that you ask it to work on.</string>
</dict></plist>
PLIST
# The same questions in Italian (macOS shows them when it asks about each folder; the starter and the Briglia it
# starts are this app's, so they show these too).
mkdir -p "$APP/Contents/Resources/it.lproj"
cat > "$APP/Contents/Resources/it.lproj/InfoPlist.strings" <<STRINGS
"NSMicrophoneUsageDescription" = "Briglia usa il microfono per registrare i messaggi vocali da trascrivere.";
"NSDocumentsFolderUsageDescription" = "Briglia tiene in Documenti › Briglia i progetti su cui lavora e apre i documenti su cui gli chiedi di lavorare.";
"NSDesktopFolderUsageDescription" = "Briglia apre i file sulla Scrivania su cui gli chiedi di lavorare.";
"NSDownloadsFolderUsageDescription" = "Briglia apre i file in Download su cui gli chiedi di lavorare.";
STRINGS

cat > "$APP/Contents/Library/LaunchAgents/$LABEL.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>BundleProgram</key><string>Contents/MacOS/BrigliaHost</string>
  <key>MachServices</key><dict><key>$LABEL.xpc</key><true/></dict>
  <key>AssociatedBundleIdentifiers</key><array><string>$BUNDLE_ID</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ExitTimeOut</key><integer>40</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" "$APP/Contents/Library/LaunchAgents/$LABEL.plist" "$APP/Contents/Resources/it.lproj/InfoPlist.strings" >/dev/null

(cd "$APP" && find . -type f -print | LC_ALL=C sort | while IFS= read -r file; do
  shasum -a 256 "$file"
done) > "$OUT/assembly.sha256"

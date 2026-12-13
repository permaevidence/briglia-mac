#!/bin/zsh
# The tester's places and the VM's compiled policy. Heavy: use the shared build slot.
set -eu
HERE=${0:A:h}
cd "$HERE/../App"
swift test -j 2 -Xswiftc -DLAB -Xswiftc -DTESTER --scratch-path .build-tester-tests --filter FlavorTests
swift test -j 2 -Xswiftc -DDRIVER --scratch-path .build-vm-tests --filter 'UpdateFlavorTests|VMStory'

# The optimized, stripped VM bundle must still carry every mark. Never sign or launch it here.
testTheReleaseScanFindsEachMarkerInAVMBuild() {
  "$HERE/assemble_app.sh" vm "$OUT"
  local app="$OUT/Briglia VM.app" id=com.permaevidence.briglia.mac.vm
  local agent="$app/Contents/Library/LaunchAgents/$id.host.plist"
  [[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == $id ]]
  [[ $(plutil -extract CFBundleDisplayName raw "$app/Contents/Info.plist") == "Briglia VM" ]]
  [[ $(plutil -extract Label raw "$agent") == $id.host ]]
  [[ $(plutil -extract AssociatedBundleIdentifiers.0 raw "$agent") == $id ]]
  [[ $(plutil -extract MachServices xml1 -o - "$agent") == *"<key>$id.host.xpc</key>"* ]]
  "$HERE/release_config_check.sh" "$app" vm --unsigned
}
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
testTheReleaseScanFindsEachMarkerInAVMBuild

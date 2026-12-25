#!/bin/zsh
# Each flavour's own places and the VM's compiled policy. Heavy: use the shared build slot.
set -eu
HERE=${0:A:h}
cd "$HERE/../App"
swift test -j 2 -Xswiftc -DLAB -Xswiftc -DTESTER --scratch-path .build-tester-tests --filter FlavorTests
swift test -j 2 -Xswiftc -DLAB --scratch-path .build-lab-tests --filter 'AssistantDisplay(Origin|Capture)Tests'
swift test -j 2 -Xswiftc -DDRIVER --scratch-path .build-vm-tests --filter 'UpdateFlavorTests|VMStory|AssistantDisplay(Origin|Capture)Tests'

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

# Check the same unsigned assembly, including its resource inventory.
testAssemblyContainsEveryCharacterAsset() {
  local resources="$OUT/Briglia VM.app/Contents/Resources" character file
  for character in bree ginger tofu domino rigatoni hugo mango verdi; do
    for file in start.mp4 start-dark.mp4 typing.mp4 typing-dark.mp4 return.mp4 return-dark.mp4 still.png still-dark.png; do
      cmp "Resources/$character-$file" "$resources/$character-$file"
      grep -Fq "  ./Contents/Resources/$character-$file" "$OUT/assembly.sha256"
    done
  done
  for character in mascot ginger tofu domino rigatoni hugo mango verdi; do
    cmp "Resources/$character-head.png" "$resources/$character-head.png"
  done
  # Only the eight heads, generated icon and localization directory accompany the 64 files.
  local -a entries
  entries=("$resources"/*(DN))
  [[ ${#entries} == 74 && -f "$resources/AppIcon.icns" && -d "$resources/it.lproj" ]]
}
testAssemblyContainsEveryCharacterAsset

#!/bin/zsh
# What each flavour carries, read from the built bundle. Nothing is run: the binaries are only read.
#
#   scripts/release_config_check.sh <path to the .app> release|lab|tester|vm
#
# Marks (text: string literals of 16 bytes or more, shorter ones can be immediates; code: symbol names,
# the debugger's map excluded, since it only names files):
#   lab text     the lab root, the lab's identifiers and CLI name
#   lab code     the staged probe and the lab root (shared by the lab and tester builds)
#   driver       the script driver (lab, tester and vm builds)
#   tester text  the test assistant's root, executable and the tester build's identifier
#   verifier     the CLI's own release verifier with its production key (Beta B design §3.2): every flavour
#   test policy  the verifier's test-only version rule ("X.Y.Z-dev", TEST_RELEASE_POLICY): the lab build only.
#   vm policy    the VM app update key, key id, loopback address, product and bundle id
#
# release: the verifier MUST be found; none of the other marks; and neither binary may name a path in
#          the builder's home folder (assemble_app.sh strips the debug map).
# lab:     lab text, lab code, the driver, the verifier and the test policy MUST be found (the control:
#          a scan that cannot see a mark in the lab build proves nothing about the release build); no
#          tester text.
# tester:  tester text, lab code, the driver and the verifier MUST be found; no lab text (no lab root,
#          and no environment variable that could point it elsewhere); no test policy.
# vm:      the driver, verifier and every VM mark MUST be found; no lab text, lab code, tester text
#          or CLI test policy.
set -u
APP=${1:?the .app}; FLAVOR=${2:?release, lab, tester or vm}
BINARIES=("$APP/Contents/MacOS/Briglia" "$APP/Contents/MacOS/BrigliaHost")
for b in $BINARIES; do [ -f "$b" ] || { echo "missing: $b" >&2; exit 64 }; done
TEXT=$(mktemp) || exit 1
SYMS=$(mktemp) || exit 1
VM=$(mktemp) || exit 1
trap 'rm -f "$TEXT" "$SYMS" "$VM"' EXIT
for b in $BINARIES; do strings -a "$b"; done > $TEXT
cat "$APP/Contents/Info.plist" "$APP"/Contents/Library/LaunchAgents/*.plist >> $TEXT
for b in $BINARIES; do nm -a "$b" 2>/dev/null | awk '$2 != "-"'; done > $SYMS

LAB_TEXT=("com.permaevidence.briglia.mac.lab" "BRIGLIA_MAC_LAB_ROOT" ".cache/briglia-mac-app/lab/root" "bin/briglia-maclab")
LAB_CODE=("labProbe" "labRoot")
DRIVER_TEXT=("--lab-unregister")
DRIVER_CODE=("LabScript")
TESTER_TEXT=("com.permaevidence.briglia.mac.test" ".local/briglia-tester" "bin/briglia-tester")
VERIFIER_TEXT=("briglia-cli-release-v1-94d967bae0867c2e" "/releases/download/v{version}/")
TESTPOLICY_TEXT=('^[0-9]+\.[0-9]+\.[0-9]+-dev$')
VM_TEXT=("167d04161da4648bc1a554702ce086f5b27dabdf2bd2ccbad66a59b9e8679785"
         "briglia-disposable-vm-test-release-v1-167d04161da4648b"
         "127.0.0.1:47391" "briglia-mac-vm" "com.permaevidence.briglia.mac.vm")

# Scan every file, including nested resources, binary plists and UTF-16 strings.
# Do this even for --unsigned (B8 assembly and both unpacked candidate copies).
/usr/bin/python3 -I -B - "$APP" "${VM_TEXT[@]}" > "$VM" <<'PY' || exit 1
import os, stat, sys

def fail(error):
    raise error

marks = {m: [m.encode(e) for e in ("ascii", "utf-16le", "utf-16be")] for m in sys.argv[2:]}
for root, dirs, files in os.walk(sys.argv[1], onerror=fail):
    for name in files:
        path = os.path.join(root, name)
        if not stat.S_ISREG(os.lstat(path).st_mode):
            continue
        with open(path, "rb") as f:
            data = f.read()
        for mark, encodings in marks.items():
            if any(value in data for value in encodings):
                print(mark)
PY

case $FLAVOR in
  release) want=(verifier);                                    refuse=(labtext labcode driver tester testpolicy vm) ;;
  lab)     want=(labtext labcode driver verifier testpolicy);  refuse=(tester vm) ;;
  tester)  want=(tester labcode driver verifier);              refuse=(labtext testpolicy vm) ;;
  vm)      want=(driver verifier vm);                          refuse=(labtext labcode tester testpolicy) ;;
  *) echo "release, lab, tester or vm" >&2; exit 64 ;;
esac

bad=0; seen_n=0
seen() { grep -q -F -e "$2" $1 }
group() {   # group <name> → "file mark" lines
  case $1 in
    labtext) for m in $LAB_TEXT; do echo "$TEXT $m"; done ;;
    labcode) for m in $LAB_CODE; do echo "$SYMS $m"; done ;;
    driver)  for m in $DRIVER_TEXT; do echo "$TEXT $m"; done; for m in $DRIVER_CODE; do echo "$SYMS $m"; done ;;
    tester)  for m in $TESTER_TEXT; do echo "$TEXT $m"; done ;;
    verifier) for m in $VERIFIER_TEXT; do echo "$TEXT $m"; done ;;
    testpolicy) for m in $TESTPOLICY_TEXT; do echo "$TEXT $m"; done ;;
    vm) for m in $VM_TEXT; do echo "$VM $m"; done ;;
  esac
}
for g in $want; do
  group $g | while read -r f m; do
    if seen $f "$m"; then seen_n=$((seen_n + 1)); else echo "FAILED (control): the scan cannot see \"$m\" ($g) in the $FLAVOR build"; bad=1; fi
  done
done
for g in $refuse; do
  group $g | while read -r f m; do
    seen $f "$m" && { echo "FAILED: a $FLAVOR build carries \"$m\" ($g)"; bad=1 }
  done
done
# A release build names no path of the Mac it was built on (the builder's home folder).
if [ $FLAVOR = release ]; then
  id=com.permaevidence.briglia.mac
  label=$id.host
  agent="$APP/Contents/Library/LaunchAgents/$label.plist"
  [[ $(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist") == $id &&
     $(plutil -extract Label raw "$agent") == $label &&
     $(plutil -extract AssociatedBundleIdentifiers.0 raw "$agent") == $id &&
     $(plutil -extract BundleProgram raw "$agent") == Contents/MacOS/BrigliaHost ]] || exit 1
  # The unsigned assembly carries both Developer ID clauses. The executable's
  # short team literal can be an immediate. Check it in the reviewed source,
  # and ask Security to enforce both full requirements on signed copies.
  source_dir=${0:A:h:h}/App/Sources/HostKit
  grep -Fq 'static let teamID = "D3NH2BPWCU"' "$source_dir/Flavor.swift" || exit 1
  grep -Fq 'static let bundleID = "com.permaevidence.briglia.mac"' "$source_dir/Flavor.swift" || exit 1
  grep -Fq 'static let hostLabel = bundleID + ".host"' "$source_dir/Flavor.swift" || exit 1
  grep -Fq 'identifier \"\(identifier)\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and ' "$source_dir/Update/UpdatePolicy.swift" || exit 1
  grep -Fq 'certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(teamID)\"' "$source_dir/Update/UpdatePolicy.swift" || exit 1
  grep -Fq 'and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]' "$source_dir/Flavor.swift" || exit 1
  for oid in 1.2.840.113635.100.6.2.6 1.2.840.113635.100.6.1.13; do
    seen "$TEXT" "$oid" || exit 1
  done
  if [[ ${3:-} != --unsigned ]]; then
    for target in "$APP" "$APP/Contents/MacOS/BrigliaHost"; do
      identifier=$id
      [[ $target == "$APP" ]] || identifier=$label
      requirement='identifier "'$identifier'" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "D3NH2BPWCU"'
      codesign --verify --strict -R="$requirement" "$target" || exit 1
    done
  fi
  for b in $BINARIES; do
    n=$(LC_ALL=C grep -a -c -F "$HOME/" "$b")
    [ "$n" = 0 ] || { echo "FAILED: ${b:t} names this Mac's home folder ($n places)"; bad=1 }
  done
fi
[ $bad = 0 ] || exit 1
echo "$FLAVOR-config check: ${seen_n} required marks seen (${want:-none}); none of ${refuse:-nothing} present"

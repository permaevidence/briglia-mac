#!/bin/zsh
# What each flavour carries, read from the built bundle. Nothing is run: the binaries are only read.
#
#   scripts/release_config_check.sh <path to the .app> release|lab|tester|vm|vm-b7 [--unsigned] [--dmg|--v9 [--v9-observers]]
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
#          or CLI test policy. The separate vm-b7 scratch assembly requires the CLI test policy too.
set -u
APP=${1:?the .app}; FLAVOR=${2:?release, lab, tester or vm}
# Check the mounted root before reading any app files. Never follow the drag destination.
if [[ ${3:-} == --dmg || ${4:-} == --dmg ]]; then
  /usr/bin/python3 -I -B - "$APP" <<'PY' || exit 1
import os, stat, sys

root, name = os.path.split(sys.argv[1])
root = root or "."
link = os.path.join(root, "Applications")
if (name != "Briglia.app" or set(os.listdir(root)) != {"Briglia.app", "Applications"}
        or not stat.S_ISDIR(os.lstat(sys.argv[1]).st_mode)
        or not stat.S_ISLNK(os.lstat(link).st_mode) or os.readlink(link) != "/Applications"):
    sys.exit("FAILED: unexpected disk image layout")
PY
fi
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
VM_CODE=("VMStory" "VMRun" "vmCheckAttempt" "vmCheckedNotice" "vmPublishedSerial" "vmRecoveryNoticeIsClean"
         "vmSetupTrace" "vmRouterKeyMounted" "vmRouterPickerMounted" "vmRouterModelFieldMounted"
         "vmRouterDefault" "localActive" "vmSocketCategory" "vmSocketRecord" "vmSocketEnabled")
VM_CODE+=("vmUnifiedRow")
# The app has functions of its own named observeTurn, sameIntent and terminalCommands. The first two are searched for
# as the guest's JavaScript declares them, and the driver's terminalCommand with the length that Swift puts before a name.
VM_CODE+=("V9Interruption" "V9InterruptionTests" "V9Tests" "V9_GUEST" "B7_V9_DAEMON_SHA256"
          "observe_busy" "v9Clock" "v9Reply" "check_v9_observations" "observeInterruption"
          "phoneExecution" "phoneAudit" "busyArtifact" "beforeBusyArtifact" "observeBusy" "function observeTurn"
          "turnRequest" "idleSpan" "function sameIntent" "beforeMac" "v9Downloads" "v9PublicEvidence"
          "v9_payload" "v9_public_files" "v9_transfer" "v9Write" "test_v9_" "testV9" "testVMStoryV9"
          "v9ChannelChecks" "v9InterruptionChecks" "v9ExportChecks")
VM_CODE+=("B7_V9_SOURCE" "v9BusyChannelChecks")
VM_CODE+=("vmAssistant" "vmPress" "vmOpener" "vmPasswordAccepted")
# The tester shares LabScript commands, but never the VM driver's conditions,
# recorder, guest evidence or loopback signing material.
VM_ONLY=("updateRow" "setup=openrouter-skip" "vm-cli-socket.log" "slash-upgrade"
         "vm-v9f-record-sockets" "b7-cli-" "STAGED.json" "cli-latest.json" "cli-socket.log"
         "latest-installed" "legacy-after" "shot legacy" "b7_5_v1_05_latest" "b7_9_v9f_"
         "v1_latest" "legacy_cli" "legacy_socket" "legacyOwner" "cliFile" "stage_cli.mjs" "cli.mjs"
         "B7_CLI_ID" "B7_CLI_PUBLIC_HEX")
# guest.sh logs the bare id and prefixes it with an arbitrary step number
# in evidence directories. Match the id anywhere in content or a path component.
VM_ONLY+=("5_v1_05_latest" "9_v9f_01_legacy" "9_v9f_02_install" "9_v9f_03_recover")
# The provider, sign-in issuer and Telegram fixture share this listener.
VM_ONLY+=("127.0.0.1:47393")
V9_TEXT=("b7-cli-v9-guest-key-" "http://127.0.0.1:47391/v9-cli"
         "guest=v9-provider-busy" "guest=v9-resumed"
         "v9HoldProviderTurn" "v9SubmitPhoneRequest" "v9WaitingObserved"
         "updateRow=v9-both" "updateRow=v9-off" "updateRow=v9-saved" "updateRow=v9-installed"
         "updateRow=v9-managed" "updateRow=v9-waiting" "updateRow=v9-done" "updateRow=v9-partial")
VM_ONLY+=("${V9_TEXT[@]}" "9_v9a_" "9_v9b_" "9_v9c_" "9_v9d_" "9_v9e_"
         "prepare_v9.py" "v9.sh" "v9.mjs" "v9_probe" "v9_story" "v9_complete" "v9_observer" "--v9"
         "b7-v9-" "b7-v9-engine" "V9 held turn" "v9 order verified" "starter_killed_daemon_alive" "daemon_ended"
         "127.0.0.1:47394" "127.0.0.1:47395")
VM_ONLY+=("0.2.84.tgz" "0.2.85.tgz" "--v9-interrupt" "--v9-observers" "V9Interruption.swift" "V9InterruptionTests.swift"
         "V9a-both-b7-" "V9b-busy-b7-" "V9c-phone-b7-" "V9c-starter_killed_daemon_alive-b7-"
         "V9c-daemon_ended-b7-" "V9d-off-b7-" "V9e-partial-b7-" "v9-channel.fixture.mjs")
for suffix in launch cut once interrupted restart ended accepted turn-end checking clock-error artifact public; do
  VM_ONLY+=("v9-$suffix")
done
for suffix in pin.json pair cli evidence.mjs hold submit observed busy provider-busy resumed device relays inflight release released \
              disconnected result.json phone.json recovery.json rollback.json waited retry first second old new deferred \
              finished selection settled turn off both saved installed managed waiting done partial phone stage baseline \
              finish 0.2.84 0.2.85 starter_killed_daemon_alive daemon_ended; do
  VM_ONLY+=("v9-$suffix")
done
# The stories with several assistants.
VM_ONLY+=("10_v10_" "several.sh" "several.mjs" "prepare_v10.py" "v10-engines" "--v10"
         "labAdded" "workBack" "runnerBack" "workBroken" "workMended" "workBusy" "updateHeld"
         "retryAssistant" "pickCharacter" "passwordAccepted" "highEffort")
# These strings are unique to the driver. Shared UI terms like "install" are
# forbidden only in command form. Short literals can disappear into immediates.
VM_ONLY+=(
            "showUpdateNotice" "routerFile" "serverFile" "telegramFile"
            "providerAdd" "providerClose" "serverSave" "routerSave" "voiceKey"
            "routerKeyRendered" "chooserRendered" "routerSelected" "localActive" "routerActive" "vmLocalBinding"
            "interruptChild" "pasteCallback" "iphoneContinue" "simulateScan" "pairedDone"
            "pairing-consent"
            "telegramBegin" "telegramStart" "telegramAccept" "telegramReject"
            "telegramWait" "telegramPaired" "15terminalCommand" "vm-model"
            "setupAwake" "awakeBeforeOffChecked" "awakeOffChecked")
STORY_TEXT=("LabScript" "--lab-script" "--lab-out" "--lab-status" "--lab-unregister"
            "keepAwakeOff" "keepAwakeOn")
TESTER_TEXT=("com.permaevidence.briglia.mac.test" ".local/briglia-tester" "bin/briglia-tester")
VERIFIER_TEXT=("briglia-cli-release-v1-94d967bae0867c2e" "/releases/download/v{version}/")
TESTPOLICY_TEXT=('^[0-9]+\.[0-9]+\.[0-9]+-dev$')
VM_TEXT=("167d04161da4648bc1a554702ce086f5b27dabdf2bd2ccbad66a59b9e8679785"
         "briglia-disposable-vm-test-release-v1-167d04161da4648b"
         "127.0.0.1:47391" "briglia-mac-vm" "com.permaevidence.briglia.mac.vm"
         "driver-fault-point-" "installFromSettings" "/Users/bri/vmapp/private"
         "updateRow=legacy-offer" "skipSetupRouterKey" "setupServerActive"
         "http://127.0.0.1:47393/api/accounts/authorize?")
if [[ $FLAVOR == vm-b7 ]]; then VM_TEXT+=("vm-cli-socket.log" "vm-v9f-record-sockets" "b7-cli-"); fi
if [[ $FLAVOR == vm-b7 && ( ${3:-} == --v9 || ${4:-} == --v9 ) ]]; then VM_TEXT+=("${V9_TEXT[@]}"); fi
if [[ $FLAVOR == vm-b7 && ( ( ${3:-} == --v9 && ${4:-} == --v9-observers ) ||
                            ( ${4:-} == --v9 && ${5:-} == --v9-observers ) ) ]]; then
  # Only the main executable dispatches the interruption command. The
  # guest JS, scratch CLI instrumentation and tests do not ship in this app.
  LC_ALL=C grep -aFq -e '--v9-interrupt' "$APP/Contents/MacOS/Briglia" ||
    { echo "FAILED (control): missing --v9-interrupt in Briglia"; exit 1 }
fi
if [[ $FLAVOR == release || $FLAVOR == tester ]]; then VM_TEXT+=("${VM_ONLY[@]}"); fi

# Scan every file, including nested resources, binary plists and UTF-16 strings.
# Do this even for --unsigned (B8 assembly and both unpacked candidate copies).
/usr/bin/python3 -I -B - "$APP" "$FLAVOR" "${VM_TEXT[@]}" "${VM_CODE[@]}" "${STORY_TEXT[@]}" > "$VM" <<'PY' || exit 1
import gzip, io, json, os, plistlib, re, stat, sys, zlib

def fail(error):
    raise error

marks = {m: [m.encode(e) for e in ("ascii", "utf-16le", "utf-16be")] for m in sys.argv[3:]}
# Match individual LabScript and VMStory commands even without a .lab name or
# policy mark. Bare "quit" and "cancelEarlierSignIn" occur in production.
seconds = rb"\+?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"
# LabScript handles setup and found in tester builds too. The explicit
# setup=openrouter-skip marker above remains forbidden in both flavours.
shared_commands = (
    rb"wait " + seconds + rb" [A-Za-z]+=",
    rb"sleep " + seconds,
    rb"(?<![A-Za-z])shot [A-Za-z0-9_-]",
    rb"(?<![A-Za-z])(?:press|banner|answer yes) [a-z][A-Za-z]*|answer no\b",
    rb"settings (?:open|general|providers|keys|permissions|advanced|keepAwakeOff|keepAwakeOn"
    rb"|agentMail(?:Edit|Key|Save|Remove)|readShell)",
    rb"setup (?:acceptTerms|understood|next|back|lessAccess(?:Confirmed)?|keepAwake (?:on|off)"
    rb"|assistant(?:Save|Skip)|email(?:Yes|Skip|Key|Save)|moveNow|moveWhenIdle|notNow|finish|allowDocuments|language)",
    rb"\b(?:found=(?:install|installed|resume)|setup=(?:openrouter-key|openrouter-skip|provider-choice))\b",
)
vm_commands = (
    rb"vm v9(?:HoldProviderTurn|SubmitPhoneRequest|WaitingObserved)\b",
    rb"\b(?:guest=v9-(?:provider-busy|resumed)|updateRow=v9-(?:both|off|saved|installed|managed|waiting|done|partial))\b",
    rb"vm [a-z][A-Za-z]+",
    rb"cancelEarlier\b",
    rb"\bassert [A-Za-z]+=",
    rb"\banswer yes installUpdate\b",
    # VMStory also compares runtime values such as provider status and errors.
    rb"wait " + seconds + rb" (?:reinstall|install|packs|setupAwake|provider|media|signin|pairing|guest|leave"
    rb"|offer|updateRow|updateCheck|updateDisplay|notice|failure|version|action|transaction|restoredStarter"
    rb"|assistants|form|press|ready|effort|engine|window)=",
    # Distinctive VMStory conditions can be packaged without a wait command.
    # Keep shared words like "answered" and "reinstalled" legal on their own.
    rb"\b(?:guest=(?:reinstalled|answered)"
    rb"|signin=(?:earlier|gone|paste|child|daemon|cancelled|expired)"
    rb"|notice=(?:(?:manifest|network):[\w-]+|up_to_date|waiting|could_not_check)"
    rb"|updateCheck=ready|updateDisplay=clean|restoredStarter=off"
    rb"|updateRow=legacy(?:-offer)?"
    rb"|offer=[0-9]+\.[0-9]+\.[0-9]+"
    rb"|reinstall=(?:broken|copied|interference)"
    rb"|install=(?:interrupted|installed)|packs=ready|leave=done|media=openrouter"
    rb"|provider=(?:ready|saved|router|models|voice|routerKeyRendered|chooserRendered|routerSelected|localActive|routerActive|setupServerActive)"
    rb"|pairing=(?:choose|consent|starting|code|ended|paired|intro|preparing|token|waiting"
    rb"|candidate|saving|notFinished|failed|closed)"
    rb"|action=(?:installUpdate|leaveQuit|stopUsingApp)|failure=proof_[abc]"
    rb"|action=start|version=[0-9]+\.[0-9]+\.[0-9]+"
    rb"|transaction=(?:prepared|exchanged|verified|switched|complete|rolled_back|damaged))\b",
)
command = re.compile(rb"|".join(vm_commands if sys.argv[2] == "tester" else vm_commands + shared_commands))

def plist_command(value):
    # Binary length markers can look like letters immediately before a command.
    if isinstance(value, str):
        return command.search(value.encode("utf-8")) is not None
    if isinstance(value, dict):
        return any(plist_command(k) or plist_command(v) for k, v in value.items())
    if isinstance(value, list):
        return any(plist_command(item) for item in value)
    return False

def story_command(data):
    if command.search(data):
        return True
    if data.startswith(b"bplist00") and plist_command(plistlib.loads(data)):
        return True
    if b"\0" not in data:
        return False
    # Find printable ASCII runs in UTF-16 at either byte alignment. A NUL
    # code unit ends the run, so adjacent strings never become one word.
    # The shortest command pattern is five characters ("vm ab").
    for pattern, offset in ((rb"(?:[ -~]\x00){5,}", 0), (rb"(?:\x00[ -~]){5,}", 1)):
        for run in re.finditer(pattern, data):
            if command.search(run[0][offset::2]):
                return True
    return False

def staged_key(data):
    # Also catch a renamed STAGED.json with a different key id. json.loads
    # accepts the UTF-8 and UTF-16 forms without depending on field order.
    if not any(pub in data for pub in (b'"pub"', b'"\0p\0u\0b\0"')):
        return False
    try:
        value = json.loads(data)
    except (ValueError, RecursionError):
        return False
    return (isinstance(value, dict) and isinstance(value.get("keyId"), str)
            and isinstance(value.get("pub"), str) and re.fullmatch("[0-9a-fA-F]{64}", value["pub"]))

# Keep shared words (including binding, single, handover and the phone
# events) legal by themselves. Check fields in the same object, in either
# order, even when a result has been renamed or embedded in a plist.
cases = {"V9a": ("both",), "V9b": ("busy",), "V9d": ("off",), "V9e": ("partial",),
         "V9c": ("phone", "starter_killed_daemon_alive", "daemon_ended")}
groups = ({"heldMillis", "idleMillis"}, {"artifactID", "artifactMillis"}, {"endWork", "checkingWork"},
          {"checkingID", "checkingOwner"}, {"checkingOwner", "checkingImage"},
          {"shown", "stored", "chatEnds", "reconciled"}, {"endedBy", "endedDaemon"},
          {"orphanImage", "seenImage"}, {"restartIntent", "updateHandover"}, {"successor", "newImage"},
          {"starter", "newDaemon", "survived"}, {"interruption", "replacement", "endedBy"})

def v9_value(value):
    if isinstance(value, dict):
        if any(value.get("suite") == s and value.get("scenario") in names for s, names in cases.items()):
            return True
        if any(group.issubset(value) for group in groups):
            return True
        return any(v9_value(k) or v9_value(v) for k, v in value.items())
    if isinstance(value, list):
        return any(v9_value(item) for item in value)
    if isinstance(value, str):
        return any(mark in value for mark in marks if "v9" in mark.lower() or mark.endswith(".tgz")) or v9_string(value)
    return False

def v9_string(text):
    if "status\nchat\nquit\n" in text or r"status\nchat\nquit\n" in text:
        return True
    # A strings dump can contain just the two adjacent result fields.
    for fields in re.finditer(r'"(suite|scenario)"\s*:\s*"(\w+)"\s*,\s*"(suite|scenario)"\s*:\s*"(\w+)"', text):
        first, a, second, b = fields.groups()
        pair = {first: a, second: b}
        if pair.get("scenario") in cases.get(pair.get("suite"), ()):
            return True
    if "{" not in text:
        return False
    decoder = json.JSONDecoder()
    for start in re.finditer(r'\{\s*"', text):
        try:
            value, _ = decoder.raw_decode(text, start.start())
        except (ValueError, RecursionError):
            continue
        if v9_value(value):
            return True
    return False

def v9_evidence(data):
    # The host packages the private engine first. Read only the first tar
    # header, never unpack the resource or reject unrelated gzip payloads.
    if data.startswith(b"\x1f\x8b"):
        try:
            with gzip.GzipFile(fileobj=io.BytesIO(data)) as archive:
                if archive.read(512).split(b"\0", 1)[0] == b"b7-v9-engine":
                    return True
        except (OSError, EOFError, zlib.error):
            pass
    if data.startswith(b"bplist00") or data.lstrip().startswith((b"<?xml", b"<plist")):
        try:
            if v9_value(plistlib.loads(data)):
                return True
        except (ValueError, plistlib.InvalidFileException):
            pass
    # Avoid decoding whole executables. Keep NUL-delimited strings separate.
    for codec in ("utf-8", "utf-16le", "utf-16be"):
        if not any(token.encode(codec) in data for token in ('"suite"', 'status\nchat', r'status\nchat',
                   *(f'"{key}"' for group in groups for key in group))):
            continue
        for offset in range(1 if codec == "utf-8" else 2):
            if v9_string(data[offset:].decode(codec, "replace")):
                return True
    return False

for root, dirs, files in os.walk(sys.argv[1], onerror=fail):
    # A filename can expose a VM control even in an empty resource. It must
    # never satisfy a required positive control in a VM build.
    if sys.argv[2] in ("release", "tester"):
        for entry in dirs + files:
            if v9_string(entry):
                print("V9 evidence")
            for mark in marks:
                if mark in entry:
                    print(mark)
    for name in files:
        if name.lower().endswith(".lab"):
            print("packaged lab story")
        path = os.path.join(root, name)
        if not stat.S_ISREG(os.lstat(path).st_mode):
            continue
        with open(path, "rb") as f:
            data = f.read()
        if sys.argv[2] in ("release", "tester") and v9_evidence(data):
            print("V9 evidence")
        if name.lower() == "staged.json" or staged_key(data):
            print("staged CLI public key")
        if story_command(data):
            print("story command")
        for mark, encodings in marks.items():
            if any(value in data for value in encodings):
                print(mark)
PY

case $FLAVOR in
  release) want=(verifier);                                    refuse=(labtext labcode driver tester testpolicy vm) ;;
  lab)     want=(labtext labcode driver verifier testpolicy);  refuse=(tester vm) ;;
  tester)  want=(tester labcode driver verifier);              refuse=(labtext testpolicy vm) ;;
  vm)      want=(driver verifier vm);                          refuse=(labtext labcode tester testpolicy) ;;
  vm-b7)   want=(driver verifier vm testpolicy);               refuse=(labtext labcode tester) ;;
  *) echo "release, lab, tester or vm" >&2; exit 64 ;;
esac

bad=0; seen_n=0
# Hundreds of independent literal checks share the same small reports.
# Avoid a separate grep process per mark in the isolated scanner fixtures.
vm_report=$(<"$VM") || exit 1
symbol_report=
short_symbols=0
if [[ $(wc -c < "$SYMS") -lt 65536 ]]; then
  symbol_report=$(<"$SYMS") || exit 1
  short_symbols=1
fi
seen() {
  if [[ $1 == "$VM" ]]; then [[ $vm_report == *"$2"* ]]
  elif [[ $1 == "$SYMS" && $short_symbols == 1 ]]; then [[ $symbol_report == *"$2"* ]]
  else grep -q -F -e "$2" $1
  fi
}
group() {   # group <name> → "file mark" lines
  case $1 in
    labtext) for m in $LAB_TEXT; do echo "$TEXT $m"; done ;;
    labcode) for m in $LAB_CODE; do echo "$SYMS $m"; done ;;
    driver)  for m in $DRIVER_TEXT; do echo "$TEXT $m"; done; for m in $DRIVER_CODE; do echo "$SYMS $m"; done ;;
    tester)  for m in $TESTER_TEXT; do echo "$TEXT $m"; done ;;
    verifier) for m in $VERIFIER_TEXT; do echo "$TEXT $m"; done ;;
    testpolicy) for m in $TESTPOLICY_TEXT; do echo "$TEXT $m"; done ;;
    vm) for m in $VM_TEXT; do echo "$VM $m"; done
        if [[ $FLAVOR == release || $FLAVOR == tester ]]; then
          echo "$VM staged CLI public key"
          echo "$VM V9 evidence"
          echo "$VM story command"
          for m in $VM_CODE; do echo "$SYMS $m"; echo "$VM $m"; done
          for m in $VM_TEXT; do echo "$SYMS $m"; done
        fi
        if [[ $FLAVOR == release ]]; then
          echo "$VM packaged lab story"
          for m in $STORY_TEXT; do echo "$VM $m"; done
        fi ;;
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

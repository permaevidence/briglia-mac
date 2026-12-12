#!/bin/zsh
# The multi-day run of "Briglia Test.app" (the tester build) managing the separate test assistant in
# ~/.local/briglia-tester. Bree (~/.local/bin/briglia, its roots, its processes) is never touched: every command
# records Bree's 12 preference keys and Homebrew before and after, and the crash test compares Bree's process
# list (scripts/tester_tools.py) before and after and stops on any change.
#
#   scripts/tester.sh install-app <bundle>   copy the checked "Briglia Test.app" to ~/Applications (gates rebuild the build
#                                            folder; the running starter must not change under it during the days of B)
#   scripts/tester.sh install-cli <folder>   stop the assistant (its start.sh), keep its CLI as *.pre-host, put the CLI
#                                            from <folder> (briglia + briglia-cli_briglia.bundle) in, start it, check it
#   scripts/tester.sh restore-cli            stop it, put the *.pre-host CLI back, start it
#   scripts/tester.sh run <story> [name]     run the app with a story; pictures + lab.log in ~/.cache/briglia-mac-app/tester/runs
#   scripts/tester.sh status                 read-only: background item, starter, the hosted assistant, logs, Bree, disk
#   scripts/tester.sh crash                  kill -9 the hosted assistant (after checking it IS that), watch the restart
#   scripts/tester.sh kickstart              restart the starter only; the hosted assistant must keep running
#   scripts/tester.sh landing <since-epoch>  where the assistant's files have landed since then
#   scripts/tester.sh pathproof              day 0, right after the app first starts the assistant: its start environment
#                                            from the kernel (PATH, XDG roots, `command -v briglia`); on any failure: back
#   scripts/tester.sh back                   Off, unregister the background item, prove it, start.sh again
set -u
HERE=${0:A:h}
ROOT=$HOME/.local/briglia-tester
APP="$HOME/Applications/Briglia Test.app"
LABEL=com.permaevidence.briglia.mac.test.host
OUT=$HOME/.cache/briglia-mac-app/tester
EVIDENCE=$HOME/.cache/briglia-mac-app/evidence
TOOLS=(python3 -I $HERE/tester_tools.py)
mkdir -p $OUT/runs && chmod 700 $OUT
check() { python3 $EVIDENCE/bree_check.py "tester: $1" | tee -a $EVIDENCE/helper_evidence.log }
note() { echo "$(date '+%F %T') $*" | tee -a $OUT/tester.log }
launched() { python3 -c 'import json,sys; l=json.load(open(sys.argv[1])); p=l.get("process") or {}; print(p.get("pid","") if l.get("phase")=="running" else "")' $ROOT/support/host/launch.json 2>/dev/null }
tester_env() { source $ROOT/bin/env.sh; }

case ${1:-} in
install-app)
  SRC=${2:?the built bundle, e.g. ~/.cache/briglia-mac-app/build/tester/Briglia Test.app}
  codesign --verify --strict --deep "$SRC" || { echo "$SRC does not verify"; exit 1 }
  pgrep -f "$APP/Contents/MacOS/" >/dev/null && { echo "the installed copy is running: not replaced"; exit 1 }
  mkdir -p "$HOME/Applications"; rm -rf "$APP"; ditto "$SRC" "$APP"
  codesign --verify --strict --deep "$APP" && note "app installed: $APP ($(codesign -dv "$APP" 2>&1 | grep -E '^Identifier|TeamIdentifier' | tr '\n' ' '))"
  ;;
install-cli)
  SRC=${2:?folder with briglia and briglia-cli_briglia.bundle}
  [ -x $SRC/briglia ] && [ -d $SRC/briglia-cli_briglia.bundle ] || { echo "no briglia + bundle in $SRC"; exit 64 }
  check "before install-cli"
  $ROOT/bin/stop.sh || { note "stop.sh failed: nothing changed"; exit 1 }
  [ -e $ROOT/bin/briglia-tester.pre-host ] || mv $ROOT/bin/briglia-tester $ROOT/bin/briglia-tester.pre-host
  [ -e $ROOT/bin/briglia-cli_briglia.bundle.pre-host ] || mv $ROOT/bin/briglia-cli_briglia.bundle $ROOT/bin/briglia-cli_briglia.bundle.pre-host
  rm -rf $ROOT/bin/briglia-tester $ROOT/bin/briglia-cli_briglia.bundle
  cp $SRC/briglia $ROOT/bin/briglia-tester && cp -R $SRC/briglia-cli_briglia.bundle $ROOT/bin/ && chmod 755 $ROOT/bin/briglia-tester
  $ROOT/bin/start.sh || { note "start.sh failed with the new CLI"; exit 1 }
  tester_env
  note "installed: $(tester --version) ; discover: $(tester setup-api discover 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print("host_api", d.get("host_api"), "data_root", d.get("data_root"))')"
  check "after install-cli"
  ;;
restore-cli)
  check "before restore-cli"
  [ -e $ROOT/bin/briglia-tester.pre-host ] || { echo "no .pre-host CLI kept"; exit 1 }
  $ROOT/bin/stop.sh
  rm -rf $ROOT/bin/briglia-tester $ROOT/bin/briglia-cli_briglia.bundle
  mv $ROOT/bin/briglia-tester.pre-host $ROOT/bin/briglia-tester
  mv $ROOT/bin/briglia-cli_briglia.bundle.pre-host $ROOT/bin/briglia-cli_briglia.bundle
  $ROOT/bin/start.sh
  check "after restore-cli"
  ;;
run)
  SCRIPT=${2:?story}; NAME=${3:-${SCRIPT:t:r}-$(date +%m%d-%H%M)}
  [[ $NAME =~ '^[A-Za-z0-9][A-Za-z0-9._-]*$' ]] || { echo "a run name is letters, digits, '.', '-' and '_' only"; exit 64 }
  [ -L $ROOT/support/runs ] && { echo "support/runs is a link: not running"; exit 1 }
  for d in $OUT $OUT/runs; do [ -L $d ] && { echo "$d is a link: not running"; exit 1 }; done
  # The app reads the story and writes its results only inside the tester root (support/runs); this harness
  # copies them out to ~/.cache/briglia-mac-app/tester/runs and removes them there.
  [ -L $ROOT -o -L $ROOT/support ] && { echo "the tester root or its support folder is a link: not running"; exit 1 }
  mkdir -p $ROOT/support && chmod 700 $ROOT/support && mkdir -p -m 700 $ROOT/support/runs
  IN=$ROOT/support/runs/$NAME; R=$OUT/runs/$NAME
  # Nothing is removed through a link anywhere on the way (the folders themselves or an ancestor): both must
  # resolve to exactly what they are called.
  for d in $ROOT/support/runs $OUT/runs; do [ "${d:A}" = "$d" ] || { echo "$d is reached through a link: not running"; exit 1 }; done
  rm -rf $IN $R; mkdir -p -m 700 $IN; mkdir -p $R
  cp $SCRIPT $IN/story.lab
  check "before run $NAME"
  "$APP/Contents/MacOS/Briglia" --lab-script $IN/story.lab --lab-out $IN > $R/app.out 2>&1 &
  PID=$!
  for i in {1..900}; do kill -0 $PID 2>/dev/null || break; sleep 0.5; done
  kill -0 $PID 2>/dev/null && { note "the app did not end by itself: ending it"; kill $PID }
  cp -R $IN/. $R/ && rm -rf $IN
  check "after run $NAME"
  cat $R/lab.log 2>/dev/null
  grep -q -e TIMEOUT -e BAD -e 'NO ' -e REFUSED $R/lab.log 2>/dev/null && exit 1
  grep -q END $R/lab.log 2>/dev/null || exit 1
  ;;
status)
  check "status"
  echo "background item: $("$APP/Contents/MacOS/Briglia" --lab-status 2>&1)"
  launchctl print gui/$(id -u)/$LABEL 2>/dev/null | grep -E "^\s+(state|pid|last exit code) =" | head -3 || echo "launchd: no such service"
  P=$(launched); echo "hosted assistant: ${P:-none}"
  [ -n "$P" ] && ps -o pid=,lstart=,etime=,args= -p $P
  echo "starter log: $(grep -c 'launched pid' $ROOT/support/host/logs/starter.log 2>/dev/null) launches, $(grep -c 'sweep of launch' $ROOT/support/host/logs/starter.log 2>/dev/null) sweeps; last lines:"
  tail -5 $ROOT/support/host/logs/starter.log 2>/dev/null
  echo "assistant log lines with error: $(grep -ci error $ROOT/support/host/logs/briglia.log 2>/dev/null)"
  ${TOOLS[@]} bree-snap $OUT/bree_status.json
  df -h / | tail -1 | awk '{print "free:", $4}'
  ;;
crash)
  P=$(launched)
  [ -n "$P" ] || { echo "no running launch to end"; exit 1 }
  ${TOOLS[@]} target $P || exit 1
  T=$(date +%s); ${TOOLS[@]} bree-snap $OUT/bree_before_$T.json || { echo "Bree's daemon not found: stopping"; exit 1 }
  check "before crash $T"
  # Checked again right before the signal: the snapshot and the preference check above take time.
  ${TOOLS[@]} target $P || { note "the target changed before the signal: nothing sent"; exit 1 }
  note "crash test: kill -9 $P ($(ps -o args= -p $P | cut -c1-80))"
  kill -9 $P
  for i in {1..120}; do N=$(launched); [ -n "$N" ] && [ "$N" != "$P" ] && break; sleep 1; done
  note "after the crash: the starter's launch is ${N:-not running yet}; $(grep 'sweep of launch' $ROOT/support/host/logs/starter.log | tail -1)"
  ${TOOLS[@]} bree-snap $OUT/bree_after_$T.json
  if ! ${TOOLS[@]} bree-compare $OUT/bree_before_$T.json $OUT/bree_after_$T.json; then note "STOP: Bree's process list changed"; exit 2; fi
  check "after crash $T"
  ;;
kickstart)
  P=$(launched); check "before kickstart"
  T=$(date +%s); ${TOOLS[@]} bree-snap $OUT/bree_before_$T.json
  launchctl kickstart -k gui/$(id -u)/$LABEL
  sleep 15
  N=$(launched); note "starter restarted; the hosted assistant before ${P:-none}, after ${N:-none} ($([ "$P" = "$N" ] && echo 'kept running' || echo 'CHANGED'))"
  ${TOOLS[@]} bree-snap $OUT/bree_after_$T.json
  if ! ${TOOLS[@]} bree-compare $OUT/bree_before_$T.json $OUT/bree_after_$T.json; then note "STOP: Bree's process list changed"; exit 2; fi
  check "after kickstart"
  ;;
landing)
  SINCE=${2:?epoch}
  P=$(launched); [ -n "$P" ] && echo "hosted version: $(ps eww -o command= -p $P | tr ' ' '\n' | grep -c '^BRIGLIA_TEST_LANDING_ROOT=') landing variable(s) in its environment"
  newer() { python3 -c 'import os,sys
for d,_,fs in os.walk(sys.argv[1]):
    for f in fs:
        p=os.path.join(d,f)
        try:
            if os.lstat(p).st_mtime >= float(sys.argv[2]): print(p)
        except OSError: pass' "$1" "$SINCE" | head -20 }
  echo "in the tester's landing folder since then:"; newer $ROOT/landing
  echo "in ~/Documents/Briglia since then (names only; Bree writes there too):"; newer $HOME/Documents/Briglia
  ;;
pathproof)
  check "before pathproof"
  P=""; for i in {1..60}; do P=$(launched); [ -n "$P" ] && break; sleep 1; done
  [ -n "$P" ] || { note "pathproof: the app's starter has no running launch after 60 s: going back"; "$0" back; exit 2 }
  T=$(date +%s)
  ${TOOLS[@]} path-proof $P > $OUT/path_proof_$T.txt 2>&1; rc=$?
  cat $OUT/path_proof_$T.txt | tee -a $OUT/tester.log
  check "after pathproof"
  if [ $rc != 0 ]; then note "STOP: the path proof failed (evidence $OUT/path_proof_$T.txt): Off and back to start.sh"; "$0" back; exit 2; fi
  note "path proof passed for pid $P (evidence $OUT/path_proof_$T.txt)"
  ;;
back)
  check "before back"
  "$0" run ${HERE:h}/App/Lab/07_off.lab back-off || note "the Off story did not end cleanly: look at its lab.log before going on"
  "$APP/Contents/MacOS/Briglia" --lab-unregister
  sleep 2
  echo "background item: $("$APP/Contents/MacOS/Briglia" --lab-status)"
  launchctl print gui/$(id -u)/$LABEL >/dev/null 2>&1 && { echo "LEFT BEHIND: launchd still knows $LABEL"; exit 1 }
  pgrep -fl "Briglia Test.app" && { echo "LEFT BEHIND: a Briglia Test process runs"; exit 1 }
  [ -n "$(launched)" ] && { echo "LEFT BEHIND: the starter's launch still runs"; exit 1 }
  $ROOT/bin/start.sh
  note "back on its own start.sh: $(cat $ROOT/data/briglia-tester.pid 2>/dev/null)"
  rm -rf "$APP" && note "app copy removed: $APP"
  check "after back"
  ;;
*) sed -n 2,23p $0; exit 64 ;;
esac

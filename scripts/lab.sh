#!/bin/zsh
# The lab: "Briglia Lab.app" against a stand-in (or a privately named real)
# CLI, in its own roots under ~/.cache/briglia-mac-app/lab. Nothing of the
# real install is read or written; the real Briglia's preference keys and
# Homebrew are recorded before and after every run.
#
#   scripts/lab.sh setup [standin|<path to a built CLI>]   make the lab root and put the CLI in it
#   scripts/lab.sh temper '{"telegram_bot":"@b"}'            change the stand-in's temper (merged)
#   scripts/lab.sh run <script-file> [name]                  run the lab app with a script; pictures + lab.log
#   scripts/lab.sh probe full|partial|none                     what the access probe reports (staged; the lab never looks itself)
#   scripts/lab.sh outside start|stop                        a stand-in "Briglia in Terminal" in the lab roots
#   scripts/lab.sh state                                     the starter's records and the intent
#   scripts/lab.sh teardown                                  unregister the lab starter, end everything, remove the root
set -u
HERE=${0:A:h}
REPO=${HERE:h}
LAB=$HOME/.cache/briglia-mac-app/lab
ROOT=$LAB/root
APP="$HOME/.cache/briglia-mac-app/build/lab/Briglia Lab.app"
BIN=$REPO/App/.build-lab/release
EVIDENCE=$HOME/.cache/briglia-mac-app/evidence
LABEL=com.permaevidence.briglia.mac.lab.host
check() { python3 $EVIDENCE/bree_check.py "$1" | tee -a $EVIDENCE/helper_evidence.log }

case ${1:-} in
setup)
  mkdir -p $ROOT/bin $ROOT/config $ROOT/data/briglia $ROOT/support
  chmod 700 $LAB $ROOT $ROOT/bin $ROOT/config $ROOT/data $ROOT/data/briglia $ROOT/support
  SRC=${2:-standin}
  if [ $SRC = standin ]; then
    swift build -c release -j 2 --package-path $REPO/App --scratch-path $REPO/App/.build-lab -Xswiftc -DLAB --product FakeBriglia >/dev/null
    SRC=$BIN/FakeBriglia
  fi
  cp -f $SRC $ROOT/bin/briglia-maclab && chmod 700 $ROOT/bin/briglia-maclab
  # A real CLI needs its resource bundle beside it.
  for b in ${SRC:h}/*.bundle(N) ${SRC:h}/*.resources(N); do rm -rf $ROOT/bin/${b:t}; cp -R $b $ROOT/bin/; done
  [ -f $ROOT/data/briglia/fake.json ] || echo '{}' > $ROOT/data/briglia/fake.json
  echo "lab root: $ROOT ($($ROOT/bin/briglia-maclab --version))"
  ;;
temper)
  python3 - "$ROOT/data/briglia/fake.json" "$2" <<'PY'
import json, sys
path, change = sys.argv[1], json.loads(sys.argv[2])
try: t = json.load(open(path))
except Exception: t = {}
for k, v in change.items():
    if v is None: t.pop(k, None)
    else: t[k] = v
json.dump(t, open(path, 'w'), sort_keys=True)
print(json.dumps(t, sort_keys=True))
PY
  ;;
run)
  SCRIPT=${2:?script file}; NAME=${3:-${SCRIPT:t:r}}
  OUT=$LAB/runs/$NAME; rm -rf $OUT; mkdir -p $OUT
  check "before lab run $NAME"
  "$APP/Contents/MacOS/Briglia" --lab-script $SCRIPT --lab-out $OUT > $OUT/app.out 2>&1 &
  PID=$!
  for i in {1..600}; do kill -0 $PID 2>/dev/null || break; sleep 0.5; done
  kill -0 $PID 2>/dev/null && { echo "the lab app did not end; ending it"; kill $PID }
  check "after lab run $NAME"
  cat $OUT/lab.log 2>/dev/null
  # A story that waited in vain, pressed nothing it named, or was refused an action or an opening has failed.
  grep -q -e TIMEOUT -e BAD -e 'NO ' -e REFUSED $OUT/lab.log 2>/dev/null && exit 1
  grep -q END $OUT/lab.log 2>/dev/null || exit 1
  ;;
probe)
  # What the lab starter's access probe reports. The lab never looks at the protected places
  # itself: there is no mode for that.
  case ${2:-} in
  full)    echo '{"database": 0}' > $ROOT/probe.json ;;
  partial) echo '{"database": 1, "Mail": 0, "Safari": 1}' > $ROOT/probe.json ;;
  none)    rm -f $ROOT/probe.json ;;
  *) echo "lab.sh probe: unknown mode '${2:-}'. The modes are full, partial and none; nothing was changed." >&2; exit 64 ;;
  esac
  ;;
outside)
  case ${2:-} in
  start) XDG_DATA_HOME=$ROOT/data XDG_CONFIG_HOME=$ROOT/config PATH=/opt/lab/tools:/usr/bin:/bin HOME=$HOME \
           env -u BRIGLIA_HOST -u BRIGLIA_HOST_NONCE $ROOT/bin/briglia-maclab chat > $LAB/outside.log 2>&1 &
         echo $! > $LAB/outside.pid; echo "outside owner pid $(cat $LAB/outside.pid)" ;;
  stop)  [ -f $LAB/outside.pid ] && kill $(cat $LAB/outside.pid) 2>/dev/null; rm -f $LAB/outside.pid ;;
  esac
  ;;
state)
  for f in $ROOT/support/host/{adoption,launch,pending,tool-folders}.json $ROOT/data/briglia/host/{intent,exit}.json $ROOT/support/onboarding.json; do
    [ -f $f ] && { echo "== ${f#$ROOT/}"; cat $f; echo }
  done
  launchctl print gui/$(id -u)/$LABEL 2>/dev/null | grep -E "state =|pid =|program =" | head -4
  pgrep -fl briglia-maclab
  ;;
teardown)
  check "before lab teardown"
  [ -x "$APP/Contents/MacOS/Briglia" ] && "$APP/Contents/MacOS/Briglia" --lab-unregister
  launchctl bootout gui/$(id -u)/$LABEL 2>/dev/null
  pkill -f "$ROOT/bin/briglia-maclab" 2>/dev/null
  pkill -f "Briglia Lab.app/Contents/MacOS" 2>/dev/null
  [ -f $LAB/outside.pid ] && kill $(cat $LAB/outside.pid) 2>/dev/null
  sleep 1
  rm -rf $ROOT $LAB/outside.pid $LAB/outside.log
  # The lab app's own preference domain (window positions): the lab leaves none of its own traces.
  defaults delete com.permaevidence.briglia.mac.lab 2>/dev/null
  check "after lab teardown"
  # Nothing named Briglia Lab may be left with the system.
  echo "background item: $([ -x "$APP/Contents/MacOS/Briglia" ] && "$APP/Contents/MacOS/Briglia" --lab-status)"
  if launchctl print gui/$(id -u)/$LABEL >/dev/null 2>&1; then echo "LEFT BEHIND: launchd still knows $LABEL"; exit 1; fi
  if pgrep -fl "Briglia Lab.app|briglia-maclab" >/dev/null; then echo "LEFT BEHIND: a lab process still runs"; pgrep -fl "Briglia Lab.app|briglia-maclab"; exit 1; fi
  echo "teardown clean: launchd does not know $LABEL, no lab process runs"
  ;;
*) sed -n 2,15p $0; exit 64 ;;
esac

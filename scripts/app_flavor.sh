# Sourced by assembly and signing so both address the same bundle.
case $FLAVOR in
  lab)     NAME="Briglia Lab";  BUNDLE_ID=com.permaevidence.briglia.mac.lab;  FLAGS=(-Xswiftc -DLAB -Xswiftc -DTEST_RELEASE_POLICY) ;;
  release) NAME="Briglia";      BUNDLE_ID=com.permaevidence.briglia.mac;      FLAGS=() ;;
  tester)  NAME="Briglia Test"; BUNDLE_ID=com.permaevidence.briglia.mac.test; FLAGS=(-Xswiftc -DLAB -Xswiftc -DTESTER) ;;
  vm)      NAME="Briglia";      BUNDLE_ID=com.permaevidence.briglia.mac;      FLAGS=(-Xswiftc -DDRIVER) ;;
  *) echo "lab, release, tester or vm" >&2; exit 64 ;;
esac
LABEL=$BUNDLE_ID.host

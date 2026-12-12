#!/bin/zsh
# The flavour tests compiled as the tester build (-DLAB -DTESTER): what "Briglia Test" can reach.
# Heavy (a second debug build): run it through the shared build slot.
set -u
cd ${0:A:h:h}/App
swift test -j 2 -Xswiftc -DLAB -Xswiftc -DTESTER --scratch-path .build-tester-tests --filter FlavorTests

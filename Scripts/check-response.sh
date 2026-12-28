#!/bin/bash
# Run after Scripts/package.sh app-checks, in a quiet slot. Scheduling delays count towards the
# 50 ms window response budget here, never in the functional workspace checks.
set -euo pipefail
cd "$(dirname "$0")/.."
home=$(mktemp -d)
trap 'rm -r "$home"' EXIT
export FLOWSTATE_HOME="$home" FLOWSTATE_BACKGROUND=1 SILVERGRAIN_HOME="$home" SILVERGRAIN_BACKGROUND=1
# In one process, with nothing beside it.
.build/AppChecks piece workspace .build/flowstate.app | awk '
    /^FAIL / { print; failed = 1 }
    /^Response (Replace|Paste|Stop) / {
        print
        seen[$2]++
        if ($3 >= 50) {
            print "FAIL " $2 " missed the 50 ms window response budget"
            failed = 1
        }
    }
    END {
        if (seen["Replace"] != 1 || seen["Paste"] != 1 || seen["Stop"] != 1) {
            print "FAIL missing or repeated response measurement"
            failed = 1
        }
        exit failed
    }'

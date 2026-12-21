#!/bin/sh
# desk test of vendor/aawireless.c (Linux, gcc): docker run --rm -v "$PWD":/src:ro gcc:13 sh /src/vendor/test/run.sh
set -eu
D=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d)
gcc -O1 -Wall -Wextra -Wno-unused-function -Wno-unused-parameter -DCPAAC_RUNDIR="\"$W/run\"" -o "$W/t" "$D/aawireless_test.c" -ldl -lpthread
"$W/t" 2>/dev/null

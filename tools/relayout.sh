#!/bin/sh
# Cluster the objects used by a Linux REPL when a pseudo-terminal is available.
set -eu
world=$1
profile=${world%.mir}.profile
if command -v script > /dev/null; then
    MISER_PROFILE_IMAGE="$profile" sh tools/measure-rss.sh \
        --warmup tools/warm-repl.lisp build/miser-profile-vm "$world" > /dev/null
    ./build/miser-vm --relayout "$profile" "$world" "$world"
fi

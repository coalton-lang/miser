#!/bin/sh
# measure-rss.sh [--warmup FILE] PROGRAM [ARGS...]
#
# Start PROGRAM with standard input held open, wait for it to settle,
# and print its resident set size in kB. On Linux this is Rss from
# /proc/PID/smaps_rollup (docs/design.md section 11); elsewhere it is
# what ps reports. --warmup loads FILE in a Linux pseudo-terminal REPL.
# MISER_RSS_REPORT names a prefix for the output and /proc snapshots.
# MISER_PRELOAD is cleared, so that the REPL loads only what it is given.

set -eu
unset MISER_PRELOAD

warmup=
if [ "${1-}" = "--warmup" ]; then
    warmup=${2-}
    if [ ! -r "$warmup" ]; then
        echo "measure-rss: cannot read warm-up file: $warmup" >&2
        exit 1
    fi
    shift 2
    if [ "$(uname -s)" != Linux ]; then
        echo "measure-rss: --warmup requires a Linux pseudo-terminal" >&2
        exit 1
    fi
fi
description=$*
temporary=$(mktemp -d "${TMPDIR:-/tmp}/miser-rss.XXXXXX")
fifo=$temporary/input
output=$temporary/output
monitor=
pid=
cleanup() {
    exec 3>&-
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then kill "$pid"; fi
    if [ -n "$monitor" ] && [ "$monitor" != "$pid" ] &&
       kill -0 "$monitor" 2>/dev/null; then kill "$monitor"; fi
    rm -f "$fifo" "$output"
    rmdir "$temporary"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkfifo "$fifo"

# The PID of a child of the process $1: from its list of children, where the
# kernel keeps one, or else from the parent field of each process's stat.
child_of() {
    children=
    if [ -r "/proc/$1/task/$1/children" ]; then
        children=$(cat "/proc/$1/task/$1/children")
    fi
    if [ -z "$children" ]; then
        for stat in /proc/[0-9]*/stat; do
            # The parent follows the state, after the command's name, which
            # is in parentheses and may hold spaces.
            parent=$(sed 's/.*) [^ ]* \([0-9]*\) .*/\1/' "$stat" 2>/dev/null) || continue
            if [ "$parent" = "$1" ]; then
                children=${stat#/proc/}
                children=${children%/stat}
                break
            fi
        done
    fi
    echo "${children%% *}"
}

if [ -n "$warmup" ]; then
    command=exec
    for argument do
        escaped=$(printf '%s' "$argument" | sed "s/'/'\\\\''/g")
        command="$command '$escaped'"
    done
    script -q -e -c "$command" /dev/null < "$fifo" > "$output" 2>&1 &
else
    "$@" < "$fifo" > "$output" 2>&1 &
fi
monitor=$!
pid=$monitor
exec 3> "$fifo"
if [ -n "$warmup" ]; then
    escaped=$(printf '%s' "$warmup" | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf '(load "%s")\n:abort\n(progn (fresh-line) (write-line "MISER-RSS-READY"))\n' "$escaped" >&3
    count=0
    until tr -d '\r' < "$output" | grep -q '^"MISER-RSS-READY"$'; do
        if ! kill -0 "$monitor" 2>/dev/null || [ "$count" -ge 100 ]; then
            cat "$output" >&2
            echo "measure-rss: REPL did not become ready" >&2
            exit 1
        fi
        count=$((count + 1))
        sleep 0.1
    done
    # Input typed ahead is echoed before the prompt, so the marker may
    # follow a prompt on its line.
    if ! tr -d '\r' < "$output" | grep -q 'MISER-WARMUP-COMPLETE$'; then
        cat "$output" >&2
        echo "measure-rss: warm-up did not complete" >&2
        exit 1
    fi
    pid=$(child_of "$monitor")
    if [ -z "$pid" ]; then
        echo "measure-rss: cannot find the REPL, the child of script, process $monitor" >&2
        exit 1
    fi
fi
sleep 1
if ! kill -0 "$monitor" 2>/dev/null; then
    cat "$output" >&2
    echo "measure-rss: program exited before the measurement" >&2
    exit 1
fi

if [ -r "/proc/$pid/smaps_rollup" ]; then
    rss=$(awk '/^Rss:/ { print $2 }' "/proc/$pid/smaps_rollup")
    if [ -n "${MISER_RSS_REPORT-}" ]; then
        cat "/proc/$pid/smaps_rollup" > "$MISER_RSS_REPORT.rollup"
        cat "/proc/$pid/smaps" > "$MISER_RSS_REPORT.smaps"
        cat "/proc/$pid/status" > "$MISER_RSS_REPORT.status"
    fi
else
    rss=$(ps -o rss= -p "$pid" | tr -d ' ')
fi
test -n "$rss"

if [ -n "$warmup" ]; then printf '\004' >&3; fi
exec 3>&-
if ! wait "$monitor"; then
    cat "$output" >&2
    echo "measure-rss: program failed" >&2
    exit 1
fi
pid=
monitor=
if [ -n "${MISER_RSS_REPORT-}" ]; then cat "$output" > "$MISER_RSS_REPORT.output"; fi
echo "$rss kB  $description"

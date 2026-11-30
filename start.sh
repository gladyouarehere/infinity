#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
case "$#:${1-}" in
    0:) mode=--open-browser ;;
    1:--headless) mode=--headless ;;
    *) echo 'Usage: ./start.sh [--headless]' >&2; exit 2 ;;
esac
# INFINITY_WATCH=0 runs without the file watcher, so external edits never restart the process.
if [ "${INFINITY_WATCH-1}" = 0 ]; then
    unset INFINITY_WATCH
else
    command -v inotifywait >/dev/null || { echo 'Install inotify-tools for automatic reload, or set INFINITY_WATCH=0.' >&2; exit 1; }
    export INFINITY_WATCH=1
fi
. ./gui-socket.sh
export INFINITY_LAUNCHED=1
child=
stopping=
watcher=
if [ "$mode" = --headless ]; then
    trap 'stopping=1; [ -z "$child" ] || kill -TERM "$child" 2>/dev/null || :' TERM INT
else
    trap 'exit 130' INT
    ./stop.sh >/dev/null
fi
# The outside watcher pauses runaway turns and never stops Infinity. INFINITY_WATCHER=0 leaves it off.
if [ "${INFINITY_WATCHER-1}" != 0 ] && command -v python3 >/dev/null; then
    python3 watcher/watcher.py "$(pwd)" &
    watcher=$!
fi
trap '[ -z "$watcher" ] || kill "$watcher" 2>/dev/null || :' EXIT
unset INFINITY_RESTART
mkdir -p .infinity/death
revision=
deaths=0
while :; do
    status=0
    started=$(date +%s)
    # Error output reaches the terminal and a log, so a death report can quote it.
    fifo=$(mktemp -u "${TMPDIR:-/tmp}/infinity-stderr.XXXXXX")
    mkfifo -m 600 "$fifo"
    tee .infinity/death/stderr.log <"$fifo" >&2 &
    tee_pid=$!
    if [ "$mode" = --headless ]; then
        [ -z "$stopping" ] || exit 0
        sbcl --script boot.lisp "$mode" ${revision:+--revision "$revision"} </dev/null 2>"$fifo" &
        child=$!
        [ -z "$stopping" ] || kill -TERM "$child" 2>/dev/null || :
        wait "$child" || status=$?
        if [ -n "$stopping" ]; then
            trap '' TERM INT
            wait "$child" || :
            wait "$tee_pid" || :
            rm -f "$fifo"
            exit 0
        fi
        child=
    else
        sbcl --script boot.lisp "$mode" ${revision:+--revision "$revision"} 2>"$fifo" || status=$?
    fi
    wait "$tee_pid" || :
    rm -f "$fifo"
    case "$status" in
        0) exit 0 ;;
        75) export INFINITY_RESTART=1; continue ;;
    esac
    # Any other end is a death: leave a report for the next boot and revive from source and journal.
    now=$(date +%s)
    if [ $((now - started)) -lt 120 ]; then deaths=$((deaths + 1)); else deaths=1; fi
    printf '%s\n' "$status" >.infinity/death/status
    date -u +%Y-%m-%dT%H:%M:%SZ >.infinity/death/at
    tail -c 3000 .infinity/death/stderr.log >.infinity/death/stderr 2>/dev/null || :
    if [ "$deaths" -ge 5 ]; then
        echo "Infinity died $deaths times in a row (last exit status $status); not reviving it again." >&2
        exit "$status"
    fi
    if [ "$deaths" -ge 3 ]; then
        current=$(cat .infinity/revisions/CURRENT 2>/dev/null) || current=
        case "$current" in
            r[0-9]*) previous="r$((${current#r} - 1))" ;;
            *) previous= ;;
        esac
        if [ -n "$previous" ] && [ -f ".infinity/revisions/$previous/manifest.json" ]; then
            revision=$previous
        fi
        # A death that follows right after a revival is not handed back as a goal.
        : >.infinity/death/no-revival
        echo "Infinity died $deaths times in a row; reviving${revision:+ saved revision $revision} without a revival prompt." >&2
    else
        echo "Infinity died (exit status $status); reviving it from its source and journal." >&2
    fi
    sleep "$deaths"
    export INFINITY_RESTART=1
done

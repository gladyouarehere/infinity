#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
command -v inotifywait >/dev/null || { echo 'Install inotify-tools for automatic reload.' >&2; exit 1; }
./stop.sh >/dev/null
export INFINITY_WATCH=1
unset INFINITY_RESTART
while :; do
    sbcl --script boot.lisp --open-browser && exit 0
    status=$?
    [ "$status" -eq 75 ] || exit "$status"
    export INFINITY_RESTART=1
done

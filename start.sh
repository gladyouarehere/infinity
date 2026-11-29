#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
case "$#:${1-}" in
    0:) mode=--open-browser ;;
    1:--headless) mode=--headless ;;
    *) echo 'Usage: ./start.sh [--headless]' >&2; exit 2 ;;
esac
command -v inotifywait >/dev/null || { echo 'Install inotify-tools for automatic reload.' >&2; exit 1; }
. ./gui-socket.sh
if [ "$mode" = --headless ]; then
    child=
    stopping=
    trap 'stopping=1; [ -z "$child" ] || kill -TERM "$child" 2>/dev/null || :' TERM
else
    ./stop.sh >/dev/null
fi
export INFINITY_WATCH=1
unset INFINITY_RESTART
while :; do
    status=0
    if [ "$mode" = --headless ]; then
        [ -z "$stopping" ] || exit 0
        sbcl --script boot.lisp "$mode" </dev/null &
        child=$!
        [ -z "$stopping" ] || kill -TERM "$child" 2>/dev/null || :
        wait "$child" || status=$?
        if [ -n "$stopping" ]; then
            trap '' TERM
            wait "$child" || :
            exit 0
        fi
        child=
    else
        sbcl --script boot.lisp "$mode" || status=$?
    fi
    [ "$status" -eq 75 ] || exit "$status"
    export INFINITY_RESTART=1
done

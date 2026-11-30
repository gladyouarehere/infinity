#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
pidfile=.infinity/start.pid
pid=$(cat "$pidfile" 2>/dev/null) || pid=
case "$pid" in
    ''|0*|*[!0-9]*) echo 'No launched Infinity instance is running.'; exit 0 ;;
esac

root=$(pwd -P)
is_infinity() {
    [ "$(readlink -f "/proc/$pid/cwd" 2>/dev/null)" = "$root" ] || return 1
    case "$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline")" in
        'sbcl --script boot.lisp --open-browser '|'sbcl --script boot.lisp --headless '|\
        'sbcl --script boot.lisp --open-browser --revision r'[0-9]*' '|\
        'sbcl --script boot.lisp --headless --revision r'[0-9]*' ') return 0 ;;
        *) return 1 ;;
    esac
}
if ! is_infinity; then
    echo 'No launched Infinity instance is running.'
    exit 0
fi
if ! kill -TERM "$pid" 2>/dev/null && is_infinity; then
    echo "Could not stop Infinity ($pid)." >&2
    exit 1
fi
attempts=0
while is_infinity; do
    if [ "$attempts" -ge 50 ]; then
        echo "Infinity ($pid) did not stop." >&2
        exit 1
    fi
    attempts=$((attempts + 1))
    sleep 0.1
done
echo 'Infinity stopped.'

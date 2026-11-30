#!/bin/sh
# Start the evolution lab and open its dashboard. Arguments go to `lab/lab.py run`
# (./lab.sh --help lists them); LAB_PORT changes the dashboard port. Ctrl-C stops the lab.
set -eu
cd -- "$(dirname -- "$0")"
port=${LAB_PORT:-8199}
url="http://127.0.0.1:$port/"
if command -v xdg-open >/dev/null && [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    (for _ in $(seq 60); do
        curl -fs -o /dev/null "$url" && exec xdg-open "$url" >/dev/null 2>&1
        sleep 1
    done) &
fi
exec python3 lab/lab.py run --port "$port" "$@"

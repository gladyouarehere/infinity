#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
. ./gui-socket.sh
if [ -z "${INFINITY_UI_DIR:-}" ] && [ -f "${HOME:-}/Projects/infinity-ui/infinity-ui.asd" ]; then
    export INFINITY_UI_DIR="$HOME/Projects/infinity-ui"
fi
if [ -n "$INFINITY_GUI_SOCKET" ]; then
    set -- --debug-socket "$INFINITY_GUI_SOCKET" "$@"
fi
exec sbcl --script desktop.lisp "$@"

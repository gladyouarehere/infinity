#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
if [ -z "${INFINITY_UI_DIR:-}" ] && [ -f "${HOME:-}/Projects/infinity-ui/infinity-ui.asd" ]; then
    export INFINITY_UI_DIR="$HOME/Projects/infinity-ui"
fi
exec sbcl --script desktop.lisp "$@"

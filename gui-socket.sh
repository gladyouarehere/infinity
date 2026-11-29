# Both launchers use the same private, per-user socket. An empty override opts out.
if [ "${INFINITY_GUI_SOCKET+x}" != x ]; then
    runtime=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ ! -d "$runtime" ]; then
        runtime=/tmp/infinity-$(id -u)
        [ -d "$runtime" ] || mkdir -m 700 -- "$runtime" || [ -d "$runtime" ]
    fi
    INFINITY_GUI_SOCKET=$runtime/infinity-desktop.sock
fi
export INFINITY_GUI_SOCKET

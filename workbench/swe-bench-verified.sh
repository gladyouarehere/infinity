#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: workbench/swe-bench-verified.sh [BASELINE CANDIDATE [OUTPUT_DIR]]
       workbench/swe-bench-verified.sh --setup-only

Prepare Docker and Python, then run the fixed 20 SWE-bench Verified issues
on both revisions. Defaults to HEAD^1 and HEAD. Results and the reusable
Python environment live under .evaluations/swe-bench/ by default.
--setup-only checks dependencies and Docker without making paid model calls.
HELP
}

setup_only=false
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --setup-only) [[ $# == 1 ]] || { usage >&2; exit 2; }; setup_only=true ;;
    *) case $# in 0|2|3) ;; *) usage >&2; exit 2 ;; esac ;;
esac

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
state="$repo/.evaluations/swe-bench"
if ! "$setup_only"; then
    baseline=$(git -C "$repo" rev-parse --verify --end-of-options "${1:-HEAD^1}^{commit}")
    candidate=$(git -C "$repo" rev-parse --verify --end-of-options "${2:-HEAD}^{commit}")
    if [[ $baseline == "$candidate" ]]; then
        echo 'Choose two distinct commits.' >&2
        exit 2
    fi
    output=${3:-"$state/$baseline-$candidate"}
fi

admin=()
if (( EUID != 0 )); then admin=(sudo); fi

packages=()
if command -v pacman >/dev/null; then
    installer=(pacman -S --needed)
    docker_package=docker
elif command -v apt-get >/dev/null; then
    installer=(apt-get install)
    docker_package=docker.io
else
    installer=()
    docker_package=docker
fi
for program in docker sbcl curl python3; do
    if ! command -v "$program" >/dev/null; then
        case "$program" in
            docker) packages+=("$docker_package");;
            python3) if [[ $docker_package == docker.io ]]; then packages+=(python3); else packages+=(python); fi ;;
            *) packages+=("$program");;
        esac
    fi
done
if [[ $docker_package == docker.io ]] && ! python3 -c 'import venv, ensurepip' 2>/dev/null; then
    packages+=(python3-venv)
fi
if (( ${#packages[@]} )); then
    if (( ! ${#installer[@]} )); then
        echo "Install the missing prerequisites: ${packages[*]}" >&2
        exit 1
    fi
    "${admin[@]}" "${installer[@]}" "${packages[@]}"
fi

if ! docker info >/dev/null 2>&1; then
    if [[ -z ${DOCKER_HOST:-} && $(docker context show) == default && -d /run/systemd/system ]] &&
       ! systemctl is-active --quiet docker.service; then
        "${admin[@]}" systemctl start docker.service
    fi
    if ! docker info >/dev/null; then
        echo 'Docker must be accessible to your login. See evaluation/PUBLIC.md for socket access.' >&2
        exit 1
    fi
fi

venv="$state/venv"
mkdir -p -- "$state"
if [[ ! -x "$venv/bin/python" ]]; then
    echo 'Creating Python environment...'
    python3 -m venv "$venv"
fi
if ! "$venv/bin/python" -c 'import importlib.metadata, swebench.harness.run_evaluation, datasets, docker; assert importlib.metadata.version("swebench") == "3.0.15"' >/dev/null 2>&1; then
    echo 'Installing SWE-bench dependencies...'
    "$venv/bin/python" -m pip install -q --disable-pip-version-check 'swebench==3.0.15' datasets
fi
"$venv/bin/python" -c 'import docker; docker.from_env().ping()' >/dev/null
if "$setup_only"; then
    echo 'SWE-bench dependencies and Docker are ready.'
    exit 0
fi

# Use Infinity's credential loader so repository .env and environment agree.
(cd "$repo/evaluation" && "$venv/bin/python" -c 'from compare import key; key()')
exec "$venv/bin/python" "$repo/evaluation/run.py" "$output" --swe-bench "$baseline" "$candidate"

#!/usr/bin/env bash
set -euo pipefail

# Resolve symlinks to locate the enclosing Graticule.app/Contents directory.
SOURCE="${BASH_SOURCE[0]}"
while [[ -L "$SOURCE" ]]; do
    DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
    TARGET="$(readlink "$SOURCE")"
    if [[ "$TARGET" == /* ]]; then
        SOURCE="$TARGET"
    else
        SOURCE="$DIR/$TARGET"
    fi
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
APP_CONTENTS="$(cd -P "$SCRIPT_DIR/../.." && pwd)"
INFO_PLIST="$APP_CONTENTS/Info.plist"

read_plist_key() {
    local key="$1"
    if [[ -f "$INFO_PLIST" ]]; then
        /usr/libexec/PlistBuddy -c "Print :$key" "$INFO_PLIST" 2>/dev/null || true
    fi
}

read_defaults_key() {
    local key="$1"
    /usr/bin/defaults read io.graticule.app "$key" 2>/dev/null || true
}

# 1. Locate backend root directory.
BACKEND_ROOT=""
if [[ -n "${GRATICULE_ROOT:-}" && -f "$GRATICULE_ROOT/graticule/web/server.py" ]]; then
    BACKEND_ROOT="$GRATICULE_ROOT"
else
    PLIST_ROOT="$(read_plist_key GraticuleSourceRoot)"
    if [[ -n "$PLIST_ROOT" && -f "$PLIST_ROOT/graticule/web/server.py" ]]; then
        BACKEND_ROOT="$PLIST_ROOT"
    elif [[ -f "$APP_CONTENTS/Resources/python/graticule/web/server.py" ]]; then
        BACKEND_ROOT="$APP_CONTENTS/Resources/python"
    elif [[ -f "$APP_CONTENTS/Resources/backend/graticule/web/server.py" ]]; then
        BACKEND_ROOT="$APP_CONTENTS/Resources/backend"
    fi
fi

if [[ -z "$BACKEND_ROOT" ]]; then
    echo "graticule: could not locate backend sources inside $APP_CONTENTS" >&2
    exit 1
fi

# 2. Locate Python runtime.
PYTHON_BIN=""
pick_if_exec() {
    local cand="$1"
    if [[ -z "$PYTHON_BIN" && -n "$cand" && -x "$cand" ]]; then
        PYTHON_BIN="$cand"
    fi
}

pick_if_exec "${GRATICULE_PYTHON:-}"
pick_if_exec "$(read_defaults_key Graticule.pythonPath)"
pick_if_exec "$(read_plist_key GraticuleDefaultPython)"
if [[ -z "$PYTHON_BIN" && -n "${CONDA_PREFIX:-}" ]]; then
    pick_if_exec "$CONDA_PREFIX/bin/python"
fi

if [[ -z "$PYTHON_BIN" ]]; then
    BEST_ANY=""
    for root in \
        "$HOME/micromamba/envs" \
        "$HOME/miniforge3/envs" \
        "$HOME/miniconda3/envs" \
        "$HOME/anaconda3/envs" \
        "$HOME/mambaforge/envs"
    do
        [[ -d "$root" ]] || continue
        for py in "$root"/*/bin/python; do
            [[ -x "$py" ]] || continue
            if [[ -x "$(dirname "$py")/gmt" ]]; then
                PYTHON_BIN="$py"
                break 2
            fi
            [[ -z "$BEST_ANY" ]] && BEST_ANY="$py"
        done
    done
    [[ -z "$PYTHON_BIN" && -n "$BEST_ANY" ]] && PYTHON_BIN="$BEST_ANY"
fi

if [[ -z "$PYTHON_BIN" ]]; then
    pick_if_exec "$(command -v python3 2>/dev/null || true)"
    pick_if_exec "$(command -v python 2>/dev/null || true)"
fi

if [[ -z "$PYTHON_BIN" ]]; then
    echo "graticule: Python runtime not found. Set GRATICULE_PYTHON or configure Python in Graticule Settings." >&2
    exit 1
fi

# 3. Ensure GMT and Ghostscript directories are on PATH.
EXTRA_PATH="$(dirname "$PYTHON_BIN")"
for gmt_cand in \
    "${GMT_BIN:-}" \
    "$(read_defaults_key Graticule.gmtPath)" \
    "$(read_plist_key GraticuleDefaultGMT)"
do
    if [[ -n "$gmt_cand" && -x "$gmt_cand" ]]; then
        gmt_dir="$(dirname "$gmt_cand")"
        EXTRA_PATH="$gmt_dir:$EXTRA_PATH"
        # MacPorts layout: <prefix>/lib/gmt6/bin/gmt -> <prefix>/bin
        if [[ "$gmt_dir" == */lib/gmt*/bin ]]; then
            prefix_bin="$(cd "$gmt_dir/../../.." 2>/dev/null && pwd)/bin"
            [[ -d "$prefix_bin" ]] && EXTRA_PATH="$EXTRA_PATH:$prefix_bin"
        fi
        break
    fi
done

export PATH="$EXTRA_PATH:/opt/local/bin:/opt/homebrew/bin:/usr/local/bin:${PATH:-/usr/bin:/bin}"
export PYTHONPATH="$BACKEND_ROOT${PYTHONPATH:+:$PYTHONPATH}"
exec "$PYTHON_BIN" -B -m graticule "$@"

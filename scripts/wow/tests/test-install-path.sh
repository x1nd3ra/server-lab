#!/usr/bin/env bash
# Check direct-call path handling with a disposable installation and a test merger.
set -Eeuo pipefail
umask 077
scripts=$(cd -- "$(dirname -- "$0")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
export HOME="$root/home"
mkdir "$HOME"
unset ACORE_DIR ACORE_SOURCE_DIR
for name in backup restore config-update config-overwrite config-revert; do
    for setting in unset empty; do
        if [[ $setting == empty ]]; then export ACORE_DIR=''; else unset ACORE_DIR; fi
        status=0
        bash "$scripts/wow-$name.sh" </dev/null > "$root/output" 2>&1 || status=$?
        [[ $status == 2 ]]
        grep -Fx 'Set ACORE_DIR to the AzerothCore installation directory.' "$root/output"
    done
done

export ACORE_DIR="$root/install with spaces"
etc="$ACORE_DIR/env/dist/etc"
mkdir -p "$etc/modules"
touch "$etc"/{authserver,worldserver}.conf{,.dist}
source_dir="$ACORE_DIR/src"
for layout in default custom; do
    if [[ $layout == custom ]]; then
        source_dir="$root/separate checkout"
        mv "$ACORE_DIR/src" "$source_dir"
        export ACORE_SOURCE_DIR="$source_dir"
    fi
    merger="$source_dir/apps/config-merger/python"
    mkdir -p "$merger"
    cat > "$merger/config_merger.py" <<'PY'
import os
import sys
from pathlib import Path

assert sys.argv[1:] == [str(Path(os.environ["ACORE_DIR"]) / "env/dist/etc"), "both"]
PY
    bash "$scripts/wow-config-update.sh" </dev/null
done
printf 'Direct installation path checks passed.\n'

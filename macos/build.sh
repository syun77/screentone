#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

python_bin="${PYTHON:-python3}"
if [[ -z "${PYTHON:-}" && -x .venv/bin/python ]]; then
    python_bin="$project_dir/.venv/bin/python"
fi
python_bin="$(command -v "$python_bin")"
python_bin="$("$python_bin" -c 'import sys; import PIL; print(sys.executable)')"

app="$project_dir/build/Screentone.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$project_dir/build/module-cache"
swiftc -module-cache-path "$project_dir/build/module-cache" macos/Screentone.swift \
    -o "$app/Contents/MacOS/Screentone"
"$python_bin" - macos/AppIcon-Swatch.png "$app/Contents/Resources/AppIcon.icns" <<'PYTHON'
import sys
from PIL import Image

with Image.open(sys.argv[1]) as icon:
    icon.convert("RGBA").save(sys.argv[2], format="ICNS")
PYTHON

cp macos/Info.plist "$app/Contents/Info.plist"
cp region_editor.py screentone.py default.tones.json "$app/Contents/Resources/"
printf '%s\n' "$python_bin" > "$app/Contents/Resources/python-path.txt"
printf '%s\n' "$app"

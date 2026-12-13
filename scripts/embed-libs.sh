#!/bin/bash
# Copy non-system dylibs next to the app binary and point them at Frameworks.
set -euo pipefail

APP_DIR="${1:?Usage: embed-libs.sh ThePlayer.app}"
CONTENTS="${APP_DIR}/Contents"
BIN="${CONTENTS}/MacOS/ThePlayer"
FRAMEWORKS="${CONTENTS}/Frameworks"

if [[ ! -x "${BIN}" ]]; then
  echo "error: missing ${BIN}" >&2
  exit 1
fi
mkdir -p "${FRAMEWORKS}"

python3 - "${BIN}" "${FRAMEWORKS}" <<'PY'
import os, subprocess, sys
from pathlib import Path

binary = Path(sys.argv[1])
frameworks = Path(sys.argv[2])
frameworks.mkdir(parents=True, exist_ok=True)
system_prefixes = ("/usr/lib/", "/System/")

def is_system(path: str) -> bool:
    return path.startswith(system_prefixes)

def deps(path: Path):
    try:
        out = subprocess.check_output(["otool", "-L", str(path)], text=True, stderr=subprocess.DEVNULL)
    except subprocess.CalledProcessError:
        return []
    found = []
    for line in out.splitlines()[1:]:
        line = line.strip()
        if not line:
            continue
        load = line.split()[0]
        if load.startswith("@") or is_system(load) or not load.startswith("/"):
            continue
        found.append(load)
    return found

queue = [binary]
seen = set()
libraries = {}
while queue:
    current = queue.pop(0)
    key = str(current)
    if key in seen:
        continue
    seen.add(key)
    for load in deps(current):
        try:
            real = Path(os.path.realpath(load))
        except OSError:
            print(f"warning: missing {load}", file=sys.stderr)
            continue
        if not real.is_file():
            print(f"warning: missing {load}", file=sys.stderr)
            continue
        libraries[os.path.basename(load)] = real
        if str(real) not in seen:
            queue.append(real)

print(f"Copying {len(set(libraries.values()))} libraries into Frameworks")
copied = set()
for base, real in libraries.items():
    dest = frameworks / base
    if real.resolve() in copied and dest.exists():
        continue
    data = real.read_bytes()
    dest.write_bytes(data)
    dest.chmod(0o755)
    copied.add(real.resolve())

def rewrite(path: Path, set_id: bool):
    mode = path.stat().st_mode
    path.chmod(mode | 0o200)
    if set_id:
        subprocess.check_call(["install_name_tool", "-id", f"@rpath/{path.name}", str(path)])
    for load in deps(path):
        base = os.path.basename(load)
        if (frameworks / base).exists():
            subprocess.check_call(["install_name_tool", "-change", load, f"@rpath/{base}", str(path)])

subprocess.check_call(
    ["install_name_tool", "-add_rpath", "@executable_path/../Frameworks", str(binary)]
)
rewrite(binary, set_id=False)
for _ in range(4):
    for dylib in frameworks.iterdir():
        if dylib.is_file():
            rewrite(dylib, set_id=True)
print("Rewrote install names")
PY

if command -v codesign >/dev/null 2>&1; then
  for dylib in "${FRAMEWORKS}"/*; do
    [[ -f "${dylib}" ]] || continue
    codesign --force --sign - "${dylib}" >/dev/null
  done
  codesign --force --sign - "${BIN}" >/dev/null
fi

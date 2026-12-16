#!/usr/bin/env bash
set -euo pipefail
files=()
while IFS= read -r -d '' file; do files+=("$file"); done < <(find src -type f -name '*.zig' -print0)
zig run "$(dirname "$0")/inventory.zig" -- "${files[@]}"

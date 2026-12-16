#!/usr/bin/env bash
set -euo pipefail
work=$1
host=$2
reference=$3
# A valid edit outside the modeled guards must fail before Lean generation.
sed 's/for (i + 1\.\.n_in)/for (i + 2..n_in)/' "$host" > "$work/skip.zig"
if "$work/host" "$work/skip.zig" "$work" "$reference" 2>"$work/error"; then
    echo 'Unexpectedly accepted a skipped replay pair' >&2
    exit 1
fi
grep -q '^unreviewed replay traversal:' "$work/error"
echo 'Rejected unreviewed replay traversal'

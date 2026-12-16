#!/usr/bin/env bash
set -euo pipefail
[[ $# == 4 ]] || { echo 'usage: mutate.sh SOURCE BEFORE AFTER OUTPUT' >&2; exit 2; }
BEFORE="$2" AFTER="$3" perl -pe 's/\Q$ENV{BEFORE}\E/$ENV{AFTER}/g' "$1" > "$4"
if cmp -s "$1" "$4"; then
    echo "Missing mutation site in $1" >&2
    exit 1
fi

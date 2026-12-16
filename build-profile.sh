#!/usr/bin/env bash
set -euo pipefail
zig build-exe "$(dirname "$0")/quicksilver.zig" -O Debug -femit-bin="$1"

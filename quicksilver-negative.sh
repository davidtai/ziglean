# A valid edit outside the modeled guards must fail before Lean generation.
sed 's/for (i + 1\.\.n_in)/for (i + 2..n_in)/' "$host" > "$work/skip.zig"
if generate "$work/skip.zig" "$elem" "$work/elem" "$ops" "$work/ops" 2>"$work/error"; then
    echo 'Unexpectedly accepted a skipped replay pair' >&2
    exit 1
fi
grep -q '^unreviewed replay traversal:' "$work/error"
echo 'Rejected unreviewed replay traversal'

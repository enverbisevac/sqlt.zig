#!/bin/sh
# Usage: coverage.sh <test program for Linux> <output directory, relative>
# Runs the tests with kcov in Docker, because kcov works best on Linux.
# `zig build coverage` calls this.
set -eu

program=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
out=$(pwd)/$2
root=$(pwd)
# Version 44 and some fixes. Pinned, because its tags for releases stop at 42.
image=kcov/kcov@sha256:be3c5714a26cb13015c50a26999916cbc8c761a3d17dfe5f2123fe32db3b76f0

rm -rf "$out"
mkdir -p "$out"

# Mounted under its own path, which is the one in the debug information.
# Files that only run in the compiler are left out; of those, only test helpers are in the
# program. Lines that cannot be reached do not count, nor do the tests: they are the
# last thing in each file, so the region starts at the first one and never ends.
docker run --rm --user "$(id -u):$(id -g)" \
    -v "$root:$root:ro" -v "$program:/unit-tests:ro" -v "$out:/out" "$image" \
    kcov --clean --include-path="$root/src" \
    --exclude-pattern=/src/tests.zig,/src/root.zig,/src/parser.zig,/src/position.zig,/src/options.zig \
    --exclude-region='test ":(no end)' --exclude-line='unreachable' \
    /out /unit-tests >"$out/log.txt" 2>&1 || {
    cat "$out/log.txt" >&2
    exit 1
}

report=$(find "$out" -path '*/unit-tests.*/coverage.json')
awk -F'"' '
    BEGIN { print "| File | Covered | Lines |"; print "| --- | ---: | ---: |" }
    $2 == "file" { n = split($4, path, "/"); printf "| %s | %s%% | %d of %d |\n", path[n], $8, $12, $16 | "sort" }
    $2 == "percent_covered" { percent = $4 }
    $2 == "covered_lines" { covered = $3; gsub(/[^0-9]/, "", covered) }
    $2 == "total_lines" { total = $3; gsub(/[^0-9]/, "", total) }
    END {
        close("sort")
        if (total == 0) { print "kcov found no lines" >"/dev/stderr"; exit 1 }
        printf "| **Total** | **%s%%** | **%d of %d** |\n", percent, covered, total
    }
' "$report" | tee "$out/summary.md"
echo "Report: $out/index.html" >&2

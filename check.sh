#!/usr/bin/env bash
# Compares archives and PDF work with other tools. Needs 7z, zip, unzip, poppler, and pikepdf + reportlab in .venv.
set -uo pipefail
cd "$(dirname "$0")"
export PATH=~/.local/share/swiftly/bin:$HOME/.local/bin:$PATH
(cd Dev && swift build -c release 2>&1 | grep -E 'error|omplete') || exit 1
T=$PWD/Dev/.build/release/tandem-dev; a=$(mktemp)
timeout 100 bash tests/archives.sh "$T" >"$a" 2>&1 & p=$!
logs=$(mktemp -d); f=(); for x in read write stl; do timeout 100 bash tests/formats.sh "$T" $x >"$logs/$x" 2>&1 & f+=($!); done
timeout 100 .venv/bin/python tests/pdf.py "$T"; r=$?
wait $p || r=1
for x in "${f[@]}"; do wait $x || r=1; done
cat "$a" "$logs"/*; rm -r "$a" "$logs"; exit $r

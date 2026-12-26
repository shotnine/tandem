#!/usr/bin/env bash
# Used by check-mac.sh: `make` packs archives here, run.sh opens and writes some on macOS, `check` compares.
set -uo pipefail
if [[ $1 == make ]]; then
  mkdir -p "$2/src/deep"; cd "$2"; seq 1 50000 >src/numbers.txt; head -c 300000 /dev/urandom >src/deep/random.bin; mkdir "src/ünï"; echo hi >"src/ünï/日本 file.txt"
  7z a -bd a.7z src >/dev/null; 7z a -bd -psecret -mhe h.7z src >/dev/null; 7z a -bd -twim a.wim src >/dev/null; 7z a -bd -v100k v.7z src >/dev/null; 7z a -bd -tzip -mm=LZMA l.zip src >/dev/null
  for z in xz bz2 zst; do tar caf a.tar.$z src; done
  bsdtar cf a.iso --format=iso9660 src
  cat >run.sh <<'R'
T=$1; I=$2; O=$3; mkdir -p $O; $T formats >$O/formats
for f in a.7z h.7z a.wim v.7z.001 l.zip a.tar.xz a.tar.bz2 a.tar.zst a.iso; do $T extract $I/$f $O/x-$f secret 2>&1; done
for k in 7z wim tar.xz tar.bz2 zip; do $T make $k $O/m.$k secret $I/src 2>&1; $T edit $O/m.$k secret src/deep numbers renamed $I/run.sh 2>&1; done
rm -f $I/run.out
R
else
  in=$2; out=$3; bad=0
  ok() { if "${@:2}" >/dev/null 2>&1; then echo "ok   macOS $1"; else echo "FAIL macOS $1"; bad=1; fi; }
  # macOS stores accents as separate characters. Same name, other bytes.
  python3 - "$out" <<'P'
import os,sys,unicodedata as u
for d,ds,fs in os.walk(sys.argv[1],topdown=False):
    for n in ds+fs:
        m=u.normalize("NFC",n)
        if m!=n: os.rename(os.path.join(d,n),os.path.join(d,m))
P
  ok "all formats" test "$(cat "$out/formats")" -ge 55
  for x in "$out"/x-*; do ok "read ${x##*/x-}" diff -r "$in/src" "$x/src"; done
  ok "nine archives read" test "$(ls -d "$out"/x-*/src | wc -l)" = 9
  for k in 7z wim tar.xz tar.bz2 zip; do
    mkdir "$out/y-$k"; if [[ $k == tar* ]]; then tar xf "$out/m.$k" -C "$out/y-$k"; else 7z x -bd -psecret -o"$out/y-$k" "$out/m.$k" >/dev/null; fi
    ok "write and edit $k" cmp "$in/src/numbers.txt" "$out/y-$k/src/renamed.txt"; ok "  $k added, removed, kept" test -f "$out/y-$k/added/run.sh" -a ! -e "$out/y-$k/src/deep" -a -f "$out/y-$k/src/ünï/日本 file.txt"
  done
  exit $bad
fi

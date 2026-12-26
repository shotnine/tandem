#!/usr/bin/env bash
# Compares Tandem's archives with 7z, unzip, zip and tar, both ways.
set -uo pipefail
T=$(realpath "$1"); W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; cd "$W"; bad=0
ok() { if "${@:2}" >out.log 2>&1; then echo "ok   $1"; else echo "FAIL $1"; tail -5 out.log; bad=1; fi; }
same() { diff -r "$1" "$2"; }
no() { ! "$@"; }
mkdir -p src/deep/empty "src/ünï côdé"; seq 1 200000 >src/numbers.txt; head -c 3000000 /dev/urandom >src/deep/random.bin; : >src/deep/zero
echo hi >"src/ünï côdé/日本 file.txt"; head -c 700000 /dev/urandom >src/deep/photo.jpg
long=src/$(printf 'a%.0s' {1..90})/$(printf 'b%.0s' {1..90}); mkdir -p "$long"; echo long >"$long/x.txt"
ok "make zip" "$T" zip a.zip - src;            ok "7z tests it" 7z t a.zip; ok "unzip tests it" unzip -tq a.zip
ok "unzip" unzip -q a.zip -d o1;               ok "  same" same src o1/src
ok "own unzip" "$T" extract a.zip o2;          ok "  same" same src o2/src
ok "make AES zip" "$T" zip e.zip 'pä ss' src;  ok "7z opens it" 7z x -p'pä ss' -oo3 e.zip; ok "  same" same src o3/src
ok "own AES" "$T" extract e.zip o4 'pä ss';    ok "  same" same src o4/src
ok "wrong password refused" no "$T" extract e.zip o5 nope; ok "  no password refused" no "$T" extract e.zip o5
for m in AES128 AES256 ZipCrypto; do 7z a -tzip -mem=$m -psecret $m.zip src >/dev/null; ok "read 7z $m" "$T" extract $m.zip o-$m secret; ok "  same" same src o-$m/src; done
zip -qr -P secret iz.zip src;                  ok "read Info-ZIP encrypted" "$T" extract iz.zip o6 secret; ok "  same" same src o6/src
(cat src/numbers.txt | zip -q pipe.zip -);     ok "read streamed zip" "$T" extract pipe.zip o7; ok "  same" cmp src/numbers.txt o7/-
(head -c 5000 /dev/urandom; cat a.zip) >sfx.zip; ok "read shifted zip" "$T" extract sfx.zip o8; ok "  same" same src o8/src
ok "make tar" "$T" tar a.tar src;              mkdir o9; ok "tar reads it" tar xf a.tar -C o9; ok "  same" same src o9/src
ok "make tar.gz" "$T" tar a.tar.gz src;        mkdir o10; ok "tar reads it" tar xzf a.tar.gz -C o10; ok "  same" same src o10/src
for f in gnu pax ustar; do [[ $f == ustar ]] && s="src/deep src/numbers.txt" || s=src; tar czf $f.tgz --format=$f $s; mkdir r-$f; tar xzf $f.tgz -C r-$f; ok "read $f tar" "$T" extract $f.tgz o-$f; ok "  same" same r-$f o-$f; done
gzip -k src/numbers.txt -c >numbers.txt.gz;    ok "read gz" "$T" extract numbers.txt.gz o11; ok "  same" cmp src/numbers.txt o11/numbers.txt
cp e.zip ed.zip; ok "edit AES zip" "$T" zipedit ed.zip src/deep numbers renamed src/numbers.txt; ok "  7z reads it" 7z t -p'pä ss' ed.zip; ok "  renamed" 7z l ed.zip -p'pä ss' src/renamed.txt
cp iz.zip ed2.zip; ok "edit ZipCrypto zip" "$T" zipedit ed2.zip src/deep numbers renamed src/numbers.txt; ok "  unzip reads it" unzip -P secret -tq ed2.zip; ok "  7z reads it" 7z t -psecret ed2.zip
python3 - <<'P'
import zipfile,tarfile,io
z=zipfile.ZipFile("evil.zip","w"); z.writestr("../evil.txt","x"); z.writestr("/abs.txt","x"); z.writestr("ok.txt","x"); z.close()
z=zipfile.ZipFile("big.zip","w",zipfile.ZIP_DEFLATED); [z.writestr(f"f/{i}.txt",str(i)) for i in range(66000)]; z.close()
d=bytearray(open("a.zip","rb").read()); d[len(d)//2]^=0xff; open("broken.zip","wb").write(d)
P
ok "path escape blocked" "$T" extract evil.zip evil/in; ok "  nothing outside" no test -e evil/evil.txt; ok "  rest extracted" test -e evil/in/ok.txt -a -e evil/in/abs.txt
ok "66,000 files (zip64)" "$T" extract big.zip o12; ok "  count" test "$(ls o12/f | wc -l)" = 66000
ok "write 66,000 files" "$T" zip big2.zip - o12; ok "  7z reads it" 7z t big2.zip
ok "damage noticed" no "$T" extract broken.zip o13; ok "  no leftovers" test -z "$(find . -name '.tandem-*')"
exit $bad

#!/usr/bin/env bash
# Compares the formats that come from 7-Zip's engine with other tools. ./formats.sh <tandem-dev> read|write|stl
set -uo pipefail
T=$(realpath "$1"); W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; cd "$W"; bad=0
ok() { if "${@:2}" >out.log 2>&1; then echo "ok   $1"; else echo "FAIL $1"; tail -5 out.log; bad=1; fi; }
have() { command -v "$1" >/dev/null || { echo "skip ($1 isn't installed)"; return 1; }; }
same() { diff -r "$1" "$2"; }
no() { ! "$@"; }
says() { [[ $("${@:2}" 2>&1) == *"$1"* ]]; }
mkdir -p src/deep/empty "src/ünï côdé"; seq 1 90000 >src/numbers.txt; head -c 900000 /dev/urandom >src/deep/random.bin; : >src/deep/zero
echo hi >"src/ünï côdé/日本 file.txt"; cp src/numbers.txt src/deep/again.txt; echo extra >extra.txt
read_back() { ok "read $1" "$T" extract "$2" "o-$1" ${4:-}; ok "  same" same "${3:-src}" "o-$1${5-/src}"; }

if [[ $2 == read ]]; then
  7z a -bd a.7z src >/dev/null; read_back 7z a.7z
  7z a -bd -m0=PPMd p.7z src >/dev/null; read_back 7z-ppmd p.7z
  7z a -bd -psecret e.7z src >/dev/null; read_back 7z-aes e.7z src secret; ok "  names stay visible" says numbers.txt "$T" list e.7z
  ok "  no password refused" says "protected with a password" "$T" extract e.7z x1; ok "  wrong one refused" says "doesn't open" "$T" extract e.7z x1 nope; ok "  nothing left over" test -z "$(find x1 -name '.tandem-*')"
  7z a -bd -psecret -mhe h.7z src >/dev/null; read_back 7z-hidden h.7z src secret
  ok "  no password refused" says "protected with a password" "$T" list h.7z; ok "  wrong one refused" says "doesn't open" "$T" extract h.7z x2 nope
  7z a -bd -v300k v.7z src >/dev/null; read_back split v.7z.001; ok "  can't be edited" says no "$T" canedit v.7z.001
  rm v.7z.002; ok "  missing part noticed" no "$T" extract v.7z.001 x3
  7z a -bd -twim a.wim src >/dev/null; read_back wim a.wim
  for m in Deflate64 BZip2 LZMA PPMd; do 7z a -bd -tzip -mm=$m $m.zip src >/dev/null; read_back zip-$m $m.zip; done
  tar cf a.tar src; for z in xz bzip2 zstd lzma; do $z -k -c a.tar >a.tar.$z; done; mv a.tar.bzip2 a.tar.bz2; mv a.tar.zstd a.tar.zst
  for z in xz bz2 zst lzma; do read_back tar.$z a.tar.$z; done; cp a.tar.xz a.txz; read_back txz a.txz
  xz -k -c src/numbers.txt >n.txt.xz; read_back single-xz n.txt.xz src/numbers.txt "" /n.txt
  (find src | cpio -o -H newc >a.cpio) 2>/dev/null; read_back cpio a.cpio; gzip -k a.cpio
  echo 2.0 >debian-binary; tar cJf control.tar.xz extra.txt
  for z in xz gz zst; do
    tar caf data.tar.$z src
    python3 - debian-binary control.tar.xz data.tar.$z >a-$z.deb <<'P'
import sys
o=sys.stdout.buffer; o.write(b"!<arch>\n")
for n in sys.argv[1:]: d=open(n,"rb").read(); o.write(f"{n:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(d):<10}`\n".encode()+d+b"\n"*(len(d)%2))
P
    read_back deb-$z a-$z.deb; ok "  can't be edited" says no "$T" canedit a-$z.deb
  done
  if have bsdtar; then bsdtar cf a.xar --format=xar src; 7z x -bd -oref a.xar >/dev/null; rm -f ref/*TOC*; read_back xar a.xar ref/src; bsdtar cf a.iso --format=iso9660 src && read_back iso a.iso; fi
  have xorriso && { xorriso -as mkisofs -quiet -R -J -joliet-long -o x.iso src 2>/dev/null; read_back iso-joliet x.iso src "" ""; }
  have mksquashfs && { mksquashfs src a.squashfs -quiet -no-progress >/dev/null; read_back squashfs a.squashfs src "" ""; }
  have mkfs.ext4 && { truncate -s 8M d.img; mkfs.ext4 -q -d src d.img; ok "read ext4 image" "$T" extract d.img o-ext; ok "  same" cmp src/deep/random.bin o-ext/deep/random.bin; }
  have qemu-img && [[ -f d.img ]] && for f in qcow2 vmdk vdi vhdx; do qemu-img convert -O $f d.img d.$f; ok "read ext4 in $f" "$T" extract d.$f o-$f; ok "  same" cmp src/deep/random.bin o-$f/deep/random.bin; done
  have rar && { rar a -idq a.rar src; read_back rar a.rar; rar a -idq -hpsecret h.rar src; read_back rar-hidden h.rar src secret; }
  python3 - <<'P'
# A stored RAR5 and RAR4 made by hand, because rar isn't free.
import zlib,struct
def v(n):
    o=b""
    while True:
        b=n&127; n>>=7; o+=bytes([b|(128 if n else 0)])
        if not n: return o
def b5(body): h=v(len(body))+body; return struct.pack("<I",zlib.crc32(h))+h
d=open("src/numbers.txt","rb").read()
name=b"numbers.txt"
f=v(4)+v(len(d))+v(0o100644)+struct.pack("<I",zlib.crc32(d))+v(0)+v(1)+v(len(name))+name
open("a5.rar","wb").write(b"Rar!\x1a\x07\x01\x00"+b5(v(1)+v(0)+v(0))+b5(v(2)+v(2)+v(len(d))+f)+d+b5(v(5)+v(0)+v(0)))
def b4(t,fl,body,extra=0):
    h=bytes([t])+struct.pack("<HH",fl,7+len(body))+body; return struct.pack("<H",zlib.crc32(h)&0xffff)+h
f=struct.pack("<IIBIIBBHI",len(d),len(d),3,zlib.crc32(d),0x5a000000,20,0x30,len(name),0o100644)+name
open("a4.rar","wb").write(b"Rar!\x1a\x07\x00"+b4(0x73,0,b"\0"*6)+b4(0x74,0x8000,f)+d+b4(0x7b,0x4000,b""))
P
  for r in a5 a4; do read_back $r.rar $r.rar src/numbers.txt "" /numbers.txt; ok "  can't be edited" says no "$T" canedit $r.rar; done
  cp a5.rar s.part2.rar; cp a4.rar s.part1.rar; ok "a later part opens the first" says numbers "$T" list s.part2.rar
  head -c 200000 a.7z >cut.7z; ok "cut 7z refused" no "$T" extract cut.7z x4
  python3 -c 'd=bytearray(open("a.7z","rb").read());d[len(d)//2]^=255;open("bad.7z","wb").write(d)'; ok "damaged 7z noticed" says damaged "$T" extract bad.7z x5; ok "  no half files" test -z "$(find x5 -name '.tandem-*')"
  head -c 90000 /dev/urandom >junk.rar; ok "junk refused" says "isn't an archive" "$T" list junk.rar
  python3 - <<'P'
import tarfile,io
t=tarfile.open("evil.tar.xz","w:xz")
for n in ("../evil.txt","ok.txt"): i=tarfile.TarInfo(n); i.size=1; t.addfile(i,io.BytesIO(b"x"))
t.close()
P
  mkdir in; ok "path escape blocked" "$T" extract evil.tar.xz in/x; ok "  nothing outside" test ! -e in/evil.txt -a -e in/x/ok.txt
elif [[ $2 == write ]]; then
  for k in 7z wim tar.xz tar.bz2 tar.gz zip; do
    ok "make $k" "$T" make $k m.$k - src; mkdir y-$k
    if [[ $k == tar* ]]; then ok "  tar reads it" tar xf m.$k -C y-$k; else ok "  7z reads it" 7z x -bd -oy-$k m.$k; fi
    ok "  same" same src y-$k/src; read_back made-$k m.$k; ok "  can be edited" says yes "$T" canedit m.$k
    ok "  edit" "$T" edit m.$k - src/deep numbers renamed extra.txt; rm -rf z; mkdir z
    if [[ $k == tar* ]]; then ok "  tar reads it" tar xf m.$k -C z; else ok "  7z tests it" 7z t m.$k; 7z x -bd -oz m.$k >/dev/null; fi
    ok "  renamed, removed, added" test -f z/src/renamed.txt -a ! -e z/src/deep -a ! -e z/src/numbers.txt -a -f z/added/extra.txt
    ok "  content" cmp src/numbers.txt z/src/renamed.txt; ok "  the rest is still there" cmp "src/ünï côdé/日本 file.txt" "z/src/ünï côdé/日本 file.txt"
  done
  ok "make protected 7z" "$T" make 7z e.7z 'pä ss' src; ok "  7z reads it" 7z x -bd -p'pä ss' -oye e.7z; ok "  same" same src ye/src; ok "  names visible" says numbers.txt 7z l e.7z
  ok "  edit" "$T" edit e.7z 'pä ss' src/deep numbers renamed extra.txt; ok "  7z tests it" 7z t -p'pä ss' e.7z; ok "  still protected" no 7z t -pnope e.7z
  ok "  the new file too" says "extra.txt 6 enc" "$T" list e.7z
  export HIDE=1; ok "make 7z with hidden names" "$T" make 7z h.7z secret src; ok "  hidden" no 7z l -pnope h.7z; ok "  7z tests it" 7z t -psecret h.7z
  ok "  edit" "$T" edit h.7z secret src/deep numbers renamed extra.txt; ok "  still hidden" no 7z l -pnope h.7z; ok "  7z tests it" 7z t -psecret h.7z; ok "  wrong password can't edit" no "$T" edit h.7z nope src/x a b extra.txt; unset HIDE
  for k in xz:unxz bz2:bunzip2 gz:gunzip; do f=n.txt.${k%:*}; ok "make $f" "$T" make ${k%:*} $f - src/numbers.txt; ok "  ${k#*:} reads it" bash -c "${k#*:} -c $f | cmp - src/numbers.txt"; done
  ok "folder in a single-file format refused" no "$T" make xz f.xz - src; ln -s numbers.txt src/link; tar cf l.tar src; tar cJf l.tar.xz src
  for f in l.tar l.tar.xz; do ok "edit $f" "$T" edit $f - src/deep zzz yyy extra.txt; ok "  its link stays" says "src/link -> numbers.txt" tar tvf $f; done
  chmod 000 extra.txt; cp m.7z before.7z; ok "unreadable file stops the edit" no "$T" edit m.7z - q q q extra.txt; ok "  archive unchanged" cmp m.7z before.7z; ok "  no leftovers" test -z "$(find . -name '.tandem-*')"
else
  python3 - <<'P'
import struct
def box(x,y,z,o=(0,0,0)):
    p=[(a*x+o[0],b*y+o[1],c*z+o[2]) for a in(0,1) for b in(0,1) for c in(0,1)]
    q=[(0,1,3,2),(4,6,7,5),(0,4,5,1),(2,3,7,6),(0,2,6,4),(1,5,7,3)]
    return [t for a,b,c,d in q for t in((p[a],p[b],p[c]),(p[a],p[c],p[d]))]
def binary(n,t,head=b"made by test"):
    open(n,"wb").write(head.ljust(80,b"\0")+struct.pack("<I",len(t))+b"".join(struct.pack("<12fH",0,0,0,*[c for v in x for c in v],0) for x in t))
def text(n,t,nl="\n",up=False):
    s="solid my part"+nl+"".join("facet normal 0 0 0"+nl+" outer loop"+nl+"".join(f"  vertex {v[0]:e} {v[1]} {v[2]}"+nl for v in x)+" endloop"+nl+"endfacet"+nl for x in t)+"endsolid my part"+nl
    open(n,"w",newline="").write(s.upper() if up else s)
b=box(10,20,30.5,(500,-7,3)); binary("b.stl",b); binary("solid.stl",b,b"solid tricky"); text("t.stl",b); text("crlf.stl",b,"\r\n",True); binary("open.stl",b[1:])
open("cut.stl","wb").write(open("b.stl","rb").read()[:400]); s=open("t.stl").read(); open("cuttext.stl","w").write(s[:300]); open("junk.stl","w").write("hello"*99); binary("big.stl",b*60000)
P
  for f in b solid t crlf; do ok "measure $f.stl" says "12 10.0 20.0 30.5 2230.0 6100.0" "$T" stl $f.stl; done
  ok "  name" says "my part" "$T" stl t.stl; ok "open surface has no volume" says open "$T" stl open.stl
  for f in cut cuttext junk; do ok "$f.stl refused" says error "$T" stl $f.stl; done
  ok "720,000 triangles" says "720000 10.0" timeout 5 "$T" stl big.stl
fi
exit $bad

#!/usr/bin/env bash
# Copies the parts of 7-Zip's source that Tandem uses into Sources/C7z.
#   ./vendor-7zip.sh <folder with the unpacked 7zXXXX-src.tar.xz>
# The files are unchanged. Only the engine (Format7zF, the same as 7z.dll) is taken, without the programs.
set -euo pipefail
src=$(realpath "$1"); cd "$(dirname "$0")"; to=$PWD/Sources/C7z
rm -rf "$to/C" "$to/CPP" "$to/DOC"; mkdir -p "$to/DOC"
cp "$src"/DOC/{License,copying,unRarLicense,readme}.txt "$to/DOC/"
python3 - "$src" "$to" <<'PY'
import pathlib, re, shutil, sys
src, to = map(pathlib.Path, sys.argv[1:])
b = src / "CPP/7zip/Bundles/Format7zF"
names = set(re.findall(r"\$O/(\w+)\.o", (b / "Arc_gcc.mak").read_text())) - {"AvbHandler", "LvmHandler"}
names |= {"MyWindows", "ArchiveExports", "FileStreams"}
dirs = ["C", "CPP/Common", "CPP/Windows", "CPP/7zip/Common", "CPP/7zip/Compress", "CPP/7zip/Crypto", "CPP/7zip/Archive",
        *(f"CPP/7zip/Archive/{d}" for d in "7z Cab Chm Common Iso Nsis Rar Tar Udf Wim Zip".split())]
found = {}
for d in dirs:
    for f in (src / d).iterdir():
        if f.suffix in (".c", ".cpp") and f.stem in names: found.setdefault(f.stem, []).append(f)
        elif f.suffix != ".h": continue
        t = to / f.relative_to(src); t.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(f, t)
for f in (src / "CPP/7zip").glob("*.h"): shutil.copyfile(f, to / "CPP/7zip" / f.name)
print("missing:", sorted(names - set(found)), "twice:", [k for k, v in found.items() if len(v) > 1])
PY
find "$to" -type f -exec chmod 644 {} +
du -sh "$to"

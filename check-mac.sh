#!/usr/bin/env bash
# Runs the music converter and the archive engine on macOS, in the WSML virtual machine (Linux has no AudioToolbox),
# then compares what it made with ffmpeg here. `check-mac.sh pic` or `film` runs only files with that name.
set -euo pipefail
cd "$(dirname "$0")"
export PATH=~/.local/share/swiftly/bin:$HOME/.local/bin:$PATH
kit=~/.swiftpm/swift-sdks/darwin.artifactbundle; dev=$kit/Developer
sdk=$dev/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk; stubs=$PWD/.build/mac-stubs
if [[ ! -f $stubs/ready ]]; then
  # The linker is older than the SDK and stops at CPU names it doesn't know, so it gets a cleaned copy of the library lists.
  mkdir -p "$stubs"
  (cd "$sdk/" && find usr System \( -name '*.tbd' -o -type l \) -print0) | rsync -a --from0 --files-from=- "$sdk/" "$stubs/"
  chmod -R u+w "$stubs"
  python3 - "$stubs" <<'PY'
import pathlib, re, sys
for p in pathlib.Path(sys.argv[1]).rglob("*.tbd"):
    if p.is_symlink(): continue
    s = p.read_text(); t = re.sub(r",\s*arm64e\.x1-[a-z-]+", "", re.sub(r"arm64e\.x1-[a-z-]+\s*,\s*", "", s))
    if s != t: p.write_text(t)
PY
  touch "$stubs/ready"
fi
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; mkdir "$W/in" "$W/out"
res=$dev/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
flags=(-target x86_64-apple-macosx14.0 -sdk "$sdk" -swift-version 5 -Onone -suppress-warnings -resource-dir "$res" -Xcc -fmodule-map-file="$PWD/Sources/CZ/module.modulemap" -Xcc -fmodule-map-file="$PWD/Sources/C7z/include/module.modulemap")
# 7-Zip's engine, compiled once and again only when it changes.
seven=$PWD/.build/mac-7z/$(find Sources/C7z -name '*.[ch]*' -type f | sort | xargs cat | sha1sum | cut -c1-16)
if [[ ! -f $seven/ready ]]; then
  rm -rf .build/mac-7z; mkdir -p "$seven"
  find Sources/C7z \( -name '*.c' -o -name '*.cpp' \) | nice xargs -P 6 -I{} bash -c 'f=$1; std=; [[ $f == *.cpp ]] && std="-std=gnu++17 -nostdinc++ -isystem $3/usr/include/c++/v1"
    clang -target x86_64-apple-macosx14.0 -isysroot "$3" $std -O1 -w -DNDEBUG -D_REENTRANT -c "$f" -o "$2/$(tr / _ <<<"$f").o"' _ {} "$seven" "$sdk"
  touch "$seven/ready"
fi
core=$PWD/.build/mac-core/$(cat check-mac.sh Sources/TandemCore/*.swift | sha1sum | cut -c1-16)
( if [[ ! -f $core/core.o ]]; then
    rm -rf .build/mac-core; mkdir -p "$core"
    swiftc "${flags[@]}" -parse-as-library -wmo -emit-module -emit-module-path "$core/TandemCore.swiftmodule" -module-name TandemCore -emit-object -o "$core/part.o" Sources/TandemCore/*.swift
    mv "$core/part.o" "$core/core.o"
  fi
  cp "$core"/* "$W/"
  swiftc "${flags[@]}" -I "$W" -wmo -emit-object -module-name devicecheck DeviceCheck/main.swift Sources/Tandem/AudioConvert.swift Sources/Tandem/MediaWork.swift -o "$W/main.o"
  "$kit/toolset/bin/ld64.lld" -arch x86_64 -platform_version macos 14.0 26.0 -syslibroot "$stubs" -L "$res/macosx" -L "$stubs/usr/lib/swift" -rpath /usr/lib/swift \
     -lSystem -lobjc -lz -framework AudioToolbox -framework AVFoundation -framework CoreMedia -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers -framework CoreAudio -framework CoreFoundation -framework Foundation "$W/main.o" "$W/core.o" "$seven"/*.o -lc++ -o "$W/devicecheck" 2>&1 | grep -v warning || true
  swiftc "${flags[@]}" -I "$W" -wmo -emit-object -module-name tandemdev Dev/Sources/tandem-dev/main.swift -o "$W/dev.o"
  "$kit/toolset/bin/ld64.lld" -arch x86_64 -platform_version macos 14.0 26.0 -syslibroot "$stubs" -L "$res/macosx" -L "$stubs/usr/lib/swift" -rpath /usr/lib/swift \
     -lSystem -lobjc -lz -lc++ -framework CoreFoundation -framework Foundation "$W/dev.o" "$W/core.o" "$seven"/*.o -o "$W/tandem-dev" 2>&1 | grep -v warning || true ) & build=$!
python3 tests/audio.py make "$W/in"
[[ -z ${1:-} ]] || find "$W/in" -type f ! -name "*$1*" -delete
wait $build
vm=(-o BatchMode=yes -o ConnectTimeout=8 -i ~/.local/share/wsml/runtime/config/guest/id_ed25519)
[[ -n ${1:-} ]] || bash tests/mac-archives.sh make "$W/in-arc"
mkdir -p "$W/in-arc"
(cd "$W" && tar cf - in in-arc devicecheck tandem-dev) | ssh "${vm[@]}" -p 2222 wsm@127.0.0.1 'rm -rf /tmp/tandem-check; mkdir -p /tmp/tandem-check/out; cd /tmp/tandem-check; tar xf -'
timeout 150 ssh "${vm[@]}" -p 2222 wsm@127.0.0.1 'cd /tmp/tandem-check && ./devicecheck in out' | tee "$W/log"; ! grep -q ^FAIL "$W/log" || media=bad
[[ -n ${1:-} ]] || ssh "${vm[@]}" -p 2222 wsm@127.0.0.1 'cd /tmp/tandem-check && bash in-arc/run.sh ./tandem-dev in-arc out/arc'
ssh "${vm[@]}" -p 2222 wsm@127.0.0.1 'cd /tmp/tandem-check/out && tar cf - . ; rm -rf /tmp/tandem-check' | tar xf - -C "$W/out"
[[ -n ${1:-} ]] || { mv "$W/out/arc" "$W/arc"; bash tests/mac-archives.sh check "$W/in-arc" "$W/arc" || media=bad; }
[[ -n ${1:-} ]] || python3 tests/audio.py check "$W/in" "$W/out" Dev/.build/release/tandem-dev
[[ -z ${media:-} ]] || { echo "Pictures, videos or archives failed"; exit 1; }

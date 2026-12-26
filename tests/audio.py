#!/usr/bin/env python3
"""make <dir>: sounds in many formats. check <in> <out> <tandem-dev>: compares conversions with ffmpeg."""
import subprocess, sys, os, json
from concurrent.futures import ThreadPoolExecutor
def sh(*a): return subprocess.run(a, capture_output=True, check=True).stdout
N = "anoisesrc=d=2:c=pink:r={r}:a=0.6:s={s}"
def src(r, ch): return ["-f", "lavfi", "-i", "aevalsrc=" + "|".join(f"0.4*sin(2*PI*{220*(i+1)}*t)+0.3*(random({i})-0.5)" for i in range(ch)) + f":s={r}:d=2" + (":c=5.1" if ch == 6 else "")]
TAGS = ["-metadata", "title=Tëst 日本", "-metadata", "artist=The Band", "-metadata", "album=LP", "-metadata", "track=3/12", "-metadata", "date=2024", "-metadata", "genre=Rock", "-metadata", "comment=hey"]
FILES = {"cd.flac": (44100, 2, ["-sample_fmt", "s16"]), "hi.flac": (96000, 2, ["-sample_fmt", "s32", "-bits_per_raw_sample", "24"]), "six.flac": (48000, 6, ["-sample_fmt", "s16"]), "mono.wav": (22050, 1, ["-c:a", "pcm_s16le"]),
  "w24.wav": (48000, 2, ["-c:a", "pcm_s24le"]), "w32.wav": (48000, 2, ["-c:a", "pcm_s32le"]), "f32.wav": (48000, 2, ["-c:a", "pcm_f32le"]), "u8.wav": (11025, 1, ["-c:a", "pcm_u8"]), "a24.aiff": (44100, 2, ["-c:a", "pcm_s24be", "-write_id3v2", "1"]),
  "al16.m4a": (44100, 2, ["-c:a", "alac", "-sample_fmt", "s16p"]), "al24.m4a": (88200, 2, ["-c:a", "alac", "-sample_fmt", "s32p", "-bits_per_raw_sample", "24"]), "song.mp3": (44100, 2, ["-b:a", "192k"]), "song.m4a": (44100, 2, ["-c:a", "aac", "-movflags", "+faststart"])}
def make(d):
    def one(x):
        n, (r, c, o) = x; sh("ffmpeg", "-v", "error", "-y", *src(r, c), *o, *TAGS, f"{d}/{n}")
        if n in ("cd.flac", "song.mp3"):   # with a cover
            sh("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=red:s=64x64:d=0.1", "-frames:v", "1", f"{d}/{n}.jpg")
            t = f"{d}/t-{n}"; sh("ffmpeg", "-v", "error", "-y", "-i", f"{d}/{n}", "-i", f"{d}/{n}.jpg", "-map", "0:a", "-map", "1:v", "-c", "copy", "-disposition:v", "attached_pic", t); os.replace(t, f"{d}/{n}"); os.remove(f"{d}/{n}.jpg")
    with ThreadPoolExecutor(6) as ex: list(ex.map(one, FILES.items()))
    sh("magick", "-size", "120x80", "gradient:red-blue", "-set", "exif:Make", "X", f"{d}/pic.jpg"); sh("magick", "-size", "90x130", "plasma:", f"{d}/pic.png")
    v = ["-f", "lavfi", "-i", "testsrc=d=2:s=320x240", "-f", "lavfi", "-i", "sine=d=2", "-pix_fmt", "yuv420p", "-c:v", "libx264", "-c:a", "aac", "-metadata", "title=Old"]
    sh("ffmpeg", "-v", "error", *v, f"{d}/film.mp4"); sh("ffmpeg", "-v", "error", *v, f"{d}/film.mov")
def pcm(p, fmt): return sh("ffmpeg", "-v", "error", "-i", p, "-map", "0:a", "-f", "hash", "-hash", "md5", "-c:a", fmt, "-").strip()
def probe(p): return json.loads(sh("ffprobe", "-v", "error", "-show_format", "-show_streams", "-of", "json", p))
def check(i, o, tool):
    bad = 0
    def one(n):
        s = n.rsplit(".", 2)[0]; k = n.rsplit(".", 2)[1]; a, b = f"{i}/{s}", f"{o}/{n}"; msg = []
        pa, pb = probe(a), probe(b); sa = [x for x in pa["streams"] if x["codec_type"] == "audio"][0]; sb = [x for x in pb["streams"] if x["codec_type"] == "audio"][0]
        if not s.startswith("song") and k != "aac":
            f = "pcm_f32le" if s == "f32.wav" else "pcm_s32le"
            if pcm(a, f) != pcm(b, f): msg.append("SAMPLES DIFFER")
            if (sa["sample_rate"], sa["channels"]) != (sb["sample_rate"], sb["channels"]): msg.append("rate/channels differ")
            if str(sa.get("channel_layout")).replace("(side)", "") != str(sb.get("channel_layout")).replace("(side)", "") and sa["channels"] > 2: msg.append(f"layout {sa.get('channel_layout')} -> {sb.get('channel_layout')}")
        t = subprocess.run([tool, "tags", a], capture_output=True, text=True).stdout; u = subprocess.run([tool, "tags", b], capture_output=True, text=True).stdout
        if k != "caf" and t != u: msg.append(f"tags {t!r} -> {u!r}")
        g = {x.lower(): v for x, v in {**pb["format"].get("tags", {}), **sb.get("tags", {})}.items()}
        if k in ("flac", "alac", "wav", "aiff", "aac") and "artist=" in t and (g.get("title") != "Tëst 日本" or g.get("artist") != "The Band" or not str(g.get("track", "")).startswith("3")): msg.append(f"ffprobe sees {g}")
        if s in ("cd.flac", "song.mp3") and k in ("flac", "alac") and not any(x["codec_type"] == "video" for x in pb["streams"]): msg.append("no cover")
        if b.endswith(".flac") and subprocess.run(["flac", "-ts", b], capture_output=True).returncode: msg.append("flac -t fails")
        return n, msg
    with ThreadPoolExecutor(6) as ex:
        r = list(ex.map(one, sorted(x for x in os.listdir(o) if x != 'extra')))
    for n, m in r:
        if m: bad = 1; print("FAIL", n, "; ".join(m))
    print(f"{sum(not m for _, m in r)} of {len(r)} conversions check out"); sys.exit(bad or len(r) < 73)
make(sys.argv[2]) if sys.argv[1] == "make" else check(*sys.argv[2:5])

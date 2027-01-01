#!/usr/bin/env python3
"""Checks Tandem's PDF work with qpdf (pikepdf), poppler and rendered pages. Usage: pdf.py <tandem-dev>"""
import sys, os, subprocess, tempfile, io, hashlib, traceback
from concurrent.futures import ThreadPoolExecutor
import pikepdf
from pikepdf import Name, String, Array, Dictionary
from reportlab.pdfgen import canvas
HERE = os.path.dirname(os.path.abspath(__file__)); T = os.path.abspath(sys.argv[1]); W = tempfile.mkdtemp(); os.chdir(W)

KEEP = []
def Open(p, **k): d = pikepdf.open(p, **k); KEEP.append(d); return d   # objects die with their document
def run(*a, fail=False, env=None):
    r = subprocess.run([T, *map(str, a)], capture_output=True, text=True, timeout=40, env={**os.environ, **(env or {})})
    assert (r.returncode != 0) == fail, f"{a}: exit {r.returncode} {r.stderr[-300:]}"
    return r.stderr if fail else r.stdout
def sh(*a): return subprocess.run(list(map(str, a)), capture_output=True, text=True, check=True).stdout
def valid(p, pw=""):
    with pikepdf.open(p, password=pw) as d: probs = [x for x in (d.check_pdf_syntax() if hasattr(d, 'check_pdf_syntax') else d.check())]
    assert not probs, f"{p}: {probs[:3]}"
def pages(p, pw=""):
    n = int([l for l in sh("pdfinfo", "-upw", pw, p).splitlines() if l.startswith("Pages:")][0].split()[1])
    t = sh("pdftotext", "-upw", pw, "-layout", p, "-").split("\f")[:n]
    return [" ".join(x.split()) for x in t]
def shot(p, page=1, pw=""):
    d = tempfile.mkdtemp(dir=W); subprocess.run(["pdftoppm", "-upw", pw, "-r", "40", "-f", str(page), "-l", str(page), p, d + "/x"], check=True, capture_output=True)
    return open(d + "/" + os.listdir(d)[0], "rb").read()
def pixel(p, x, y, page=1):   # points from the top left, as seen
    b = shot(p, page); head = b.split(b"\n", 3); w = int(head[1].split()[0]); i = int(y * 40 / 72) * w + int(x * 40 / 72); return tuple(head[3][i * 3:i * 3 + 3])
def make(name, n, word, marks=True, links=False):
    c = canvas.Canvas(name, pagesize=(400, 600)); c.setTitle(word + " títle"); c.setAuthor("A (b) \\ c")
    for i in range(1, n + 1):
        c.setFont("Helvetica", 20); c.drawString(60, 400, f"{word} {i}"); c.setFillColorRGB(0, .5, i / n); c.rect(100, 100, 80 + i * 5, 50, fill=1); c.setFillColorRGB(0, 0, 0)
        c.bookmarkPage(f"p{i}")
        if marks: c.addOutlineEntry(f"Part {i}", f"p{i}", 0 if i % 2 else 1)
        if links: c.linkRect("", f"p{n + 1 - i}", (60, 300, 200, 330))
        c.showPage()
    c.save()
def form(name):
    c = canvas.Canvas(name, pagesize=(400, 600)); f = c.acroForm
    f.textfield(name="who", x=50, y=500, width=200, height=24, tooltip="Your name"); f.checkbox(name="agree", x=50, y=450, size=20, buttonStyle="check")
    f.radio(name="size", value="S", x=50, y=400, size=20, selected=False); f.radio(name="size", value="L", x=90, y=400, size=20, selected=False)
    f.choice(name="color", options=["Red", "Green"], value="Red", x=50, y=350, width=100, height=20); c.showPage(); c.drawString(50, 50, "second"); c.showPage(); c.save()

make("a.pdf", 9, "Alpha", links=True); make("b.pdf", 4, "Beta"); form("f.pdf"); form("f2.pdf")
with pikepdf.open("a.pdf") as d: d.save("a-os.pdf", object_stream_mode=pikepdf.ObjectStreamMode.generate, compress_streams=True)
for r, (k, e) in {"rc40": (2, dict(aes=False, metadata=False)), "rc128": (3, dict(aes=False, metadata=False)), "aes128": (4, {}), "aes256": (6, {})}.items():
    with pikepdf.open("a.pdf") as d: d.save(f"a-{r}.pdf", encryption=pikepdf.Encryption(user="us", owner="ow", R=k, allow=pikepdf.Permissions(modify_assembly=True), **e), object_stream_mode=pikepdf.ObjectStreamMode.generate if k > 3 else pikepdf.ObjectStreamMode.preserve)
A = lambda *n: [f"Alpha {i}" for i in n]; B = lambda *n: [f"Beta {i}" for i in n]

def cat():
    for spec, want in [("1-3", A(1, 2, 3)), ("3-1 9", A(3, 2, 1, 9)), ("end-8", A(9, 8)), ("r2-end", A(8, 9)), ("1-endeven", A(2, 4, 6, 8)), ("odd", A(1, 3, 5, 7, 9)),
                       ("1-end~3-7", A(1, 2, 8, 9)), ("B1-2 A5 B", B(1, 2) + A(5) + B(1, 2, 3, 4)), ("2 2 2", A(2, 2, 2))]:
        o = f"cat-{hashlib.md5(spec.encode()).hexdigest()}.pdf"; run("cat", o, spec, "a.pdf", "b.pdf"); valid(o); assert pages(o) == want, (spec, pages(o))
    for bad in ["10", "x", "C1", "1-", "0", "1-3foo", "r10"]: run("cat", "bad.pdf", bad, "a.pdf", "b.pdf", fail=True)
def objstm(): run("cat", "os.pdf", "2-3", "a-os.pdf"); valid("os.pdf"); assert pages("os.pdf") == A(2, 3); assert shot("os.pdf") == shot("a.pdf", 2)
def small():
    run("cat", "one.pdf", "1", "a.pdf"); d = Open("one.pdf")
    assert sum(1 for o in d.objects if isinstance(o, Dictionary) and o.get("/Type") == "/Page") == 1, "other pages came along"
def turn():
    run("cat", "t.pdf", "1east 2south 3left 1-2", "a.pdf"); d = Open("t.pdf"); assert [int(p.get("/Rotate", 0)) for p in d.pages] == [90, 180, 270, 0, 0]; run("cat", "t2.pdf", "1east", "t.pdf"); assert int(Open("t2.pdf").pages[0].Rotate) == 180
def shuffle(): run("shuffle", "s.pdf", "A1-4 B4-1", "a.pdf", "b.pdf"); assert pages("s.pdf") == [x for i in range(4) for x in (A(i + 1) + B(4 - i))]
def links():
    run("cat", "l.pdf", "9 1 5", "a.pdf"); d = Open("l.pdf"); go = lambda i: d.pages[i].Annots[0]
    def tgt(i):
        a = go(i); return (a.get("/Dest") if "/Dest" in a else a.A.D)[0]
    assert tgt(0).objgen == d.pages[1].objgen and tgt(1).objgen == d.pages[0].objgen and tgt(2).objgen == d.pages[2].objgen
def marks():
    run("cat", "m.pdf", "B A1-3", "a.pdf", "b.pdf", env={"TITLES": "1"}); valid("m.pdf"); r = run("report", "m.pdf")
    got = [(l.split(": ")[1]) for l in r.splitlines() if l.startswith(("BookmarkTitle", "BookmarkPageNumber"))]; assert got[:6] == ["a.pdf", "5", "Part 1", "5", "Part 2", "6"], got
    d = Open("m.pdf"); assert len(d.open_outline().root) == 2
def resave():
    for m in ["keep", "compress", "uncompress"]:
        run("resave", f"r-{m}.pdf", "a.pdf", m); valid(f"r-{m}.pdf"); assert pages(f"r-{m}.pdf") == A(*range(1, 10)); assert shot(f"r-{m}.pdf", 4) == shot("a.pdf", 4)
    assert b"(Alpha 4) Tj" in open("r-uncompress.pdf", "rb").read(); assert os.path.getsize("r-compress.pdf") < os.path.getsize("r-keep.pdf")
    assert Open("r-keep.pdf").docinfo.Title == "Alpha títle"
def unlock():
    for k in ["rc40", "rc128", "aes128", "aes256"]:
        for pw in ["ow", "us"]: run("resave", f"u-{k}.pdf", f"a-{k}.pdf@{pw}"); valid(f"u-{k}.pdf"); assert pages(f"u-{k}.pdf") == A(*range(1, 10)); assert "títle" in run("report", f"u-{k}.pdf")
        run("resave", "no.pdf", f"a-{k}.pdf@bad", fail=True); run("resave", "no.pdf", f"a-{k}.pdf", fail=True)
def protect():
    run("protect", "p.pdf", "a.pdf", "öpen", "owner", "limited"); valid("p.pdf", "öpen"); valid("p.pdf", "owner")
    d = Open("p.pdf", password="öpen"); assert d.encryption.R == 6 and not d.allow.modify_other and d.allow.extract and d.allow.print_lowres and not d.allow.modify_form
    assert pages("p.pdf", "öpen") == A(*range(1, 10)); assert shot("p.pdf", 3, "öpen") == shot("a.pdf", 3)
    run("cat", "no.pdf", "1", "p.pdf@öpen", fail=True); run("cat", "ok.pdf", "1", "p.pdf@owner"); valid("ok.pdf")
    run("protect", "no.pdf", "a.pdf", "x", "-", "limited", fail=True)
def burst():
    os.mkdir("bu"); run("burst", "bu", "a.pdf", 4); assert sorted(os.listdir("bu")) == ["pages 1-4.pdf", "pages 5-8.pdf", "page 9.pdf"] or len(os.listdir("bu")) == 3; os.mkdir("bm"); run("burst", "bm", "a.pdf", "marks"); assert len(os.listdir("bm")) == 5; [valid("bm/" + x) for x in os.listdir("bm")]
def stamp():
    c = canvas.Canvas("st.pdf", pagesize=(200, 300)); c.setFillColorRGB(1, 0, 0); c.rect(0, 0, 40, 40, fill=1, stroke=0); c.drawString(80, 200, "STAMP"); c.showPage(); c.setFillColorRGB(0, 1, 0); c.rect(0, 0, 40, 40, fill=1, stroke=0); c.showPage(); c.save()
    run("stamp", "s1.pdf", "a.pdf", "st.pdf"); valid("s1.pdf"); assert all("STAMP" in p for p in pages("s1.pdf")); assert pixel("s1.pdf", 40, 560) == (255, 0, 0)
    run("stamp", "s2.pdf", "a.pdf", "st.pdf", "each"); assert pixel("s2.pdf", 40, 560, 1) == (255, 0, 0) and pixel("s2.pdf", 40, 560, 5) == (0, 255, 0)
    for r in ["east", "south", "west"]:
        run("cat", f"r{r}.pdf", "1" + r, "a.pdf"); run("background", f"s{r}.pdf", f"r{r}.pdf", "st.pdf"); valid(f"s{r}.pdf")
        x, y = (40, 560) if r == "south" else (190, 385); assert pixel(f"s{r}.pdf", x, y) == (255, 0, 0), (r, pixel(f"s{r}.pdf", x, y))
def sheets():
    def box(p, n=0): return [round(float(x)) for x in Open(p).pages[n].MediaBox][2:]
    def at(p, page=1):   # where each word starts, from the top left
        import re; return {m[2]: (float(m[0]), float(m[1])) for m in re.findall(r'xMin="([\d.]+)" yMin="([\d.]+)"[^>]*>(\w+)<', sh("pdftotext", "-bbox", "-f", page, "-l", page, p, "-"))}
    run("sheets", "n2.pdf", "a.pdf", 2, "letter", "automatic"); valid("n2.pdf"); p = pages("n2.pdf"); assert len(p) == 5 and box("n2.pdf") == [792, 612], (p, box("n2.pdf")); w = at("n2.pdf"); assert w["1"][0] < 396 < w["2"][0] and abs(w["1"][1] - w["2"][1]) < 1, w
    assert [x for s in p for x in s.split() if x != "Alpha"] == [str(i) for i in range(1, 10)]
    run("sheets", "n4.pdf", "a.pdf", 4, "a4", "automatic", "border"); valid("n4.pdf"); assert len(pages("n4.pdf")) == 3 and box("n4.pdf") == [595, 842]; w = at("n4.pdf"); assert w["1"][1] == w["2"][1] < w["3"][1] and w["1"][0] == w["3"][0] < w["2"][0], w
    run("sheets", "nd.pdf", "a.pdf", 4, "a4", "portrait", "down"); w = at("nd.pdf"); assert w["1"][0] == w["2"][0] < w["3"][0] and w["1"][1] == w["3"][1] < w["2"][1], w
    run("sheets", "nl.pdf", "a.pdf", 2, "letter", "portrait"); assert box("nl.pdf") == [612, 792]
    run("sheets", "nr.pdf", "a.pdf", 2, "letter", "automatic", "-", "9 1 9"); assert pages("nr.pdf") == ["Alpha 9 Alpha 1", "Alpha 9"]
    for n in [1, 3, 6, 8, 9, 12, 16]: run("sheets", f"n{n}.pdf", "a.pdf", n, "legal", "automatic"); valid(f"n{n}.pdf"); assert len(pages(f"n{n}.pdf")) == -(-9 // n), n
    with Open("n2.pdf").open_outline() as o: assert o.root, "bookmarks are gone"
    assert os.path.getsize("n2.pdf") < os.path.getsize("a.pdf") * 2 and len([1 for x in Open("n2.pdf").objects if isinstance(x, Dictionary) and x.get("/Type") == "/Page"]) == 5, "old pages came along"
    # Same size paper and no margin must look exactly like the page; turned pages must stand upright.
    c = canvas.Canvas("lt.pdf", pagesize=(612, 792)); c.setFillColorRGB(1, 0, 0); c.rect(0, 752, 80, 40, fill=1, stroke=0); c.drawString(200, 300, "Hello"); c.linkURL("https://example.com", (200, 290, 260, 320)); c.showPage(); c.save()
    run("sheets", "l1.pdf", "lt.pdf", 1, "letter", "automatic", "edge"); valid("l1.pdf"); assert shot("l1.pdf") == shot("lt.pdf"); a = Open("l1.pdf").pages[0].Annots; assert str(a[0].A.URI) == "https://example.com" and abs(float(a[0].Rect[0]) - 200) < .1
    for r in ["east", "south", "west"]:
        run("cat", f"l{r}.pdf", "1" + r, "lt.pdf"); run("sheets", f"m{r}.pdf", f"l{r}.pdf", 1, "letter", "automatic", "edge"); assert shot(f"m{r}.pdf") == shot(f"l{r}.pdf"), r
        run("sheets", f"k{r}.pdf", "lt.pdf", 1, "letter", "automatic", "edge", "1" + r); assert shot(f"k{r}.pdf") == shot(f"l{r}.pdf"), r
    run("crop", "lc.pdf", "lt.pdf", "20,10,0,0"); run("sheets", "lc2.pdf", "lc.pdf", 2, "letter", "automatic"); valid("lc2.pdf")
    run("fill", "nf.pdf", "f.pdf", "keep", "who=Zoe Smith"); run("sheets", "nf2.pdf", "nf.pdf", 2, "letter", "automatic"); valid("nf2.pdf"); assert "Zoe Smith" in pages("nf2.pdf")[0] and "second" in pages("nf2.pdf")[0]
    for x in ["a-os.pdf", "a-aes256.pdf@ow", "a-rc128.pdf@ow"]: run("sheets", "ne.pdf", x, 4, "letter", "automatic"); valid("ne.pdf"); assert "Alpha 1" in pages("ne.pdf")[0]
    with pikepdf.open("a.pdf") as d:
        for n, ok in [("yes", True), ("no", False)]: d.save(f"pr-{n}.pdf", encryption=pikepdf.Encryption(user="us", owner="ow", R=6, allow=pikepdf.Permissions(extract=False, modify_assembly=False, modify_other=False, modify_annotation=False, modify_form=False, print_lowres=ok, print_highres=ok)))
    run("print", "p0.pdf", "pr-yes.pdf@us", 0, "letter", "automatic"); assert pages("p0.pdf") == A(*range(1, 10)); run("print", "p2.pdf", "pr-yes.pdf@us", 2, "letter", "automatic"); assert len(pages("p2.pdf")) == 5
    run("print", "p3.pdf", "a.pdf", 0, "letter", "automatic", "-", "2-3"); assert pages("p3.pdf") == A(2, 3)
    run("print", "no.pdf", "pr-no.pdf@us", 2, "letter", "automatic", fail=True); run("print", "ok2.pdf", "pr-no.pdf@ow", 2, "letter", "automatic"); run("sheets", "no.pdf", "pr-yes.pdf@us", 2, "letter", "automatic", fail=True)
def words(p, page=1):
    import re, html; return [(html.unescape(m[2]), float(m[0]), float(m[1])) for m in re.findall(r'xMin="([-\d.]+)" yMin="([-\d.]+)"[^>]*>([^<]+)</word', sh("pdftotext", "-bbox", "-f", page, "-l", page, p, "-"))]
def others(a, b, skip):   # words that weren't touched must not move
    x, y = [sorted(w for w in words(p) if not any(k in w[0] for k in skip)) for p in (a, b)]; assert len(x) == len(y), (x, y)
    for m, n in zip(x, y): assert m[0] == n[0] and abs(m[1] - n[1]) < .3 and abs(m[2] - n[2]) < .3, (m, n)
def retext():
    from reportlab.pdfbase import pdfmetrics; from reportlab.pdfbase.ttfonts import TTFont
    c = canvas.Canvas("t.pdf", pagesize=(400, 600)); c.setFont("Times-Roman", 14); c.drawString(50, 500, "Dear Anna, the price is 250 euro."); c.drawString(50, 480, "Second line stays (here)."); c.setFont("Helvetica-Bold", 12); c.drawString(300, 480, "Right column")
    t = c.beginText(50, 440); t.setFont("Helvetica", 11); t.setWordSpace(3); t.setCharSpace(.5); t.textOut("Mixed "); t.setFont("Helvetica-Bold", 11); t.textOut("bold words "); t.setFont("Helvetica", 11); t.textOut("and after"); c.drawText(t)
    c.saveState(); c.translate(200, 300); c.rotate(90); c.drawString(0, 0, "Turned text"); c.restoreState(); c.showPage(); c.save()
    got = [l.split("|")[-1] for l in run("lines", "t.pdf").splitlines()]; assert sorted(got) == sorted(["Dear Anna, the price is 250 euro.", "Second line stays (here).", "Right column", "Mixed bold words and after", "Turned text"]), got
    run("retext", "t1.pdf", "t.pdf", 1, "Anna", "Maximilian"); valid("t1.pdf"); p = pages("t1.pdf")[0]; assert "Dear Maximilian, the price is 250 euro." in p and "Anna" not in p, p; others("t.pdf", "t1.pdf", ["Anna", "Max", "the", "price", "is", "250", "euro"])
    run("retext", "t2.pdf", "t.pdf", 1, "bold", "very (strong)"); p = pages("t2.pdf")[0]; assert "Mixed very (strong) words and after" in p, p; f = sh("pdffonts", "t2.pdf"); assert f.count("Helvetica-Bold") == 1, f
    run("retext", "t3.pdf", "t.pdf", 1, "Turned text", "New"); assert "New" in pages("t3.pdf")[0] and "Turned" not in pages("t3.pdf")[0]; others("t.pdf", "t3.pdf", ["Turned", "text", "New"])
    run("retext", "t4.pdf", "t.pdf", 1, "Second line stays (here).", ""); assert "Second" not in pages("t4.pdf")[0]; others("t.pdf", "t4.pdf", ["Second", "line", "stays", "here"])
    run("retext", "no.pdf", "t.pdf", 1, "Anna", "日本", fail=True)
    run("resave", "t1u.pdf", "t1.pdf", "uncompress"); assert b"Anna" not in open("t1u.pdf", "rb").read()
    # An embedded font with only the letters that were used.
    pdfmetrics.registerFont(TTFont("Lib", "/usr/share/fonts/liberation/LiberationSerif-Italic.ttf")); c = canvas.Canvas("e.pdf", pagesize=(400, 600)); c.setFont("Lib", 16); c.drawString(50, 500, "Invoice Żółć 1234 total"); c.drawString(50, 470, "Next line"); c.showPage(); c.save()
    run("retext", "e1.pdf", "e.pdf", 1, "1234", "4321"); valid("e1.pdf"); assert "Invoice Żółć 4321 total" in pages("e1.pdf")[0] and "Times" not in sh("pdffonts", "e1.pdf")
    c = canvas.Canvas("ex.pdf", pagesize=(400, 600)); c.setFont("Lib", 16); c.drawString(50, 500, "Invoice Żółć 1239 total"); c.drawString(50, 470, "Next line"); c.showPage(); c.save()
    run("retext", "e2.pdf", "e.pdf", 1, "1234", "1239"); valid("e2.pdf"); assert shot("e2.pdf") == shot("ex.pdf"), "a letter of the embedded font is missing"
    run("retext", "e3.pdf", "e.pdf", 1, "1234", "café"); valid("e3.pdf"); assert "Invoice Żółć café total" in pages("e3.pdf")[0] and "Times-Italic" in sh("pdffonts", "e3.pdf")
    subprocess.run(["gs", "-q", "-dBATCH", "-dNOPAUSE", "-sDEVICE=pdfwrite", "-sOutputFile=g.pdf", "t.pdf"], check=True); run("retext", "g1.pdf", "g.pdf", 1, "price", "rice"); valid("g1.pdf"); assert "the rice is 250" in pages("g1.pdf")[0]
    for r in ["east", "south", "west"]:   # boxes follow turned pages
        run("cat", f"t{r}.pdf", "1" + r, "t.pdf"); w, h = (600, 400) if r != "south" else (400, 600)
        for l in run("lines", f"t{r}.pdf").splitlines(): x, y, a, b = map(int, l.split("|")[1:5]); assert 0 <= x and x + a <= w and 0 <= y and y + b <= h, l
    x, y, a, b = [list(map(int, l.split("|")[1:5])) for l in run("lines", "t.pdf").splitlines() if "Anna" in l][0]; assert abs(x - 50) < 2 and 85 <= y <= 92 and 100 < y + b < 106 and abs(a - pdfmetrics.stringWidth("Dear Anna, the price is 250 euro.", "Times-Roman", 14)) < 2, (x, y, a, b)
def restyle():
    import re
    from reportlab.pdfbase import pdfmetrics; from reportlab.pdfbase.ttfonts import TTFont
    FD = os.path.join(HERE, "../Sources/Tandem/Fonts/"); LIB = "/usr/share/fonts/liberation/"; car = FD + "Carlito-Regular.ttf"
    def box(p, w): return [tuple(map(float, m)) for *m, t in re.findall(r'xMin="([-\d.]+)" yMin="([-\d.]+)" xMax="([-\d.]+)" yMax="([-\d.]+)">([^<]+)</word', sh("pdftotext", "-bbox", p, "-")) if t == w][0]
    c = canvas.Canvas("s.pdf", pagesize=(400, 600)); c.line(150, 498, 250, 498); c.setFont("Helvetica", 12); c.drawCentredString(200, 500, "Bob"); c.setFont("Times-Roman", 12); c.drawString(50, 400, "Name: Anna signed here"); c.drawString(50, 300, "Last line"); c.showPage(); c.save()
    o = box("s.pdf", "Bob"); mid = lambda b: (b[0] + b[2]) / 2; near = lambda a, b: abs(a - b) < .15
    def do(out, *a): run("restyle", out, "s.pdf", 1, *a); valid(out); return out
    b = box(do("s1.pdf", "Bob", "Bartholomew", "center", 0, 0, "line", "-", "-"), "Bartholomew"); assert near(mid(b), mid(o)) and near(b[1], o[1]), (b, o)
    b = box(do("s2.pdf", "Bob", "Bartholomew", "end", 0, 0, "line", "-", "-"), "Bartholomew"); assert near(b[2], o[2])
    b = box(do("s3.pdf", "Bob", "Bartholomew", "start", -2.5, 1, "line", "-", "-"), "Bartholomew"); assert near(b[0], o[0] - 15) and near(b[1], o[1] - 6), (b, o)
    b = box(do("s4.pdf", "Bob", "Bob", "center", 3, -1, "line", "-", "-"), "Bob"); assert near(b[0], o[0] + 18) and near(b[1], o[1] + 6); others("s.pdf", "s4.pdf", ["Bob"])
    # Only the changed word moves; the line around it stays.
    a = box("s.pdf", "Anna"); b = box(do("s5.pdf", "Anna", "Annabel", "center", 0, 0, "words", "-", "-"), "Annabel"); assert near(mid(a), mid(b)); others("s.pdf", "s5.pdf", ["Anna"])
    do("s6.pdf", "Anna", "Annabel", "start", 1, 0, "line", "-", "-"); assert near(box("s6.pdf", "Name:")[0], 56); others("s.pdf", "s6.pdf", ["Name", "Anna", "signed", "here"])
    # Another font must look exactly as if the PDF had been made with it.
    pdfmetrics.registerFont(TTFont("Car", car))
    c = canvas.Canvas("sx.pdf", pagesize=(400, 600)); c.line(150, 498, 250, 498); c.setFont("Car", 12); c.drawCentredString(200, 500, "Żaneta Öz"); c.setFont("Times-Roman", 12); c.drawString(50, 400, "Name: Anna signed here"); c.drawString(50, 300, "Last line"); c.showPage(); c.save()
    do("s7.pdf", "Bob", "Żaneta Öz", "center", 0, 0, "line", car, "-"); x, y = shot("s7.pdf"), shot("sx.pdf"); d = sum(abs(i - j) > 40 for i, j in zip(x, y)); assert d < 12, d; assert "Żaneta Öz" in pages("s7.pdf")[0]
    f = [l for l in sh("pdffonts", "s7.pdf").splitlines() if "Carlito" in l][0].split(); assert "yes yes yes" in " ".join(f), f; assert os.path.getsize("s7.pdf") < 40000, os.path.getsize("s7.pdf")
    do("s8.pdf", "Bob", "Борис", "center", 0, 0, "line", "-", LIB + "LiberationSans-Regular.ttf"); assert "Борис" in pages("s8.pdf")[0] and "Liberation" in sh("pdffonts", "s8.pdf")
    run("restyle", "no.pdf", "s.pdf", 1, "Bob", "日本", "start", 0, 0, "line", car, "-", fail=True)
    # The result can be changed again.
    run("restyle", "s9.pdf", "s7.pdf", 1, "Żaneta Öz", "Öz Żan", "center", 0, 0, "line", "-", "-"); valid("s9.pdf"); assert "Öz Żan" in pages("s9.pdf")[0] and near(mid(box("s7.pdf", "Żaneta")[:2] + box("s7.pdf", "Öz")[2:]), mid(box("s9.pdf", "Öz")[:2] + box("s9.pdf", "Żan")[2:]))
    fonts = [LIB + f"Liberation{x}-{y}.ttf" for x in ["Sans", "Serif", "Mono"] for y in ["Regular", "Bold", "Italic"]] + [FD + f"{x}-Regular.ttf" for x in ["Carlito", "Caladea"]]
    first = lambda w: run("closest", "s.pdf", 1, w, *fonts).split()[0]; assert first("Bob") == "LiberationSans-Regular" and first("Anna") == "LiberationSerif-Regular", (first("Bob"), first("Anna"))
    run("closest", "s7.pdf", 1, "Żaneta", *fonts).split()[0] == "Carlito-Regular"
def redact():
    d = tempfile.mkdtemp(dir=W); subprocess.run(["pdftoppm", "-jpeg", "-r", "100", "-f", "1", "-l", "1", "ff.pdf" if os.path.exists("ff.pdf") else "f.pdf", d + "/x"], check=True); j = d + "/" + os.listdir(d)[0]
    run("fill", "rf.pdf", "f.pdf", "keep", "who=Topsecret"); run("redact", "rd.pdf", "rf.pdf", 1, j, 556, 833); valid("rd.pdf"); p = pages("rd.pdf"); assert p[0] == "" and p[1] == "second", p
    run("resave", "rdu.pdf", "rd.pdf", "uncompress"); b = open("rdu.pdf", "rb").read(); assert b"Topsecret" not in b and b"AcroForm" not in b and b"Topsecret".decode().encode("utf-16-be") not in b
    run("redact", "ra.pdf", "a.pdf", 3, j, 556, 833); valid("ra.pdf"); p = pages("ra.pdf"); assert p[2] == "" and p[3] == "Alpha 4"; run("resave", "rau.pdf", "ra.pdf", "uncompress"); b = open("rau.pdf", "rb").read(); assert b"Alpha 3" not in b and b"Alpha 4" in b
def text():
    run("text", "n.pdf", "a.pdf", "Page {page} of {pages}", "bottom", 11, 1); valid("n.pdf"); assert pages("n.pdf")[3] == "Alpha 4 Page 4 of 9"
    run("text", "w.pdf", "a.pdf", "CONFIDENTIAL é", "diagonal", 50, .3); valid("w.pdf"); assert shot("w.pdf") != shot("a.pdf"); run("text", "x.pdf", "a.pdf", "日本", "top", 9, 1, fail=True)
def image():
    run("image", "i.pdf", "a.pdf"); valid("i.pdf"); r, g, b = pixel("i.pdf", 100, 80); assert r == 255 and 120 < g < 135; assert pixel("i.pdf", 100, 110) == (255, 255, 255)
    run("cat", "ie.pdf", "1east", "a.pdf"); run("image", "ie2.pdf", "ie.pdf"); assert pixel("ie2.pdf", 100, 80)[0] == 255 and 120 < pixel("ie2.pdf", 100, 80)[1] < 135
def crop(): run("crop", "c.pdf", "a.pdf", "10,20,30,40"); valid("c.pdf"); assert [float(x) for x in Open("c.pdf").pages[0].CropBox] == [10, 40, 370, 580]; run("crop", "no.pdf", "a.pdf", "200,0,200,0", fail=True)
def info():
    run("info", "in.pdf", "a.pdf", "Title=Neu 日本", "Author=", "Custom=x"); d = Open("in.pdf").docinfo; assert d.Title == "Neu 日本" and "/Author" not in d and d["/Custom"] == "x"
    open("u.txt", "w").write("InfoKey: Subject\nInfoValue: S\nBookmarkBegin\nBookmarkTitle: Eins\nBookmarkLevel: 1\nBookmarkPageNumber: 3\nBookmarkBegin\nBookmarkTitle: Zwei ä\nBookmarkLevel: 2\nBookmarkPageNumber: 4\n")
    run("update", "up.pdf", "a.pdf", "u.txt"); valid("up.pdf"); r = run("report", "up.pdf"); assert "BookmarkTitle: Zwei ä\nBookmarkLevel: 2\nBookmarkPageNumber: 4" in r and "Part 1" not in r and "InfoValue: S" in r
def attach():
    open("ä n.txt", "w").write("hello"); open("b.bin", "wb").write(os.urandom(5000)); run("attach", "at.pdf", "a.pdf", "ä n.txt", "b.bin"); valid("at.pdf")
    d = Open("at.pdf"); assert {k: v.get_file().read_bytes() for k, v in d.attachments.items()}["b.bin"] == open("b.bin", "rb").read(); os.mkdir("ad"); out = run("attachments", "ad", "at.pdf"); assert "ä n.txt 5" in out and open("ad/ä n.txt").read() == "hello"
    run("unattach", "at2.pdf", "at.pdf", "b.bin"); assert len(Open("at2.pdf").attachments) == 1; run("attach", "at3.pdf", "at2.pdf", "b.bin"); assert len(Open("at3.pdf").attachments) == 2
def forms():
    o = run("fields", "f.pdf"); assert "who|text||[]|0" in o and 'size|radio|' in o and 'color|choice|Red|["Red", "Green"]|0' in o, o
    run("fill", "ff.pdf", "f.pdf", "keep", "who=Zoë Smith", "agree=Yes", "size=L", "color=Green"); valid("ff.pdf"); o = run("fields", "ff.pdf"); assert "who|text|Zoë Smith" in o and "agree|checkbox|Yes" in o and "size|radio|L" in o and "color|choice|Green" in o, o
    assert "Zoë Smith" in pages("ff.pdf")[0]; run("fill", "no.pdf", "f.pdf", "keep", "size=XL", fail=True)
    run("fill", "fl.pdf", "f.pdf", "flat", "who=Zoë Smith", "agree=Yes", "size=L", "color=Green"); valid("fl.pdf"); d = Open("fl.pdf"); assert "/AcroForm" not in d.Root and "/Annots" not in d.pages[0]; assert "Zoë Smith" in pages("fl.pdf")[0]
    a, b = shot("fl.pdf"), shot("ff.pdf"); assert sum(x != y for x, y in zip(a, b)) < len(a) * .004, "flattened page looks different"
    run("fdf", "x.fdf", "ff.pdf"); run("fillfdf", "fx.pdf", "f.pdf", "x.fdf"); assert run("fields", "fx.pdf") == run("fields", "ff.pdf")
    run("cat", "fm.pdf", "A B", "ff.pdf", "f2.pdf"); valid("fm.pdf"); o = run("fields", "fm.pdf"); assert "who|text|Zoë Smith|[]|0" in o and "who 2|text||[]|2" in o, o
    run("cat", "f0.pdf", "2", "ff.pdf"); assert run("fields", "f0.pdf") == ""
def broken():
    d = open("a.pdf", "rb").read(); i = d.rfind(b"startxref"); open("b1.pdf", "wb").write(d[:i] + b"startxref\n12345\n%%EOF"); open("b2.pdf", "wb").write(d[:d.rfind(b"xref\n0")]); open("b3.pdf", "wb").write(b"junk\n" + d)
    open("b4.pdf", "wb").write(d.replace(b"\nendobj", b"\n \nendobj", 5)); o = open("a-os.pdf", "rb").read(); open("b5.pdf", "wb").write(o[:o.rfind(b"startxref")])
    for x in ["b1", "b2", "b3", "b4", "b5"]: run("resave", x + "r.pdf", x + ".pdf"); valid(x + "r.pdf"); assert pages(x + "r.pdf") == A(*range(1, 10)), x
    open("z.pdf", "wb").write(b"%PDF-1.4\n" + os.urandom(9000)); run("resave", "no.pdf", "z.pdf", fail=True)
def fuzz():
    import random; rnd = random.Random(4); src = [open(x, "rb").read() for x in ["a.pdf", "a-os.pdf", "f.pdf"]]
    def one(k):
        d = bytearray(src[k % 3]); [d.__setitem__(rnd.randrange(len(d)), rnd.randrange(256)) for _ in range(30)]; p = f"fz{k}.pdf"; open(p, "wb").write(d)
        r = subprocess.run([T, "resave", p + ".o", p], capture_output=True, timeout=30); assert r.returncode in (0, 1), f"crash {r.returncode} on {p}"
    with ThreadPoolExecutor(4) as ex: list(ex.map(one, range(240)))

bad = 0
def go(t):
    try: t(); return f"ok   {t.__name__}"
    except Exception as e: return f"FAIL {t.__name__}: {type(e).__name__} {e}\n     line {traceback.extract_tb(e.__traceback__)[1].lineno}"
with ThreadPoolExecutor(6) as ex:
    for r in ex.map(go, [cat, objstm, small, turn, shuffle, links, marks, resave, unlock, protect, burst, stamp, sheets, retext, restyle, redact, text, image, crop, info, attach, forms, broken, fuzz]):
        print(r); bad |= r.startswith("FAIL")
print("files:", W); sys.exit(bad)

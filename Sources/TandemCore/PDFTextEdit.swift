import Foundation

/// A line of text on a page. The box is measured from the top left of the page as it is seen.
public struct PDFTextLine: Identifiable, Hashable, Sendable { public let id: Int; public let text: String; public let x, y, width, height: Double; public let style: PDFTextStyle }

/// What becomes of a line of text.
public struct PDFTextChange: Sendable {
    /// Where longer or shorter text goes, compared with the old text.
    public enum Anchor: String, CaseIterable, Sendable { case start, center, end }
    public var text: String, anchor: Anchor
    /// Extra shift in characters of the original size: one is half the font size, about the width of a digit.
    public var right, up: Double
    /// Moves the whole line, or only the changed words while everything else stays.
    public var wholeLine: Bool
    /// A font to use instead of the line's own.
    public var font: PDFFontFile?
    /// For letters that the line's own font doesn't have.
    public var spare: PDFFontFile?
    public init(_ text: String, anchor: Anchor = .start, right: Double = 0, up: Double = 0, wholeLine: Bool = true, font: PDFFontFile? = nil, spare: PDFFontFile? = nil) {
        self.text = text; self.anchor = anchor; self.right = right; self.up = up; self.wholeLine = wholeLine; self.font = font; self.spare = spare
    }
}

/// A page drawn as a picture: JPEG data and its size in pixels.
public struct PDFPagePicture: Sendable {
    public var jpeg: Data, width: Int, height: Int
    public init(jpeg: Data, width: Int, height: Int) { self.jpeg = jpeg; self.width = width; self.height = height }
}

extension PDFTools {
    /// The lines of text that can be changed. Text inside placed drawings and hidden text of scans isn't included.
    public static func textLines(_ f: PDFFile, page: Int) throws -> [PDFTextLine] {
        guard f.pages.indices.contains(page) else { return [] }
        let d = f.pages[page].dict, m = PDFMatrix.upright(f.box(d), f.rotation(of: page)), b = f.box(d), h = f.rotation(of: page) % 180 == 90 ? b.width : b.height
        return try PageText(d) { f.resolve($0) }.lines.enumerated().map { i, l in
            let c = l.corners.map { m.apply($0.0, $0.1) }, x = c.map(\.0), y = c.map { h - $0.1 }
            return PDFTextLine(id: i, text: l.text, x: x.min()!, y: y.min()!, width: x.max()! - x.min()!, height: y.max()! - y.min()!, style: l.style)
        }
    }
    /// Changes lines of text (by their id) in the page itself. The old words are gone from the file, not covered.
    /// New letters use the line's own font when it has them, otherwise the spare font or a standard one.
    public static func replaceText(_ f: PDFFile, page: Int, _ changes: [Int: String], control: JobControl? = nil) throws -> Data { try changeText(f, page: page, changes.mapValues { PDFTextChange($0) }, control: control) }
    public static func changeText(_ f: PDFFile, page: Int, _ changes: [Int: PDFTextChange], control: JobControl? = nil) throws -> Data {
        try check(f)
        guard f.pages.indices.contains(page) else { throw TandemError("That page doesn't exist.") }
        let (out, nums) = PDFOutput.whole(f), n = nums[page]
        let text = try PageText(out.objects[n].dict ?? [:]) { out.deref($0) }
        var standard: [String: String] = [:], files: [(file: PDFFontFile, name: String, object: Int)] = []
        let (content, used) = try text.replacing(changes) { f in
            switch f {
            case .standard(let base):
                if let k = standard[base] { return k }
                let k = out.addResource(page: n, "Font", .ref(out.add(.dict(["Type": .name("Font"), "Subtype": .name("Type1"), "BaseFont": .name(base), "Encoding": .name("WinAnsiEncoding")]))))
                standard[base] = k; return k
            case .file(let file):
                if let x = files.first(where: { $0.file === file }) { return x.name }
                let o = out.add(.null), k = out.addResource(page: n, "Font", .ref(o))
                files.append((file, k, o)); return k
            }
        }
        for x in files { if let u = used[x.name] { out.objects[x.object] = try x.file.embed(u, in: out) } }
        var d = out.objects[n].dict ?? [:]
        d["Contents"] = .ref(out.add(.stream(PDFStream(["Filter": .name("FlateDecode")], try Zlib.deflated(content)))))
        out.objects[n] = .dict(d)
        // The reading-aid copy of the text would still have the old words.
        var c = out.objects[out.root].dict!; c["StructTreeRoot"] = nil; c["MarkInfo"] = nil; out.objects[out.root] = .dict(c)
        return try out.data(control: control)
    }
    /// Replaces pages by pictures, so nothing that was under a black box stays in the file: no text, pictures, notes or fields.
    /// Form fields become part of the page everywhere, because their values are stored outside the pages.
    public static func redact(_ f: PDFFile, _ pictures: [Int: PDFPagePicture], control: JobControl? = nil) throws -> Data {
        try check(f)
        let (out, nums) = PDFOutput.whole(f)
        drawNotes(out, nums.indices.filter { pictures[$0] == nil }.map { nums[$0] })
        for (i, p) in pictures {
            guard nums.indices.contains(i), !p.jpeg.isEmpty, p.width > 0, p.height > 0 else { throw TandemError("The page couldn't be drawn.") }
            let (b, turn) = out.pageBox(nums[i]), w = turn % 180 == 90 ? b.height : b.width, h = turn % 180 == 90 ? b.width : b.height
            let image = out.add(.stream(PDFStream(["Type": .name("XObject"), "Subtype": .name("Image"), "Width": .int(p.width), "Height": .int(p.height), "ColorSpace": .name("DeviceRGB"), "BitsPerComponent": .int(8), "Filter": .name("DCTDecode")], p.jpeg)))
            let draw = out.add(.stream(PDFStream([:], Data("q \(PDFMatrix(a: w, d: h).text) cm /Im Do Q".utf8))))
            var d: [String: PDFObj] = ["Type": .name("Page"), "MediaBox": PDFBox(0, 0, w, h).obj, "Resources": .dict(["XObject": .dict(["Im": .ref(image)])]), "Contents": .ref(draw)]
            d["Parent"] = out.objects[nums[i]].dict?["Parent"]
            out.objects[nums[i]] = .dict(d)
        }
        var c = out.objects[out.root].dict!; for k in ["AcroForm", "StructTreeRoot", "MarkInfo", "Threads", "PieceInfo"] { c[k] = nil }; out.objects[out.root] = .dict(c)
        return try out.data(control: control)
    }
}

/// What text editing needs to know about a font.
private final class TextFont {
    var wide = false, text: [Int: String] = [:], widths: [Int: Double] = [:], usual = 0.0, unit = 0.001
    var codes: [Character: Int] = [:]
    var isType3 = false, isUsable = true, substitute = "Helvetica", name = "", bold = false, italic = false
    func style(_ size: Double) -> PDFTextStyle {
        let w = codes.filter { $0.key.isLetter || $0.key.isNumber }.mapValues { width($0) * unit * 1000 }.filter { $0.value > 0 }
        return PDFTextStyle(font: name, size: size, bold: bold, italic: italic, serif: substitute.hasPrefix("Times"), fixed: substitute.hasPrefix("Courier"), widths: w)
    }
    private var open = true, mapped = Set<Int>()

    init(_ d: [String: PDFObj], _ r: (PDFObj?) -> PDFObj) {
        let kind = r(d["Subtype"]).name ?? "", name = r(d["BaseFont"]).name ?? ""
        var info = d
        if kind == "Type0" {
            wide = true
            info = r(r(d["DescendantFonts"]).array?.first).dict ?? [:]
            isUsable = r(d["Encoding"]).name == "Identity-H"
            usual = r(info["DW"]).number ?? 1000
            let w = r(info["W"]).array ?? []; var i = 0
            while i + 1 < w.count {
                guard let first = r(w[i]).int else { break }
                if let a = r(w[i + 1]).array { for (k, x) in a.enumerated() { widths[first + k] = r(x).number ?? 0 }; i += 2 }
                else if i + 2 < w.count, let last = r(w[i + 1]).int, let x = r(w[i + 2]).number, last >= first, last < 65536 { for k in first...last { widths[k] = x }; i += 3 } else { break }
            }
        } else if let w = r(d["Widths"]).array {
            let first = r(d["FirstChar"]).int ?? 0
            for (i, x) in w.enumerated() { widths[first + i] = r(x).number ?? 0 }
        }
        let about = r(info["FontDescriptor"]).dict ?? [:], flags = r(about["Flags"]).int ?? 0, low = name.lowercased()
        if !wide { usual = r(about["MissingWidth"]).number ?? 0 }
        let bold = ["bold", "black", "heavy", "cmb"].contains { low.contains($0) } || flags & 1 << 18 != 0, italic = flags & 64 != 0 || low.contains("italic") || low.contains("oblique")
        self.name = name; self.bold = bold; self.italic = italic
        if flags & 1 != 0 || low.contains("courier") || low.contains("mono") { substitute = "Courier" + (bold || italic ? "-" : "") + (bold ? "Bold" : "") + (italic ? "Oblique" : "") }
        else if flags & 2 != 0 || ["times", "serif", "roman", "georgia", "garamond", "cambria", "cmr", "caladea", "palatino", "baskerville", "charter", "minion", "bookman", "century"].contains(where: { low.contains($0) }) && !low.contains("sans") { substitute = bold ? (italic ? "Times-BoldItalic" : "Times-Bold") : italic ? "Times-Italic" : "Times-Roman" }
        else { substitute = "Helvetica" + (bold || italic ? "-" : "") + (bold ? "Bold" : "") + (italic ? "Oblique" : "") }
        let embedded = ["FontFile", "FontFile2", "FontFile3"].contains { about[$0] != nil }
        if kind == "Type3" { isType3 = true; unit = abs(PDFMatrix(r(d["FontMatrix"]).array?.map(r))?.a ?? 0.001) }
        if !wide {
            if widths.isEmpty { for c in 0..<256 { widths[c] = TextFont.width(substitute, c) } }
            // Code to letter, from the named encoding and its changes.
            let e = r(d["Encoding"]), base = e.name ?? r(e.dict?["BaseEncoding"]).name
            let table = base == "WinAnsiEncoding" ? PDFFontData.winAnsi : base == "MacRomanEncoding" ? PDFFontData.macRoman : embedded && flags & 4 != 0 || isType3 || low.contains("symbol") || low.contains("dingbat") ? [] : PDFFontData.standard
            for (c, u) in table.enumerated() where u > 0 { if let s = Unicode.Scalar(u) { text[c] = String(Character(s)) } }
            var c = 0
            for x in r(e.dict?["Differences"]).array ?? [] { let x = r(x); if let n = x.int { c = n } else if let g = x.name { text[c] = TextFont.letter(g); c += 1 } }
        }
        if case .stream(let s) = r(d["ToUnicode"]), let m = try? PDFFilters.decode(s, resolve: r), m.left.isEmpty {
            for (c, t) in TextFont.map(m.data) where !t.isEmpty && t != "\0" { text[c] = t; mapped.insert(c) }
        }
        let part = name.dropFirst(6).first == "+"
        open = !embedded && !isType3 && !wide || embedded && !part && !wide || part && !wide && widths.values.contains(0)
    }
    /// Embedded fonts often contain only the letters that were used, so others must not be counted on.
    func learn(_ seen: Set<Int>) {
        for (c, t) in text where t.count == 1 && (seen.contains(c) || width(c) > 0 && (open || mapped.contains(c))) {
            if let old = codes[t.first!], seen.contains(old) || !seen.contains(c) && old < c { continue }
            codes[t.first!] = c
        }
    }
    func width(_ c: Int) -> Double { widths[c] ?? usual }

    static func width(_ font: String, _ c: Int) -> Double {
        if font.hasPrefix("Courier") { return 600 }
        let k = font.hasPrefix("Helvetica") ? (font.contains("Bold") ? "Helvetica-Bold" : "Helvetica") : font
        return Double(PDFFontData.widths[k]?[c] ?? 556)
    }
    private static func letter(_ g: String) -> String? {
        if let u = PDFFontData.glyphs[g] { return Unicode.Scalar(u).map { String(Character($0)) } }
        switch g { case "ff": return "ff"; case "fi": return "fi"; case "fl": return "fl"; case "ffi": return "ffi"; case "ffl": return "ffl"; default: break }
        if g.hasPrefix("uni"), g.count >= 7, let u = UInt32(g.dropFirst(3).prefix(4), radix: 16) { return Unicode.Scalar(u).map { String(Character($0)) } }
        if g.hasPrefix("u"), let u = UInt32(g.dropFirst(), radix: 16) { return Unicode.Scalar(u).map { String(Character($0)) } }
        if let dot = g.firstIndex(of: "."), dot != g.startIndex { return letter(String(g[..<dot])) }
        return nil
    }
    private static func map(_ d: Data) -> [Int: String] {
        var out: [Int: String] = [:]
        func code(_ s: Data) -> Int { s.prefix(4).reduce(0) { $0 << 8 | Int($1) } }
        func letters(_ s: Data, _ add: Int = 0) -> String {
            var u = stride(from: 0, to: s.count - 1, by: 2).map { UInt16(s[s.startIndex + $0]) << 8 | UInt16(s[s.startIndex + $0 + 1]) }
            if s.count == 1 { u = [UInt16(s.first!)] }
            if let l = u.last { u[u.count - 1] = l &+ UInt16(truncatingIfNeeded: add) }
            return String(decoding: u, as: UTF16.self)
        }
        d.withUnsafeBytes { raw in
            var l = PDFLexer(raw.bindMemory(to: UInt8.self)), args: [PDFObj] = []
            while true {
                l.skipSpace(); let at = l.p
                switch l.token() {
                case .end: return
                case .word(let w):
                    if w == "endbfchar" { for i in stride(from: 0, to: args.count - 1, by: 2) { if let c = args[i].string, let t = args[i + 1].string { out[code(c)] = letters(t) } } }
                    if w == "endbfrange" {
                        for i in stride(from: 0, to: args.count - 2, by: 3) {
                            guard let a = args[i].string.map(code), let b = args[i + 1].string.map(code), b >= a, b - a < 65536 else { continue }
                            if let t = args[i + 2].string { for k in 0...(b - a) { out[a + k] = letters(t, k) } } else if let t = args[i + 2].array { for (k, x) in t.enumerated() where k <= b - a { if let s = x.string { out[a + k] = letters(s) } } }
                        }
                    }
                    args = []
                default: l.p = at; if let v = l.value() { args.append(v) }
                }
            }
        }
        return out
    }
}

/// Reads where a page's text is, and rewrites parts of it.
private final class PageText {
    struct Glyph { let code: Int; let text: String; let start, advance: Double }   // along the line, in points from the show's start
    /// One operator that shows text.
    struct Show {
        let range: Range<Int>, prefix: String, font: TextFont, fontName: String
        let size, spacing, wordSpacing, scale: Double
        let x, y: Double, along, up: (Double, Double), stretch, tall, rise, height: Double   // stretch: points per unit of text space
        var glyphs: [Glyph], advance: Double, aids: [Int]
        /// How far a glyph moves, in points.
        func step(_ width: Double, space: Bool) -> Double { (width * abs(size) + (size < 0 ? -1 : 1) * (spacing + (space ? wordSpacing : 0))) * scale * stretch }
    }
    struct Letter { let show: Int, glyph: Int?, text: String, x0, x1: Double }   // without a glyph: a gap that reads as a space
    struct Line { var letters: [Letter], text: String, corners: [(Double, Double)], style: PDFTextStyle }

    private var content = Data()
    private var shows: [Show] = []
    private var aids: [(range: Range<Int>, tag: String, id: Int?)] = []
    private(set) var lines: [Line] = []

    init(_ page: [String: PDFObj], _ r: @escaping (PDFObj?) -> PDFObj) throws {
        let c = r(page["Contents"])
        for o in c.array ?? [c] {
            guard case .stream(let s) = r(o) else { continue }
            let x = try PDFFilters.decode(s, resolve: r)
            guard x.left.isEmpty else { throw TandemError("The text of this page can't be read.") }
            content.append(x.data); content.append(10)
        }
        read(r(r(page["Resources"]).dict?["Font"]).dict ?? [:], r)
        group()
    }

    private func read(_ fonts: [String: PDFObj], _ r: (PDFObj?) -> PDFObj) {
        struct State { var ctm = PDFMatrix(), font: TextFont?, name = "", size = 0.0, tc = 0.0, tw = 0.0, tz = 1.0, tl = 0.0, rise = 0.0, mode = 0 }
        var s = State(), stack: [State] = [], tm = PDFMatrix(), lm = PDFMatrix(), known: [String: TextFont] = [:], seen: [String: Set<Int>] = [:], open: [Int?] = []
        content.withUnsafeBytes { raw in
            let d = raw.bindMemory(to: UInt8.self)
            var l = PDFLexer(d), args: [PDFObj] = [], from: Int?
            func n(_ i: Int) -> Double { args.indices.contains(i) ? args[i].number ?? 0 : 0 }
            func next(_ x: Double, _ y: Double) { lm = PDFMatrix(e: x, f: y) * lm; tm = lm }
            func show(_ items: [PDFObj], _ prefix: String, _ range: Range<Int>) {
                guard let f = s.font, s.size != 0, s.tz != 0 else { return }
                let m = PDFMatrix(e: 0, f: s.rise) * tm * s.ctm, stretch = hypot(m.a, m.b), sign = s.size * s.tz < 0 ? -1.0 : 1, tall = hypot(m.c, m.d)
                guard stretch > 1e-9, tall > 1e-9 else { return }
                var glyphs: [Glyph] = [], x = 0.0
                let z = abs(s.size) * stretch * abs(s.tz)
                for i in items {
                    if let k = i.number { x -= k / 1000 * z; continue }
                    guard let bytes = i.string.map([UInt8].init) else { continue }
                    for k in stride(from: 0, to: bytes.count, by: f.wide ? 2 : 1) {
                        let c = f.wide ? Int(bytes[k]) << 8 | Int(k + 1 < bytes.count ? bytes[k + 1] : 0) : Int(bytes[k])
                        let a = f.width(c) * f.unit * z + sign * (s.tc + (c == 32 && !f.wide ? s.tw : 0)) * s.tz * stretch
                        glyphs.append(Glyph(code: c, text: f.text[c] ?? "\u{FFFD}", start: x, advance: a)); x += a
                        seen[s.name, default: []].insert(c)
                    }
                }
                if !glyphs.isEmpty, s.mode != 3, f.isUsable {
                    let high = f.isType3 ? (glyphs.map(\.advance).max() ?? 1) * 1.4 : abs(s.size) * tall
                    shows.append(Show(range: range, prefix: prefix, font: f, fontName: s.name, size: s.size, spacing: s.tc, wordSpacing: s.tw, scale: s.tz, x: m.e, y: m.f, along: (m.a / stretch * sign, m.b / stretch * sign),
                                      up: (m.c / tall * (s.size < 0 ? -1 : 1), m.d / tall * (s.size < 0 ? -1 : 1)), stretch: stretch, tall: tall, rise: s.rise, height: high, glyphs: glyphs, advance: x, aids: open.compactMap { $0 }))
                }
                tm = PDFMatrix(e: x / stretch * sign) * tm
            }
            while true {
                l.skipSpace(); let at = l.p
                let t = l.token()
                if case .end = t { break }
                guard case .word(let w) = t else { l.p = at; if from == nil { from = at }; if let v = l.value() { args.append(v) }; if args.count > 600 { args.removeFirst(300) }; continue }
                let range = (from ?? at)..<l.p
                switch w {
                case "q": stack.append(s)
                case "Q": if let o = stack.popLast() { s = o }
                case "cm": if let m = PDFMatrix(args) { s.ctm = m * s.ctm }
                case "BT": tm = PDFMatrix(); lm = tm
                case "Tf":
                    if args.count == 2, let k = args[0].name {
                        if known[k] == nil, let d = r(fonts[k]).dict { known[k] = TextFont(d, r) }
                        s.font = known[k]; s.name = k; s.size = n(1)
                    }
                case "Tc": s.tc = n(0)
                case "Tw": s.tw = n(0)
                case "Tz": s.tz = n(0) / 100
                case "TL": s.tl = n(0)
                case "Ts": s.rise = n(0)
                case "Tr": s.mode = Int(n(0))
                case "Td": next(n(0), n(1))
                case "TD": s.tl = -n(1); next(n(0), n(1))
                case "Tm": if let m = PDFMatrix(args) { tm = m; lm = m }
                case "T*": next(0, -s.tl)
                case "Tj": show(args, "", range)
                case "TJ": show(args.first?.array ?? [], "", range)
                case "'": next(0, -s.tl); show(args, "T* ", range)
                case "\"":
                    s.tw = n(0); s.tc = n(1); next(0, -s.tl)
                    show(Array(args.dropFirst(2)), "\(PDFWriterSyntax.number(s.tw)) Tw \(PDFWriterSyntax.number(s.tc)) Tc T* ", range)
                case "BMC": open.append(nil)
                case "BDC":
                    if let p = args.last?.dict, p["ActualText"] != nil || p["Alt"] != nil || p["E"] != nil { aids.append((range, args.first?.name ?? "Span", p["MCID"]?.int)); open.append(aids.count - 1) } else { open.append(nil) }
                case "EMC": _ = open.popLast()
                case "BI":
                    scan: while true { switch l.token() { case .end: break scan; case .word("ID"): break scan; default: continue } }
                    l.p += 1
                    while l.p + 1 < d.count, !(d[l.p] == 69 && d[l.p + 1] == 73 && PDFLexer.isSpace(d[l.p - 1]) && (l.p + 2 >= d.count || PDFLexer.isSpace(d[l.p + 2]))) { l.p += 1 }
                    l.p = min(d.count, l.p + 2)
                default: break
                }
                args = []; from = nil
            }
        }
        for (k, f) in known { f.learn(seen[k] ?? []) }
    }

    /// Puts neighbours on the same baseline together.
    private func group() {
        struct Row { var along: (Double, Double), level, height: Double, shows: [(at: Double, show: Int)] }
        var rows: [Row] = []
        for (i, s) in shows.enumerated() {
            let at = s.x * s.along.0 + s.y * s.along.1, level = -s.x * s.along.1 + s.y * s.along.0
            if let k = rows.lastIndex(where: { $0.along.0 * s.along.0 + $0.along.1 * s.along.1 > 0.9999 && abs($0.level - level) < 0.15 * min($0.height, s.height) }) { rows[k].shows.append((at, i)); rows[k].height = max(rows[k].height, s.height) }
            else { rows.append(Row(along: s.along, level: level, height: s.height, shows: [(at, i)])) }
        }
        for row in rows {
            var cur: [Letter] = [], end = 0.0
            func close() {
                while let l = cur.last, l.text == " " { cur.removeLast() }; while let l = cur.first, l.text == " " { cur.removeFirst() }
                guard let a = cur.first, let b = cur.last else { return }
                let s = shows[a.show], from = a.x0 - (s.x * s.along.0 + s.y * s.along.1), to = b.x1 - (s.x * s.along.0 + s.y * s.along.1), h = cur.map { shows[$0.show].height }.max()!
                let corners = [(from, -0.24), (to, -0.24), (from, 0.86), (to, 0.86)].map { x, y in (s.x + s.along.0 * x + s.up.0 * y * h, s.y + s.along.1 * x + s.up.1 * y * h) }
                // The font of most of the line.
                let main = Dictionary(cur.map { ($0.show, 1) }, uniquingKeysWith: +).max { ($0.value, -$0.key) < ($1.value, -$1.key) }!.key
                lines.append(Line(letters: cur, text: cur.map(\.text).joined(), corners: corners, style: shows[main].font.style(shows[main].height))); cur = []
            }
            for (at, i) in row.shows.sorted(by: { ($0.at, $0.show) < ($1.at, $1.show) }) {
                let s = shows[i]
                for (k, g) in s.glyphs.enumerated() {
                    let x = at + g.start, gap = x - end
                    if !cur.isEmpty {
                        if gap > 1.3 * s.height || gap < -0.5 * s.height { close() }   // another column, or text drawn twice
                        else if gap > 0.17 * s.height, cur.last?.text != " ", g.text != " " { cur.append(Letter(show: i, glyph: nil, text: " ", x0: end, x1: x)) }
                    }
                    cur.append(Letter(show: i, glyph: k, text: g.text == "\u{A0}" ? " " : g.text, x0: x, x1: x + g.advance)); end = x + g.advance
                }
            }
            close()
        }
        // Reading order for most pages: from the top, then from the left.
        lines.sort { let a = $0.corners[0], b = $1.corners[0]; return abs(a.1 - b.1) > 1 ? a.1 > b.1 : a.0 < b.0 }
    }

    enum FontUse { case standard(String), file(PDFFontFile) }
    private enum Piece { case glyph(Int), other(font: String, code: Int, wide: Bool), gap }
    private struct Placed { let piece: Piece; var at: Double; let advance: Double; var lift = 0.0 }   // advance: what the viewer moves

    /// The page's content with lines changed, and the letters used from font files. `resource` names a font on the page.
    func replacing(_ changes: [Int: PDFTextChange], resource: (FontUse) -> String) throws -> (Data, [String: [Int: String]]) {
        var result: [(Range<Int>, String)] = [], gone = Set<Int>(), done = Set<Int>(), used: [String: [Int: String]] = [:]
        for (id, change) in changes.sorted(by: { $0.key < $1.key }) {
            guard lines.indices.contains(id) else { throw TandemError("That text is no longer there.") }
            for (i, placed) in try layOut(lines[id], change, resource, &used) {
                // Two lines can share an operator only when columns are set in one go.
                guard done.insert(i).inserted else { throw TandemError("These two texts belong together. Change them one after the other.") }
                result.append((shows[i].range, write(shows[i], placed))); gone.formUnion(shows[i].aids)
            }
        }
        // Read-aloud texts would still say the old words.
        for a in gone { result.append((aids[a].range, aids[a].id.map { "/\(aids[a].tag) <</MCID \($0)>> BDC" } ?? "/\(aids[a].tag) BMC")) }
        var out = Data(), at = 0
        for (r, t) in result.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) { out.append(content[at..<r.lowerBound]); out.append(t.latin1Data); at = r.upperBound }
        out.append(content[at...])
        return (out, used)
    }

    private func origin(_ s: Show) -> Double { s.x * s.along.0 + s.y * s.along.1 }

    /// Only the part that differs is exchanged, so bold words and the like stay as they are. What follows moves along.
    private func layOut(_ line: Line, _ change: PDFTextChange, _ resource: (FontUse) -> String, _ used: inout [String: [Int: String]]) throws -> [Int: [Placed]] {
        let old = line.letters, new = Array(change.text.replacingOccurrences(of: "\n", with: " "))
        var i = 0, j = old.count, a = 0, b = new.count
        func same(_ t: String, _ at: Int) -> Bool { let c = Array(t); return at >= 0 && at + c.count <= new.count && Array(new[at..<at + c.count]) == c }
        while i < old.count, same(old[i].text, a), a + old[i].text.count <= b { a += old[i].text.count; i += 1 }
        while j > i, b - old[j - 1].text.count >= a, same(old[j - 1].text, b - old[j - 1].text.count) { j -= 1; b -= old[j].text.count }
        let sameText = i == j && a == b, moves = change.right != 0 || change.up != 0
        if sameText, !moves, change.font == nil { return [:] }
        func widen() {   // to whole words
            while i > 0, old[i - 1].text != " ", a >= old[i - 1].text.count { i -= 1; a -= old[i].text.count }
            while j < old.count, old[j].text != " " { b += old[j].text.count; j += 1 }
        }
        let whole = change.wholeLine || sameText
        if change.font != nil { if whole { i = 0; j = old.count; a = 0; b = new.count } else { widen() } } else if !whole { widen() }

        func anchor() -> (letter: Letter, after: Bool)? {
            if let l = old[i..<j].first(where: { $0.glyph != nil }) { return (l, false) }
            if let l = old[..<i].last(where: { $0.glyph != nil }) { return (l, true) }
            return old[j...].first { $0.glyph != nil }.map { ($0, false) }
        }
        guard var spot = anchor() else { return [:] }
        var standard: String?, file = change.font
        func lacks(_ f: TextFont) -> Bool { new[a..<b].contains { $0 != " " && f.codes[$0] == nil } }
        if file == nil, lacks(shows[spot.letter.show].font) {
            // Whole words change font, not single letters.
            widen(); spot = anchor() ?? spot
            let f = shows[spot.letter.show].font
            if let spare = change.spare, spare.has(String(new[a..<b])) { file = spare }
            else if Helvetica.encode(String(new[a..<b])) != nil { standard = f.substitute }
            else { throw TandemError("This PDF's font doesn't have all of these letters. Choose another font.") }
        }
        let s = shows[spot.letter.show]
        if file != nil || standard != nil, s.font.isType3 { throw TandemError("This text uses a drawn font, so only letters that it already has can be used.") }
        if let file, !file.has(String(new[a..<b])) { throw TandemError("\(file.name) doesn't have all of these letters. Choose another font.") }
        let start = i < j ? old[i].x0 : i > 0 ? old[i - 1].x1 : old[0].x0
        var pieces: [Placed] = [], x = start
        let name = a == b ? nil : file.map { resource(.file($0)) } ?? standard.map { resource(.standard($0)) }
        for c in new[a..<b] {
            func put(_ p: Piece, _ w: Double) { pieces.append(Placed(piece: p, at: x, advance: w)); x += w }
            if let file, let name, let g = file.glyph(c) { used[name, default: [:]][g] = String(c); put(.other(font: name, code: g, wide: true), s.step(file.width(g) / 1000, space: false)); if c == " " { x += s.wordSpacing * s.scale * s.stretch } }   // viewers widen spaces only in simple fonts
            else if let standard, let name, let code = Helvetica.encode(String(c))?.first.map(Int.init) { put(.other(font: name, code: code, wide: false), s.step(TextFont.width(standard, code) / 1000, space: code == 32)) }
            else if file == nil, standard == nil, let code = s.font.codes[c] ?? (c == " " ? s.font.codes["\u{A0}"] : nil) { put(.glyph(code), s.step(s.font.width(code) * s.font.unit, space: code == 32 && !s.font.wide)) }
            else { put(.gap, 0.27 * s.height) }
        }
        // How much longer the text became decides where it goes.
        let before = i < j ? old[j - 1].x1 : start, next = j < old.count ? old[j].x0 : before
        let grown = whole ? x - next : x - before, one = line.style.size / 2
        let dx = change.right * one - (change.anchor == .start ? 0 : change.anchor == .center ? grown / 2 : grown), dy = change.up * one
        let shift = whole ? x - next : 0

        var touched = Set([spot.letter.show]); for l in (whole && (dx != 0 || dy != 0) ? old[0...] : old[i...]) where l.glyph != nil { touched.insert(l.show) }
        var out: [Int: [Placed]] = [:]
        for k in touched {
            let o = origin(shows[k])
            var moved: [Int: (gone: Bool, shift: Double, lift: Double)] = [:]
            for (n, l) in old.enumerated() where l.show == k { if let g = l.glyph { moved[g] = (n >= i && n < j, (n >= j ? shift : 0) + (whole ? dx : 0), whole ? dy : 0) } }
            var row: [Placed] = []
            func insert() { if k == spot.letter.show { row += pieces.map { Placed(piece: $0.piece, at: $0.at - o + dx, advance: $0.advance, lift: dy) } } }
            for (g, glyph) in shows[k].glyphs.enumerated() {
                let here = k == spot.letter.show && g == spot.letter.glyph
                if here, !spot.after { insert() }
                let c = moved[g] ?? (false, 0, 0)
                if !c.gone { row.append(Placed(piece: .glyph(glyph.code), at: glyph.start + c.shift, advance: glyph.advance, lift: c.lift)) }
                if here, spot.after { insert() }
            }
            out[k] = row
        }
        return out
    }

    /// Writes one operator again. It ends where the old one did, so later text stays in place.
    private func write(_ s: Show, _ row: [Placed]) -> String {
        var t = s.prefix, font = s.fontName, x = 0.0, lift = 0.0, items: [PDFObj] = [], bytes = Data()
        let z = abs(s.size) * s.stretch * abs(s.scale)
        func pack() { if !bytes.isEmpty { items.append(.string(bytes)); bytes = Data() } }
        func flush() { pack(); guard !items.isEmpty else { return }; var d = Data(); PDFWriterSyntax.write(.array(items), into: &d); t += d.latin1 + " TJ "; items = [] }
        func use(_ f: String, _ l: Double) {
            if l != lift { flush(); t += "\(PDFWriterSyntax.number(s.rise + l / s.tall * (s.size < 0 ? -1 : 1))) Ts "; lift = l }
            if f != font { flush(); var d = Data(); PDFWriterSyntax.write(.name(f), into: &d); t += "\(d.latin1) \(PDFWriterSyntax.number(s.size)) Tf "; font = f }
        }
        func go(_ to: Double) { if abs(to - x) > 0.0004 * z { pack(); items.append(.real((x - to) / z * 1000)); x = to } }
        for p in row {
            let code: Int, wide: Bool
            switch p.piece {
            case .gap: continue
            case .glyph(let c): use(s.fontName, p.lift); code = c; wide = s.font.wide
            case .other(let f, let c, let w): use(f, p.lift); code = c; wide = w
            }
            go(p.at); if wide { bytes.append(UInt8(code >> 8 & 255)) }; bytes.append(UInt8(code & 255)); x += p.advance
        }
        use(s.fontName, 0); go(s.advance); flush()
        return t
    }
}

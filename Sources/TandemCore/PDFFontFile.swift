import Foundation

/// How a line of text looks, to find a similar font.
public struct PDFTextStyle: Hashable, Sendable {
    public let font: String, size: Double, bold, italic, serif, fixed: Bool
    /// Widths of its letters, in thousandths of the size.
    let widths: [Character: Double]
    /// The font's name without style and subset marks.
    public var family: String {
        var s = font; if s.dropFirst(6).first == "+" { s = String(s.dropFirst(7)) }
        return s.split(whereSeparator: { "-,".contains($0) }).first.map(String.init) ?? s
    }
}

/// A TrueType font that can be put into a PDF, reduced to the letters that are used.
public final class PDFFontFile: @unchecked Sendable {
    public static let tables = ["cmap", "cvt ", "fpgm", "glyf", "head", "hhea", "hmtx", "loca", "maxp", "prep", "OS/2", "post"]
    public let name: String, bold, italic: Bool
    private let t: [String: [UInt8]]
    private var map: [UInt32: Int] = [:]
    private let em: Double, count: Int, metrics: Int, longLoca: Bool

    /// Nil when the font isn't TrueType or may not be embedded.
    public init?(name: String, bold: Bool, italic: Bool, tables: [String: Data]) {
        self.name = name.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }; self.bold = bold; self.italic = italic
        t = tables.mapValues { [UInt8]($0) }
        guard let head = t["head"], head.count >= 54, let hhea = t["hhea"], hhea.count >= 36, let maxp = t["maxp"], maxp.count >= 6, let hmtx = t["hmtx"], let loca = t["loca"], t["glyf"] != nil, t["cmap"] != nil else { return nil }
        if let o = t["OS/2"], o.count >= 10, o[9] & 15 == 2 { return nil }
        em = Double(Self.u16(head, 18)); count = Self.u16(maxp, 4); metrics = Self.u16(hhea, 34); longLoca = Self.u16(head, 50) == 1
        guard em > 0, count > 0, metrics > 0, hmtx.count >= metrics * 4, loca.count >= (count + 1) * (longLoca ? 4 : 2) else { return nil }
        readMap(); if map.isEmpty { return nil }
    }
    /// Reads a .ttf file.
    public convenience init?(name: String, bold: Bool = false, italic: Bool = false, data: Data) {
        let d = [UInt8](data); guard d.count > 12 else { return nil }
        var t: [String: Data] = [:]
        for i in 0..<Self.u16(d, 4) {
            let r = 12 + i * 16; guard r + 16 <= d.count else { return nil }
            let at = Self.u32(d, r + 8), n = Self.u32(d, r + 12); guard at + n <= d.count else { return nil }
            t[String(decoding: d[r..<r + 4], as: UTF8.self)] = Data(d[at..<at + n])
        }
        self.init(name: name, bold: bold, italic: italic, tables: t)
    }
    private static func u16(_ d: [UInt8], _ i: Int) -> Int { i >= 0 && i + 1 < d.count ? Int(d[i]) << 8 | Int(d[i + 1]) : 0 }
    private static func u32(_ d: [UInt8], _ i: Int) -> Int { u16(d, i) << 16 | u16(d, i + 2) }
    private static func s16(_ d: [UInt8], _ i: Int) -> Int { let v = u16(d, i); return v > 32767 ? v - 65536 : v }

    private func readMap() {
        let c = t["cmap"]!; var best = 0, at = 0
        for i in 0..<Self.u16(c, 2) {
            let platform = Self.u16(c, 4 + i * 8), kind = Self.u16(c, 6 + i * 8), o = Self.u32(c, 8 + i * 8), f = Self.u16(c, o)
            guard platform == 0 || platform == 3 && (kind == 1 || kind == 10), f == 4 || f == 12, f > best else { continue }
            best = f; at = o
        }
        if best == 12 {
            for g in 0..<min(Self.u32(c, at + 12), 100_000) {
                let r = at + 16 + g * 12, a = Self.u32(c, r), b = Self.u32(c, r + 4), s = Self.u32(c, r + 8)
                guard b >= a, b - a < 70_000 else { continue }
                for k in 0...(b - a) where s + k < count { map[UInt32(a + k)] = s + k }
            }
        } else if best == 4 {
            let n = Self.u16(c, at + 6) / 2
            for s in 0..<n {
                let end = Self.u16(c, at + 14 + s * 2), start = Self.u16(c, at + 16 + (n + s) * 2), delta = Self.u16(c, at + 16 + (2 * n + s) * 2), p = at + 16 + (3 * n + s) * 2, ro = Self.u16(c, p)
                guard end >= start else { continue }
                for u in start...end where u != 0xFFFF {
                    var g = ro == 0 ? u + delta : Self.u16(c, p + ro + (u - start) * 2); if ro != 0, g != 0 { g += delta }
                    g &= 0xFFFF; if g != 0, g < count { map[UInt32(u)] = g }
                }
            }
        }
    }
    func glyph(_ c: Character) -> Int? {
        let u = String(c).precomposedStringWithCanonicalMapping.unicodeScalars
        guard u.count == 1, let v = u.first?.value else { return nil }
        return map[v] ?? (v == 0xA0 ? map[32] : nil)
    }
    /// In thousandths of the size.
    func width(_ g: Int) -> Double { Double(Self.u16(t["hmtx"]!, min(g, metrics - 1) * 4)) * 1000 / em }
    public func has(_ text: String) -> Bool { text.allSatisfy { $0 == " " || glyph($0) != nil } }

    /// How different a text would look: mostly letter widths, which decide how well a word fits in.
    public func distance(to s: PDFTextStyle) -> Double {
        var sum = 0.0, n = 0.0
        for (c, w) in s.widths { if let g = glyph(c) { sum += abs(width(g) - w); n += 1 } else { sum += 200; n += 1 } }
        let serif = t["OS/2"].map { o in o.count > 42 && (o[32] == 2 && (2...10).contains(o[33]) || (1...5).contains(o[30]) || o[30] == 7) } ?? false
        let fixed = t["post"].map { Self.u32($0, 12) != 0 } ?? false
        var d = n > 0 ? sum / n : 100
        if serif != s.serif { d += 60 }; if fixed != s.fixed { d += 80 }; if bold != s.bold { d += 30 }; if italic != s.italic { d += 30 }
        let a = s.family.lowercased().filter(\.isLetter), b = name.lowercased().filter(\.isLetter)
        if a.count > 3, b.hasPrefix(a) || a.hasPrefix(b) { d -= 40 }
        return d
    }

    // MARK: Embedding

    private func outline(_ g: Int) -> Range<Int> {
        let l = t["loca"]!, a = longLoca ? Self.u32(l, g * 4) : Self.u16(l, g * 2) * 2, b = longLoca ? Self.u32(l, g * 4 + 4) : Self.u16(l, g * 2 + 2) * 2
        return g >= 0 && g < count && a < b && b <= t["glyf"]!.count ? a..<b : 0..<0
    }
    /// The font with only these letters drawn. Numbers stay the same.
    func subset(_ glyphs: Set<Int>) -> Data {
        let glyf = t["glyf"]!
        var keep = glyphs.union([0]), todo = Array(keep)
        while let g = todo.popLast() {   // letters made of other letters
            let r = outline(g); guard r.count > 10, Self.s16(glyf, r.lowerBound) < 0 else { continue }
            var p = r.lowerBound + 10
            while p + 4 <= r.upperBound {
                let f = Self.u16(glyf, p), part = Self.u16(glyf, p + 2); if keep.insert(part).inserted { todo.append(part) }
                p += 4 + (f & 1 != 0 ? 4 : 2) + (f & 8 != 0 ? 2 : f & 0x40 != 0 ? 4 : f & 0x80 != 0 ? 8 : 0)
                if f & 0x20 == 0 { break }
            }
        }
        func b16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
        func b32(_ v: Int) -> [UInt8] { b16(v >> 16) + b16(v) }
        var new: [UInt8] = [], loca: [UInt8] = []
        for g in 0..<count { loca += b32(new.count); if keep.contains(g) { new += glyf[outline(g)]; while new.count % 4 != 0 { new.append(0) } } }
        loca += b32(new.count)
        var head = t["head"]!; head[50] = 0; head[51] = 1; for i in 8..<12 { head[i] = 0 }
        var parts = ["glyf": new, "loca": loca, "head": head]
        for k in ["cvt ", "fpgm", "prep", "hhea", "hmtx", "maxp"] { parts[k] = t[k] }
        let names = parts.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }, n = names.count
        var power = 1, log = 0; while power * 2 <= n { power *= 2; log += 1 }
        var out: [UInt8] = [0, 1, 0, 0] + b16(n) + b16(power * 16) + b16(log) + b16((n - power) * 16), body: [UInt8] = []
        for k in names {
            var d = parts[k]!; let size = d.count; while d.count % 4 != 0 { d.append(0) }
            var sum: UInt32 = 0; for i in stride(from: 0, to: d.count, by: 4) { sum = sum &+ UInt32(Self.u32(d, i)) }
            out += Array(k.utf8) + b32(Int(sum)) + b32(12 + n * 16 + body.count) + b32(size); body += d
        }
        return Data(out + body)
    }
    /// Writes the font and returns its object.
    func embed(_ used: [Int: String], in out: PDFOutput) throws -> PDFObj {
        let data = subset(Set(used.keys)), h = t["head"]!, a = t["hhea"]!, z = { (v: Int) in PDFObj.int(Int((Double(v) * 1000 / self.em).rounded())) }
        let tag = String(used.keys.sorted().reduce(UInt64(5381)) { $0 &* 33 &+ UInt64($1) }, radix: 26).uppercased().map { $0.isNumber ? Character(UnicodeScalar(UInt8(ascii: "Q") + $0.asciiValue! - 48)) : $0 }
        let base = PDFObj.name(String((tag + Array("AAAAAA")).prefix(6)) + "+" + name)
        let file = out.add(.stream(PDFStream(["Filter": .name("FlateDecode"), "Length1": .int(data.count)], try Zlib.deflated(data, level: 9))))
        let about = out.add(.dict(["Type": .name("FontDescriptor"), "FontName": base, "Flags": .int(4 | (italic ? 64 : 0) | (bold ? 1 << 18 : 0)), "FontBBox": .array([36, 38, 40, 42].map { z(Self.s16(h, $0)) }), "ItalicAngle": .int(italic ? -12 : 0),
                                   "Ascent": z(Self.s16(a, 4)), "Descent": z(Self.s16(a, 6)), "CapHeight": .int(700), "StemV": .int(bold ? 140 : 80), "FontFile2": .ref(file)]))
        let w = used.keys.sorted().flatMap { [PDFObj.int($0), .array([.real(width($0))])] }
        let child = out.add(.dict(["Type": .name("Font"), "Subtype": .name("CIDFontType2"), "BaseFont": base, "CIDSystemInfo": .dict(["Registry": .string(Data("Adobe".utf8)), "Ordering": .string(Data("Identity".utf8)), "Supplement": .int(0)]),
                                   "FontDescriptor": .ref(about), "DW": .int(0), "W": .array(w), "CIDToGIDMap": .name("Identity")]))
        func hex(_ v: Int) -> String { let s = String(v, radix: 16); return String(repeating: "0", count: max(0, 4 - s.count)) + s }
        var cmap = "/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /T def /CMapType 2 def 1 begincodespacerange <0000> <ffff> endcodespacerange\n"
        let all = used.sorted { $0.key < $1.key }
        for s in stride(from: 0, to: all.count, by: 100) {
            let part = all[s..<min(s + 100, all.count)]; cmap += "\(part.count) beginbfchar\n"
            for (g, c) in part { cmap += "<\(hex(g))> <\(c.utf16.map { hex(Int($0)) }.joined())>\n" }; cmap += "endbfchar\n"
        }
        cmap += "endcmap end end"
        let text = out.add(.stream(PDFStream([:], Data(cmap.utf8))))
        return .dict(["Type": .name("Font"), "Subtype": .name("Type0"), "BaseFont": base, "Encoding": .name("Identity-H"), "DescendantFonts": .array([.ref(child)]), "ToUnicode": .ref(text)])
    }
}

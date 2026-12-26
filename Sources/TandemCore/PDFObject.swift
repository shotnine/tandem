import Foundation

/// A PDF value. Strings and names keep their raw bytes (names as Latin-1 text).
public indirect enum PDFObj {
    case null, bool(Bool), int(Int), real(Double), string(Data), name(String)
    case array([PDFObj]), dict([String: PDFObj]), stream(PDFStream), ref(Int)

    var int: Int? { switch self { case .int(let i): i; case .real(let d) where abs(d) < 1e15: Int(d); default: nil } }
    var number: Double? { switch self { case .int(let i): Double(i); case .real(let d): d; default: nil } }
    var name: String? { if case .name(let s) = self { s } else { nil } }
    var string: Data? { if case .string(let s) = self { s } else { nil } }
    var array: [PDFObj]? { if case .array(let a) = self { a } else { nil } }
    var ref: Int? { if case .ref(let n) = self { n } else { nil } }
    var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
    /// The dictionary of a dict or a stream.
    var dict: [String: PDFObj]? { switch self { case .dict(let d): d; case .stream(let s): s.dict; default: nil } }
    var isNull: Bool { if case .null = self { true } else { false } }
    static func text(_ s: String) -> PDFObj { .string(PDFText.encode(s)) }
}

public struct PDFStream {
    public var dict: [String: PDFObj]
    public var data: Data
    init(_ dict: [String: PDFObj] = [:], _ data: Data) { self.dict = dict; self.data = data }
}

/// Text strings: PDFDocEncoding (treated as Latin-1 plus a few signs) or UTF-16 / UTF-8 with a marker.
public enum PDFText {
    private static let special: [UInt8: Character] = [0x80: "•", 0x81: "†", 0x82: "‡", 0x83: "…", 0x84: "—", 0x85: "–", 0x86: "ƒ", 0x87: "⁄", 0x88: "‹", 0x89: "›", 0x8a: "−", 0x8b: "‰", 0x8c: "„", 0x8d: "“", 0x8e: "”", 0x8f: "‘", 0x90: "’", 0x91: "‚", 0x92: "™", 0x93: "ﬁ", 0x94: "ﬂ", 0x95: "Ł", 0x96: "Œ", 0x97: "Š", 0x98: "Ÿ", 0x99: "Ž", 0x9a: "ı", 0x9b: "ł", 0x9c: "œ", 0x9d: "š", 0x9e: "ž", 0xa0: "€"]
    public static func decode(_ d: Data) -> String {
        if d.count >= 2, d[d.startIndex] == 0xfe, d[d.startIndex + 1] == 0xff { return String(data: d.dropFirst(2), encoding: .utf16BigEndian) ?? "" }
        if d.count >= 2, d[d.startIndex] == 0xff, d[d.startIndex + 1] == 0xfe { return String(data: d.dropFirst(2), encoding: .utf16LittleEndian) ?? "" }
        if d.starts(with: [0xef, 0xbb, 0xbf]) { return String(decoding: d.dropFirst(3), as: UTF8.self) }
        return String(d.map { special[$0] ?? Character(Unicode.Scalar($0)) })
    }
    public static func encode(_ s: String) -> Data {
        if s.unicodeScalars.allSatisfy({ $0.value < 0x7f && ($0.value >= 32 || $0.value == 10 || $0.value == 13 || $0.value == 9) }) { return Data(s.utf8) }
        var d = Data([0xfe, 0xff])
        for u in s.utf16 { d.append(UInt8(u >> 8)); d.append(UInt8(u & 255)) }
        return d
    }
}

/// Reads PDF syntax from bytes.
struct PDFLexer {
    let d: UnsafeBufferPointer<UInt8>
    var p: Int
    /// Turns "(…)" strings back into plain ones while a file is encrypted.
    var decrypt: ((Data) -> Data)?

    enum Token { case obj(PDFObj), word(String), arrayStart, arrayEnd, dictStart, dictEnd, end }

    init(_ d: UnsafeBufferPointer<UInt8>, at p: Int = 0) { self.d = d; self.p = p }

    static func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 10 || c == 13 || c == 9 || c == 12 || c == 0 }
    static func isDelimiter(_ c: UInt8) -> Bool { switch c { case 40, 41, 60, 62, 91, 93, 123, 125, 47, 37: true; default: false } }
    static func hex(_ c: UInt8) -> UInt8? {
        switch c { case 48...57: c - 48; case 65...70: c - 55; case 97...102: c - 87; default: nil }
    }

    mutating func skipSpace() {
        while p < d.count {
            if PDFLexer.isSpace(d[p]) { p += 1 }
            else if d[p] == 37 { while p < d.count, d[p] != 10, d[p] != 13 { p += 1 } }
            else { return }
        }
    }

    mutating func token() -> Token {
        skipSpace()
        guard p < d.count else { return .end }
        let c = d[p]
        switch c {
        case 91: p += 1; return .arrayStart
        case 93: p += 1; return .arrayEnd
        case 60:
            if p + 1 < d.count, d[p + 1] == 60 { p += 2; return .dictStart }
            p += 1
            var out = Data(), hi: UInt8?
            while p < d.count, d[p] != 62 {
                if let h = PDFLexer.hex(d[p]) { if let x = hi { out.append(x << 4 | h); hi = nil } else { hi = h } }
                p += 1
            }
            if let hi { out.append(hi << 4) }
            p = min(p + 1, d.count)
            return .obj(.string(decrypt?(out) ?? out))
        case 62:
            if p + 1 < d.count, d[p + 1] == 62 { p += 2; return .dictEnd }
            p += 1; return token()
        case 40: return .obj(.string(literal()))
        case 47:
            p += 1
            var s = String.UnicodeScalarView()
            while p < d.count, !PDFLexer.isSpace(d[p]), !PDFLexer.isDelimiter(d[p]) {
                if d[p] == 35, p + 2 < d.count, let a = PDFLexer.hex(d[p + 1]), let b = PDFLexer.hex(d[p + 2]) { s.append(Unicode.Scalar(a << 4 | b)); p += 3 }
                else { s.append(Unicode.Scalar(d[p])); p += 1 }
            }
            return .obj(.name(String(s)))
        case 41, 123, 125: p += 1; return .word(String(UnicodeScalar(c)))
        default:
            let s = p
            while p < d.count, !PDFLexer.isSpace(d[p]), !PDFLexer.isDelimiter(d[p]) { p += 1 }
            if c == 43 || c == 45 || c == 46 || (c >= 48 && c <= 57), let n = number(s, p) { return .obj(n) }
            let w = String(decoding: d[s..<p], as: UTF8.self)
            switch w { case "true": return .obj(.bool(true)); case "false": return .obj(.bool(false)); case "null": return .obj(.null); default: return .word(w) }
        }
    }

    private func number(_ s: Int, _ e: Int) -> PDFObj? {
        var i = s, neg = false, v = 0.0, n = 0, digits = 0, scale = 0.0
        while i < e, d[i] == 43 || d[i] == 45 { if d[i] == 45 { neg = true }; i += 1 }
        while i < e {
            let c = d[i]
            if c >= 48, c <= 57 {
                digits += 1
                if scale == 0 { v = v * 10 + Double(c - 48); if digits < 18 { n = n * 10 + Int(c - 48) } } else { v += Double(c - 48) * scale; scale /= 10 }
            } else if c == 46, scale == 0 { scale = 0.1 } else if c == 45 { break } else { return nil }
            i += 1
        }
        if scale == 0 { return digits == 0 ? nil : digits < 18 ? .int(neg ? -n : n) : .real(neg ? -v : v) }
        return .real(neg ? -v : v)
    }

    private mutating func literal() -> Data {
        p += 1
        var out = Data(), depth = 1
        while p < d.count {
            let c = d[p]; p += 1
            if c == 40 { depth += 1 } else if c == 41 { depth -= 1; if depth == 0 { break } }
            if c == 13 { if p < d.count, d[p] == 10 { p += 1 }; out.append(10); continue }
            guard c == 92, p < d.count else { out.append(c); continue }
            let e = d[p]; p += 1
            switch e {
            case 110: out.append(10); case 114: out.append(13); case 116: out.append(9); case 98: out.append(8); case 102: out.append(12)
            case 13: if p < d.count, d[p] == 10 { p += 1 }
            case 10: break
            case 48...55:
                var v = Int(e - 48), k = 1
                while k < 3, p < d.count, d[p] >= 48, d[p] <= 55 { v = v * 8 + Int(d[p] - 48); p += 1; k += 1 }
                out.append(UInt8(v & 255))
            default: out.append(e)
            }
        }
        return decrypt?(out) ?? out
    }

    /// Reads one value, or nil at the end or at an unexpected word.
    mutating func value(depth: Int = 0) -> PDFObj? {
        switch token() {
        case .obj(.int(let n)):
            // "12 0 R" needs a look ahead.
            if n >= 0 {
                let save = p, old = decrypt; decrypt = nil
                defer { decrypt = old }
                if case .obj(.int(let g)) = token(), g >= 0, case .word("R") = token() { return .ref(n) }
                p = save
            }
            return .int(n)
        case .obj(let o): return o
        case .arrayStart:
            guard depth < 200 else { return nil }
            var a: [PDFObj] = []
            while true {
                skipSpace()
                if p >= d.count { return .array(a) }
                if d[p] == 93 { p += 1; return .array(a) }
                let before = p
                if let v = value(depth: depth + 1) { a.append(v) } else if p == before || p >= d.count { return .array(a) }
            }
        case .dictStart:
            guard depth < 200 else { return nil }
            var m: [String: PDFObj] = [:]
            while true {
                switch token() {
                case .obj(.name(let k)):
                    let save = p
                    if case .dictEnd = token() { m[k] = .null; return .dict(m) }
                    p = save
                    if let v = value(depth: depth + 1) { if !v.isNull { m[k] = v } }
                case .dictEnd, .end: return .dict(m)
                case .word("endobj"), .word("stream"): p -= 6; return .dict(m)
                default: continue
                }
            }
        default: return nil
        }
    }
}

/// Writes PDF syntax.
enum PDFWriterSyntax {
    static func write(_ o: PDFObj, into out: inout Data, encrypt: ((Data) -> Data)? = nil) {
        switch o {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let b): out.append(contentsOf: (b ? "true" : "false").utf8)
        case .int(let i): out.append(contentsOf: String(i).utf8)
        case .real(let d): out.append(contentsOf: number(d).utf8)
        case .name(let n): name(n, &out)
        case .ref(let n): out.append(contentsOf: "\(n) 0 R".utf8)
        case .string(let s):
            let s = encrypt?(s) ?? s
            if s.contains(where: { $0 < 32 || $0 > 126 }) {
                out.append(60)
                for b in s { out.append(hexDigits[Int(b >> 4)]); out.append(hexDigits[Int(b & 15)]) }
                out.append(62)
            } else {
                out.append(40)
                for b in s { if b == 40 || b == 41 || b == 92 { out.append(92) }; out.append(b) }
                out.append(41)
            }
        case .array(let a):
            out.append(91)
            for (i, v) in a.enumerated() { if i > 0 { out.append(32) }; write(v, into: &out, encrypt: encrypt) }
            out.append(93)
        case .dict(let d): dict(d, &out, encrypt)
        case .stream(let s):
            var m = s.dict; m["Length"] = .int(s.data.count)
            dict(m, &out, encrypt)
            out.append(contentsOf: "\nstream\n".utf8); out.append(s.data); out.append(contentsOf: "\nendstream".utf8)
        }
    }
    private static let hexDigits = Array("0123456789ABCDEF".utf8)
    private static func dict(_ d: [String: PDFObj], _ out: inout Data, _ encrypt: ((Data) -> Data)?) {
        out.append(contentsOf: "<<".utf8)
        for k in d.keys.sorted(by: { ($0 == "Type" ? 0 : 1, $0) < ($1 == "Type" ? 0 : 1, $1) }) {
            name(k, &out); out.append(32); write(d[k]!, into: &out, encrypt: encrypt)
        }
        out.append(contentsOf: ">>".utf8)
    }
    private static func name(_ n: String, _ out: inout Data) {
        out.append(47)
        for b in n.latin1Data {
            if b <= 32 || b > 126 || b == 35 || PDFLexer.isDelimiter(b) { out.append(35); out.append(hexDigits[Int(b >> 4)]); out.append(hexDigits[Int(b & 15)]) } else { out.append(b) }
        }
    }
    static func number(_ d: Double) -> String {
        guard d.isFinite else { return "0" }
        if d == d.rounded(), abs(d) < 1e15 { return String(Int(d)) }
        var s = String(format: "%.6f", d)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }
}

/// Stream filters that can be undone without losing anything.
enum PDFFilters {
    static func decode(_ s: PDFStream, resolve: (PDFObj?) -> PDFObj) throws -> (data: Data, left: [String]) {
        var names: [String] = [], parms: [[String: PDFObj]?] = []
        switch resolve(s.dict["Filter"] ?? s.dict["F"]) {
        case .name(let n): names = [n]
        case .array(let a): names = a.compactMap { resolve($0).name }
        default: break
        }
        switch resolve(s.dict["DecodeParms"] ?? s.dict["DP"]) {
        case .dict(let d): parms = [d]
        case .array(let a): parms = a.map { resolve($0).dict }
        default: break
        }
        var d = s.data
        for (i, n) in names.enumerated() {
            let pm = i < parms.count ? parms[i] : nil
            switch n {
            case "FlateDecode", "Fl": d = try predict(try Zlib.inflated(d), pm, resolve)
            case "LZWDecode", "LZW": d = try predict(lzw(d, early: resolve(pm?["EarlyChange"]).int ?? 1), pm, resolve)
            case "ASCIIHexDecode", "AHx": d = hex(d)
            case "ASCII85Decode", "A85": d = a85(d)
            case "RunLengthDecode", "RL": d = runLength(d)
            case "Crypt": break
            default: return (d, Array(names[i...]))   // image formats stay as they are
            }
        }
        return (d, [])
    }

    private static func predict(_ d: Data, _ parms: [String: PDFObj]?, _ resolve: (PDFObj?) -> PDFObj) throws -> Data {
        guard let parms, let pr = resolve(parms["Predictor"]).int, pr > 1 else { return d }
        let colors = max(1, min(64, resolve(parms["Colors"]).int ?? 1)), bits = max(1, min(16, resolve(parms["BitsPerComponent"]).int ?? 8))
        let cols = max(1, min(1 << 26, resolve(parms["Columns"]).int ?? 1))
        let bpp = max(1, colors * bits / 8), row = (cols * colors * bits + 7) / 8
        let src = [UInt8](d)
        if pr == 2 {
            guard bits == 8 else { throw TandemError("This PDF uses a rare image format that can't be unpacked.") }
            var out = src
            for r in stride(from: 0, to: out.count, by: row) { for i in stride(from: r + bpp, to: min(r + row, out.count), by: 1) { out[i] = out[i] &+ out[i - bpp] } }
            return Data(out)
        }
        var out = [UInt8](); out.reserveCapacity(src.count)
        var prev = [UInt8](repeating: 0, count: row), cur = prev, p = 0
        while p < src.count {
            let kind = src[p]; p += 1
            let n = min(row, src.count - p)
            if n == 0 { break }
            for i in 0..<n {
                let a = i >= bpp ? Int(cur[i - bpp]) : 0, b = Int(prev[i]), c = i >= bpp ? Int(prev[i - bpp]) : 0
                let add: Int
                switch kind {
                case 1: add = a
                case 2: add = b
                case 3: add = (a + b) / 2
                case 4: let q = a + b - c, pa = abs(q - a), pb = abs(q - b), pc = abs(q - c); add = pa <= pb && pa <= pc ? a : pb <= pc ? b : c
                default: add = 0
                }
                cur[i] = src[p + i] &+ UInt8(add)
            }
            out.append(contentsOf: cur[0..<n]); swap(&prev, &cur); p += n
        }
        return Data(out)
    }
    private static func hex(_ d: Data) -> Data {
        var out = Data(), hi: UInt8?
        for c in d { if c == 62 { break }; if let h = PDFLexer.hex(c) { if let x = hi { out.append(x << 4 | h); hi = nil } else { hi = h } } }
        if let hi { out.append(hi << 4) }
        return out
    }
    private static func a85(_ d: Data) -> Data {
        var out = Data(), n = 0, v: UInt32 = 0
        for c in d {
            if c == 126 { break }
            if c == 122, n == 0 { out.append(contentsOf: [0, 0, 0, 0]); continue }
            guard c >= 33, c <= 117 else { continue }
            v = v &* 85 &+ UInt32(c - 33); n += 1
            if n == 5 { out.append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]); n = 0; v = 0 }
        }
        if n > 1 {
            for _ in n..<5 { v = v &* 85 &+ 84 }
            out.append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255)].prefix(n - 1))
        }
        return out
    }
    private static func runLength(_ d: Data) -> Data {
        let s = [UInt8](d); var out = Data(), i = 0
        while i < s.count, s[i] != 128 {
            let n = Int(s[i]); i += 1
            if n < 128 { out.append(contentsOf: s[i..<min(s.count, i + n + 1)]); i += n + 1 } else if i < s.count { out.append(contentsOf: repeatElement(s[i], count: 257 - n)); i += 1 }
        }
        return out
    }
    private static func lzw(_ d: Data, early: Int) -> Data {
        var out = [UInt8](), table: [(start: Int, len: Int)] = [], bits = 0, n = 0, width = 9, prev: (start: Int, len: Int)?
        for b in d {
            bits = bits << 8 | Int(b); n += 8
            while n >= width {
                let code = bits >> (n - width) & (1 << width - 1); n -= width; bits &= (1 << n) - 1
                if code == 256 { table.removeAll(keepingCapacity: true); width = 9; prev = nil; continue }
                if code == 257 { return Data(out) }
                let s = out.count
                if code < 256 { out.append(UInt8(code)) }
                else if code - 258 < table.count { let e = table[code - 258]; for k in 0..<e.len { out.append(out[e.start + k]) } }
                else if let q = prev { for k in 0..<q.len { out.append(out[q.start + k]) }; out.append(out[q.start]) }
                else { return Data(out) }
                // Each new entry is the previous output plus the byte that follows it.
                if let q = prev, table.count < 4096 - 258 { table.append((q.start, q.len + 1)) }
                prev = (s, out.count - s)
                let size = table.count + 258 + early + (prev == nil ? 0 : 0)
                width = size >= 2048 ? 12 : size >= 1024 ? 11 : size >= 512 ? 10 : 9
            }
        }
        return Data(out)
    }
}

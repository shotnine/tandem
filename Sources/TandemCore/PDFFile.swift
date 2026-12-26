import Foundation

/// Reads a PDF's objects. Damaged files are repaired by searching for the objects.
public final class PDFFile {
    private enum Place { case offset(Int, Int), packed(Int, Int) }
    private let bytes: Data
    private var places: [Int: Place] = [:]
    private var cache: [Int: PDFObj] = [:]
    private var packs: [Int: [Int: PDFObj]] = [:]
    private var busy = Set<Int>()
    private(set) var trailer: [String: PDFObj] = [:]
    private var crypt: PDFCrypt?
    private var encryptRef: Int?
    public private(set) var wasRepaired = false
    public let version: String

    public var isEncrypted: Bool { crypt != nil }
    /// False when the file was opened with a password that only allows reading.
    public var hasFullAccess: Bool { crypt?.isOwner ?? true }
    public var permissions: PDFPermissions { crypt.map { PDFPermissions(rawValue: $0.permissions) } ?? .all }

    public convenience init(url: URL, password: String? = nil) throws { try self.init(data: try Data(contentsOf: url, options: .mappedIfSafe), password: password) }

    public init(data: Data, password: String? = nil) throws {
        bytes = data
        guard let h = data.prefix(1024).range(of: Data("%PDF-".utf8)) else { throw TandemError("This isn't a PDF file.") }
        version = String(decoding: data[h.upperBound..<min(h.upperBound + 3, data.endIndex)], as: UTF8.self)
        if !readIndex(headerAt: h.lowerBound - data.startIndex) || pagesRoot() == nil { repair() }
        if let e = trailer["Encrypt"], !e.isNull {
            encryptRef = e.ref
            guard let d = resolve(e).dict else { throw TandemError("This PDF's protection data is damaged.") }
            let c = try PDFCrypt(dict: d, id: resolve(resolve(trailer["ID"]).array?.first).string ?? Data(), password: password, resolve: { self.resolve($0) })
            cache = [:]; packs = [:]; crypt = c
            if pagesRoot() == nil { repair() }
        }
        if pagesRoot() == nil { throw TandemError("This PDF is too damaged to open.") }
    }
    private func pagesRoot() -> PDFObj? {
        guard let r = resolve(trailer["Root"]).dict, let p = resolve(r["Pages"]).dict, p["Kids"] != nil || crypt == nil && trailer["Encrypt"] != nil else {
            // An encrypted file's catalog can sit in an encrypted pack; judge it after unlocking.
            return trailer["Encrypt"] != nil && crypt == nil && trailer["Root"] != nil ? .null : nil
        }
        return .dict(p)
    }

    private func with<T>(_ body: (UnsafeBufferPointer<UInt8>) -> T) -> T { bytes.withUnsafeBytes { body($0.bindMemory(to: UInt8.self)) } }

    // MARK: Index

    private func readIndex(headerAt shift: Int) -> Bool {
        let tail = bytes.suffix(2048)
        guard let r = tail.range(of: Data("startxref".utf8), options: .backwards) else { return false }
        var next: Int? = with { d in var l = PDFLexer(d, at: r.upperBound - bytes.startIndex); if case .obj(.int(let n)) = l.token() { return n }; return nil }
        var seen = Set<Int>(), first = true, extra: [Int] = []
        while let at0 = next {
            let at = at0 + shift
            next = nil
            guard at >= 0, at < bytes.count, seen.insert(at).inserted else { if first { return false }; if let e = extra.popLast() { next = e; continue }; break }
            guard let t = section(at, shift) else { return false }
            if first { trailer = t; first = false } else { for (k, v) in t where trailer[k] == nil { trailer[k] = v } }
            if let p = t["Prev"]?.int { next = p }
            if let x = t["XRefStm"]?.int { if let n = next { extra.append(n) }; next = x }
            if next == nil { next = extra.popLast() }
        }
        return trailer["Root"] != nil
    }

    private func section(_ at: Int, _ shift: Int) -> [String: PDFObj]? {
        with { d in
            var l = PDFLexer(d, at: at)
            guard case .word("xref") = l.token() else { return streamSection(d, at, shift) }
            while true {
                let save = l.p
                guard case .obj(.int(let start0)) = l.token(), case .obj(.int(let n)) = l.token(), n >= 0 else { l.p = save; break }
                var start = start0
                for i in 0..<n {
                    guard case .obj(.int(let o)) = l.token(), case .obj(.int(let g)) = l.token(), case .word(let k) = l.token() else { return nil }
                    // Some writers number the first free entry 1 instead of 0.
                    if i == 0, start == 1, g == 65535, k == "f" { start = 0 }
                    if k == "n", o > 0, places[start + i] == nil { places[start + i] = .offset(o + shift, g) }
                }
            }
            guard case .word("trailer") = l.token() else { return nil }
            return l.value()?.dict
        }
    }

    private func streamSection(_ d: UnsafeBufferPointer<UInt8>, _ at: Int, _ shift: Int) -> [String: PDFObj]? {
        guard case .stream(let s)? = parse(at: at, expect: nil, plain: true), let data = try? PDFFilters.decode(s, resolve: { $0 ?? .null }).data,
              let w = s.dict["W"]?.array?.compactMap({ $0.int }), w.count >= 3, w.allSatisfy({ (0...8).contains($0) }) else { return nil }
        let size = s.dict["Size"]?.int ?? 0
        let index = s.dict["Index"]?.array?.compactMap { $0.int } ?? [0, size]
        let row = w.reduce(0, +); var p = 0
        guard row > 0 else { return nil }
        let b = [UInt8](data)
        for i in stride(from: 0, to: index.count - 1, by: 2) {
            for n in index[i]..<(index[i] + max(0, index[i + 1])) {
                guard p + row <= b.count else { break }
                func field(_ o: Int, _ n: Int) -> Int { b[(p + o)..<(p + o + n)].reduce(0) { $0 &<< 8 | Int($1) } }
                let kind = w[0] == 0 ? 1 : field(0, w[0]), x = field(w[0], w[1]), y = field(w[0] + w[1], w[2])
                p += row
                if places[n] == nil { if kind == 1 { places[n] = .offset(x + shift, y) } else if kind == 2 { places[n] = .packed(x, y) } }
            }
        }
        return s.dict
    }

    /// Finds every "12 0 obj" in the file; later ones win, as in a normal update.
    private func repair() {
        wasRepaired = true
        cache = [:]; packs = [:]; places = [:]
        var found: [String: PDFObj] = trailer, packed: [Int] = []
        with { d in
            var i = 0
            while i + 3 < d.count {
                if d[i] == 111, d[i + 1] == 98, d[i + 2] == 106, i > 3, !(PDFLexer.isSpace(d[i + 3]) == false && !PDFLexer.isDelimiter(d[i + 3]) && !(48...57).contains(d[i + 3])) {   // "obj"
                    var q = i - 1
                    func back(_ test: (UInt8) -> Bool) -> Int { let e = q; while q >= 0, test(d[q]) { q -= 1 }; return e - q }
                    _ = back(PDFLexer.isSpace)
                    let ge = q; if back({ (48...57).contains($0) }) > 0 {
                        let gs = q + 1
                        if back(PDFLexer.isSpace) > 0 {
                            let ne = q; if back({ (48...57).contains($0) }) > 0, let n = Int(String(decoding: d[(q + 1)...ne], as: UTF8.self)), n < 1 << 24 {
                                places[n] = .offset(q + 1, Int(String(decoding: d[gs...ge], as: UTF8.self)) ?? 0)
                            }
                        }
                    }
                    i += 3
                } else if d[i] == 116, i + 7 < d.count, d[i + 1] == 114, String(decoding: d[i..<(i + 7)], as: UTF8.self) == "trailer" {
                    var l = PDFLexer(d, at: i + 7)
                    if let t = l.value()?.dict { for (k, v) in t { found[k] = v } }
                    i += 7
                } else { i += 1 }
            }
        }
        var catalog: Int?
        for n in places.keys.sorted() {
            guard case .offset(let o, _)? = places[n], let ob = parse(at: o, expect: n, plain: true), let m = ob.dict else { continue }
            switch m["Type"]?.name {
            case "ObjStm": packed.append(n)
            case "XRef": for k in ["Root", "Info", "ID", "Encrypt"] { if let v = m[k] { found[k] = v } }
            case "Catalog": catalog = n
            default: break
            }
        }
        trailer = found
        for n in packed where trailer["Encrypt"] == nil || crypt != nil {
            for (i, k) in packOrder(n).enumerated() where places[k] == nil { places[k] = .packed(n, i) }
        }
        if trailer["Encrypt"] == nil || crypt != nil, resolve(trailer["Root"]).dict?["Pages"] == nil {
            if let c = catalog ?? places.keys.sorted().first(where: { object($0).dict?["Type"]?.name == "Catalog" }) { trailer["Root"] = .ref(c) }
        }
    }

    // MARK: Objects

    private func parse(at offset: Int, expect: Int?, plain: Bool = false) -> PDFObj? {
        with { d in
            guard offset >= 0, offset < d.count else { return nil }
            var l = PDFLexer(d, at: offset)
            guard case .obj(.int(let n)) = l.token(), case .obj(.int(let g)) = l.token(), case .word(let w) = l.token(), w.hasPrefix("obj") else { return nil }
            if w.count > 3 { l.p -= w.utf8.count - 3 }
            if let expect, expect != n { return nil }
            let locked = !plain && crypt != nil && n != encryptRef
            if locked, let c = crypt { l.decrypt = { c.decrypt($0, object: n, generation: g, method: c.strings) } }
            guard let v = l.value() else { return .null }
            guard case .dict(let m) = v else { return v }
            let save = l.p
            guard case .word("stream") = l.token() else { l.p = save; return v }
            var s = l.p
            if s < d.count, d[s] == 13 { s += 1 }
            if s < d.count, d[s] == 10 { s += 1 }
            var len = plain && m["Length"]?.ref != nil ? -1 : resolve(m["Length"]).int ?? -1
            func ends(_ e: Int) -> Bool { var q = PDFLexer(d, at: e); if case .word(let w) = q.token() { return w.hasPrefix("endstream") || w.hasPrefix("endobj") }; return false }
            if len < 0 || s + len > d.count || !ends(s + len) {
                // Wrong length: look for the end mark instead.
                let rest = bytes[(bytes.startIndex + s)...]
                guard let r = rest.range(of: Data("endstream".utf8)) ?? rest.range(of: Data("endobj".utf8)) else { return .dict(m) }
                var e = r.lowerBound - bytes.startIndex
                if e > s, d[e - 1] == 10 { e -= 1 }
                if e > s, d[e - 1] == 13 { e -= 1 }
                len = e - s
            }
            var data = bytes.sub(s, len)
            if locked, let c = crypt, m["Type"]?.name != "XRef", !(m["Type"]?.name == "Metadata" && !c.encryptMetadata) {
                let filters = resolve(m["Filter"]).array?.compactMap { resolve($0).name } ?? [resolve(m["Filter"]).name].compactMap { $0 }
                if filters.first != "Crypt" { data = c.decrypt(data, object: n, generation: g, method: c.streams) }
            }
            return .stream(PDFStream(m, data))
        }
    }

    private func packOrder(_ n: Int) -> [Int] { _ = pack(n); return packOrders[n] ?? [] }
    private var packOrders: [Int: [Int]] = [:]
    private func pack(_ n: Int) -> [Int: PDFObj] {
        if let p = packs[n] { return p }
        packs[n] = [:]
        guard case .stream(let s) = object(n), let count = resolve(s.dict["N"]).int, let first = resolve(s.dict["First"]).int, let d = try? decoded(s) else { return [:] }
        var out: [Int: PDFObj] = [:], order: [Int] = []
        d.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            var l = PDFLexer(b)
            var heads: [(Int, Int)] = []
            for _ in 0..<max(0, count) { guard case .obj(.int(let k)) = l.token(), case .obj(.int(let o)) = l.token() else { break }; heads.append((k, o)) }
            for (k, o) in heads { order.append(k); guard o >= 0, first + o < b.count else { continue }; var q = PDFLexer(b, at: first + o); if let v = q.value() { out[k] = v } }
        }
        packs[n] = out; packOrders[n] = order
        return out
    }

    func object(_ n: Int) -> PDFObj {
        if let c = cache[n] { return c }
        guard busy.insert(n).inserted else { return .null }
        defer { busy.remove(n) }
        var v = PDFObj.null
        switch places[n] {
        case .offset(let o, _)?:
            if let x = parse(at: o, expect: n) { v = x } else if !wasRepaired {
                // The index points at the wrong place.
                repair(); busy.remove(n); return object(n)
            }
        case .packed(let p, _)?: v = pack(p)[n] ?? .null
        case nil: break
        }
        cache[n] = v
        return v
    }

    func resolve(_ o: PDFObj?) -> PDFObj {
        var o = o ?? .null, n = 0
        while case .ref(let r) = o { o = object(r); n += 1; if n > 32 { return .null } }
        return o
    }
    func decoded(_ s: PDFStream) throws -> Data { try PDFFilters.decode(s, resolve: { self.resolve($0) }).data }

    // MARK: Pages

    struct Page { var number: Int; var dict: [String: PDFObj] }
    private(set) lazy var catalog: [String: PDFObj] = resolve(trailer["Root"]).dict ?? [:]
    /// All pages in order, with inherited values filled in.
    private(set) lazy var pages: [Page] = {
        var out: [Page] = [], seen = Set<Int>(), next = -1
        func walk(_ o: PDFObj, _ inherited: [String: PDFObj], _ depth: Int) {
            if let r = o.ref, !seen.insert(r).inserted { return }
            guard depth < 100, var d = resolve(o).dict else { return }
            var inh = inherited
            for k in ["Resources", "MediaBox", "CropBox", "Rotate"] { if let v = d[k] { inh[k] = v } }
            if let kids = resolve(d["Kids"]).array, d["Type"]?.name != "Page" { for k in kids { walk(k, inh, depth + 1) } }
            else {
                for (k, v) in inh { d[k] = v }
                d["Type"] = .name("Page")
                out.append(Page(number: o.ref ?? { next -= 1; return next }(), dict: d))
            }
        }
        if let p = catalog["Pages"] { walk(p, [:], 0) }
        return out
    }()
    private(set) lazy var pageIndex: [Int: Int] = Dictionary(pages.enumerated().map { ($1.number, $0) }, uniquingKeysWith: { a, _ in a })
    public var pageCount: Int { pages.count }

    public func rotation(of i: Int) -> Int { (((resolve(pages[i].dict["Rotate"]).int ?? 0) % 360) + 360) % 360 }
    /// The visible area: the crop box, inside the media box.
    func box(_ page: [String: PDFObj]) -> PDFBox {
        let media = PDFBox(resolve(page["MediaBox"]).array?.map { resolve($0) }) ?? PDFBox(0, 0, 612, 792)
        guard let c = PDFBox(resolve(page["CropBox"]).array?.map { resolve($0) }) else { return media }
        let r = PDFBox(max(c.x0, media.x0), max(c.y0, media.y0), min(c.x1, media.x1), min(c.y1, media.y1))
        return r.width > 0 && r.height > 0 ? r : media
    }

    /// Finds what a link or bookmark points to: named destinations are looked up.
    func destination(_ o: PDFObj?, depth: Int = 0) -> [PDFObj]? {
        guard depth < 8 else { return nil }
        switch resolve(o) {
        case .array(let a): return a
        case .dict(let d): return destination(d["D"], depth: depth + 1)
        case .name(let n): return destination(resolve(catalog["Dests"]).dict?[n], depth: depth + 1)
        case .string(let s): return destination(nameTree("Dests").first { $0.0 == s }?.1, depth: depth + 1)
        default: return nil
        }
    }
    private var trees: [String: [(Data, PDFObj)]] = [:]
    func nameTree(_ kind: String) -> [(Data, PDFObj)] {
        if let t = trees[kind] { return t }
        var out: [(Data, PDFObj)] = [], seen = Set<Int>()
        func walk(_ o: PDFObj?, _ depth: Int) {
            if let r = o?.ref, !seen.insert(r).inserted { return }
            guard depth < 60, let d = resolve(o).dict else { return }
            if let n = resolve(d["Names"]).array { for i in stride(from: 0, to: n.count - 1, by: 2) { if let k = resolve(n[i]).string { out.append((k, n[i + 1])) } } }
            for k in resolve(d["Kids"]).array ?? [] { walk(k, depth + 1) }
        }
        walk(resolve(catalog["Names"]).dict?[kind], 0)
        trees[kind] = out
        return out
    }
}

public struct PDFBox: Equatable, Sendable {
    public var x0, y0, x1, y1: Double
    public var width: Double { x1 - x0 }
    public var height: Double { y1 - y0 }
    public init(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) { self.x0 = min(x0, x1); self.y0 = min(y0, y1); self.x1 = max(x0, x1); self.y1 = max(y0, y1) }
    init?(_ a: [PDFObj]?) {
        guard let n = a?.compactMap({ $0.number }), n.count == 4 else { return nil }
        self.init(n[0], n[1], n[2], n[3])
        if width <= 0 || height <= 0 { return nil }
    }
    var obj: PDFObj { .array([.real(x0), .real(y0), .real(x1), .real(y1)]) }
}

/// What readers allow with the open password (the bits the PDF format defines).
public struct PDFPermissions: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let print = PDFPermissions(rawValue: 1 << 2), modify = PDFPermissions(rawValue: 1 << 3), copy = PDFPermissions(rawValue: 1 << 4)
    public static let annotate = PDFPermissions(rawValue: 1 << 5), fillForms = PDFPermissions(rawValue: 1 << 8), accessibility = PDFPermissions(rawValue: 1 << 9)
    public static let assemble = PDFPermissions(rawValue: 1 << 10), printHigh = PDFPermissions(rawValue: 1 << 11)
    public static let all: PDFPermissions = [.print, .modify, .copy, .annotate, .fillForms, .accessibility, .assemble, .printHigh]
}

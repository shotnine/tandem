import Foundation

public struct PDFOptions: Sendable {
    public enum Streams: Sendable { case keep, compress, uncompress }
    public var streams = Streams.keep
    public var protection: PDFProtection?
    public init(streams: Streams = .keep, protection: PDFProtection? = nil) { self.streams = streams; self.protection = protection }
}

public struct PDFAttachment: Identifiable, Hashable, Sendable { public let id: Int; public let name: String; public let note: String; public let size: Int }

public struct PDFTextStamp: Sendable {
    public enum Place: String, CaseIterable, Sendable { case topLeft, top, topRight, center, diagonal, bottomLeft, bottom, bottomRight }
    /// "{page}" and "{pages}" are filled in.
    public var text: String, place: Place, size: Double, opacity: Double, gray: Double, first: Int
    public init(text: String, place: Place = .bottom, size: Double = 11, opacity: Double = 1, gray: Double = 0, first: Int = 1) {
        self.text = text; self.place = place; self.size = size; self.opacity = opacity; self.gray = gray; self.first = first
    }
}

/// An affine map in PDF order (a b c d e f), row vectors.
struct PDFMatrix {
    var a = 1.0, b = 0.0, c = 0.0, d = 1.0, e = 0.0, f = 0.0
    static func * (m: PDFMatrix, n: PDFMatrix) -> PDFMatrix {   // m first, then n
        PDFMatrix(a: m.a * n.a + m.b * n.c, b: m.a * n.b + m.b * n.d, c: m.c * n.a + m.d * n.c, d: m.c * n.b + m.d * n.d, e: m.e * n.a + m.f * n.c + n.e, f: m.e * n.b + m.f * n.d + n.f)
    }
    var inverse: PDFMatrix {
        let t = a * d - b * c; if abs(t) < 1e-12 { return PDFMatrix() }
        return PDFMatrix(a: d / t, b: -b / t, c: -c / t, d: a / t, e: (c * f - d * e) / t, f: (b * e - a * f) / t)
    }
    func apply(_ x: Double, _ y: Double) -> (Double, Double) { (a * x + c * y + e, b * x + d * y + f) }
    var text: String { [a, b, c, d, e, f].map(PDFWriterSyntax.number).joined(separator: " ") }
    init(a: Double = 1, b: Double = 0, c: Double = 0, d: Double = 1, e: Double = 0, f: Double = 0) { self.a = a; self.b = b; self.c = c; self.d = d; self.e = e; self.f = f }
    init?(_ o: [PDFObj]?) { guard let n = o?.compactMap({ $0.number }), n.count == 6 else { return nil }; self.init(a: n[0], b: n[1], c: n[2], d: n[3], e: n[4], f: n[5]) }
    /// From page space to the page as seen: upright, bottom left at zero.
    static func upright(_ b: PDFBox, _ turn: Int) -> PDFMatrix {
        switch turn {
        case 90: PDFMatrix(a: 0, b: -1, c: 1, d: 0, e: -b.y0, f: b.x1)
        case 180: PDFMatrix(a: -1, b: 0, c: 0, d: -1, e: b.x1, f: b.y1)
        case 270: PDFMatrix(a: 0, b: 1, c: -1, d: 0, e: b.y1, f: -b.x0)
        default: PDFMatrix(e: -b.x0, f: -b.y0)
        }
    }
}

extension PDFOutput {
    /// Puts drawing under and over what a page already shows.
    func wrap(page n: Int, under: String, over: String) {
        guard var d = objects[n].dict else { return }
        var list: [PDFObj] = []
        if let a = deref(d["Contents"]).array { list = a } else if let c = d["Contents"] { list = [c] }
        let s = { (t: String) in PDFObj.ref(self.add(.stream(PDFStream([:], Data(t.utf8))))) }
        list.insert(s(under + "\nq\n"), at: 0)
        list.append(s("\nQ\n" + over + "\n"))
        d["Contents"] = .array(list)
        objects[n] = .dict(d)
    }
    /// Adds a resource to a page under a new name.
    func addResource(page n: Int, _ kind: String, _ value: PDFObj) -> String {
        guard var d = objects[n].dict else { return "" }
        var res = deref(d["Resources"]).dict ?? [:], group = deref(res[kind]).dict ?? [:], k = 1
        while group["Tdm\(k)"] != nil { k += 1 }
        group["Tdm\(k)"] = value; res[kind] = .dict(group); d["Resources"] = .dict(res); objects[n] = .dict(d)
        return "Tdm\(k)"
    }
    func pageBox(_ n: Int) -> (PDFBox, Int) {
        let d = objects[n].dict ?? [:]
        let nums = { (k: String) in PDFBox(self.deref(d[k]).array?.map { self.deref($0) }) }
        let m = nums("MediaBox") ?? PDFBox(0, 0, 612, 792)
        var b = m
        if let c = nums("CropBox") { let r = PDFBox(max(c.x0, m.x0), max(c.y0, m.y0), min(c.x1, m.x1), min(c.y1, m.y1)); if c.x0 < m.x1, c.x1 > m.x0, c.y0 < m.y1, c.y1 > m.y0 { b = r } }
        return (b, (((deref(d["Rotate"]).int ?? 0) % 360) + 360) % 360)
    }
}

public enum PDFTools {
    /// Files opened with a password that only allows reading must not be changed.
    static func check(_ f: PDFFile) throws {
        if !f.hasFullAccess, !f.permissions.isSuperset(of: [.modify, .assemble, .copy]) {
            throw TandemError("This PDF doesn't allow changes. Open it with its owner password.")
        }
    }
    private static func finish(_ o: PDFOutput, _ opt: PDFOptions, _ control: JobControl?) throws -> Data {
        if let p = opt.protection {
            if p.openPassword.isEmpty, p.ownerPassword.isEmpty { throw TandemError("Enter a password.") }
            if p.permissions != .all, p.ownerPassword.isEmpty || p.ownerPassword == p.openPassword { throw TandemError("Limits need an owner password that differs from the open password.") }
        }
        return try o.data(streams: opt.streams == .keep ? .keep : opt.streams == .compress ? .compress : .uncompress, protection: opt.protection, control: control)
    }

    // MARK: Pages

    /// Merges, reorders, removes, repeats and turns pages.
    public static func arrange(_ files: [PDFFile], _ pages: [PDFPageRef], titles: [String]? = nil, options: PDFOptions = PDFOptions(), control: JobControl? = nil) throws -> Data {
        try files.forEach(check)
        return try finish(PDFOutput.assemble(files, pages, fileTitles: titles), options, control)
    }
    /// The same document, saved again: for protection, compression and repair.
    public static func resave(_ f: PDFFile, options: PDFOptions = PDFOptions(), control: JobControl? = nil) throws -> Data {
        try check(f); return try finish(PDFOutput.whole(f).out, options, control)
    }
    public enum Split: Sendable { case every(Int), bookmarks, ranges(String) }
    /// Page groups with a name for each part.
    public static func split(_ f: PDFFile, _ how: Split) throws -> [(name: String, pages: [PDFPageRef])] {
        let n = f.pageCount, digits = String(n).count
        func pad(_ i: Int) -> String { String(repeating: "0", count: max(0, digits - String(i).count)) + String(i) }
        switch how {
        case .every(let k):
            return stride(from: 0, to: n, by: max(1, k)).map { s in let e = min(n, s + max(1, k)); return (e - s == 1 ? "page \(pad(s + 1))" : "pages \(pad(s + 1))-\(pad(e))", (s..<e).map { PDFPageRef(page: $0) }) }
        case .bookmarks:
            var starts: [(Int, String)] = []
            for b in f.bookmarks where b.level == 1 { if let p = b.page, p > (starts.last?.0 ?? -1) { starts.append((p, b.title)) } }
            guard !starts.isEmpty else { throw TandemError("This PDF has no bookmarks to split at.") }
            if starts[0].0 > 0 { starts.insert((0, "Start"), at: 0) }
            return starts.enumerated().map { i, s in
                let clean = s.1.map { "/\\:*?\"<>|\n\r".contains($0) ? "-" : $0 }.prefix(60)
                return ("\(pad(i + 1)) \(String(clean))", (s.0..<(i + 1 < starts.count ? starts[i + 1].0 : n)).map { PDFPageRef(page: $0) })
            }
        case .ranges(let t):
            return try PageRanges.parse(t, counts: [n]).enumerated().map { ("part \($0 + 1)", $1) }
        }
    }
    /// Trims the visible area, in points from each edge as the page is seen.
    public static func crop(_ f: PDFFile, left: Double, top: Double, right: Double, bottom: Double, pages: Set<Int>? = nil, control: JobControl? = nil) throws -> Data {
        try check(f)
        let (out, nums) = PDFOutput.whole(f)
        for (i, n) in nums.enumerated() where pages?.contains(i) ?? true {
            let (b, turn) = out.pageBox(n), side = turn % 180 == 90
            let w = side ? b.height : b.width, h = side ? b.width : b.height
            guard left + right < w - 10, top + bottom < h - 10 else { throw TandemError("That would crop away all of page \(i + 1).") }
            let m = PDFMatrix.upright(b, turn).inverse, p = m.apply(left, bottom), q = m.apply(w - right, h - top)
            var d = out.objects[n].dict!; d["CropBox"] = PDFBox(p.0, p.1, q.0, q.1).obj; out.objects[n] = .dict(d)
        }
        return try finish(out, PDFOptions(), control)
    }

    // MARK: Stamps

    /// Lays pages of another PDF over (stamp) or under (background) this one, scaled to fit.
    /// With `each`, page 1 goes on page 1 and so on, and the last page repeats.
    public static func stamp(_ f: PDFFile, with s: PDFFile, under: Bool, each: Bool, pages: Set<Int>? = nil, control: JobControl? = nil) throws -> Data {
        try check(f)
        let (out, nums) = PDFOutput.whole(f), im = PDFOutput.Importer(s, into: out)
        var forms: [Int: Int] = [:]
        for (i, n) in nums.enumerated() where pages?.contains(i) ?? true {
            let k = each ? min(i, s.pageCount - 1) : 0
            let sp = s.pages[k].dict, sb = s.box(sp)
            if forms[k] == nil { forms[k] = try form(s, sp, sb, im, out) }
            let (b, turn) = out.pageBox(n), st = s.rotation(of: k)
            let sw = st % 180 == 90 ? sb.height : sb.width, sh = st % 180 == 90 ? sb.width : sb.height
            let w = turn % 180 == 90 ? b.height : b.width, h = turn % 180 == 90 ? b.width : b.height
            let z = min(w / sw, h / sh)
            let m = PDFMatrix.upright(sb, st) * PDFMatrix(a: z, d: z, e: (w - sw * z) / 2, f: (h - sh * z) / 2) * PDFMatrix.upright(b, turn).inverse
            let name = out.addResource(page: n, "XObject", .ref(forms[k]!))
            let draw = "q \(m.text) cm /\(name) Do Q"
            out.wrap(page: n, under: under ? draw : "", over: under ? "" : draw)
        }
        return try finish(out, PDFOptions(), control)
    }
    private static func form(_ s: PDFFile, _ page: [String: PDFObj], _ box: PDFBox, _ im: PDFOutput.Importer, _ out: PDFOutput) throws -> Int {
        var content = Data()
        let c = s.resolve(page["Contents"])
        for o in c.array ?? [c] {
            guard case .stream(let st) = s.resolve(o) else { continue }
            let r = try PDFFilters.decode(st, resolve: { s.resolve($0) })
            guard r.left.isEmpty else { throw TandemError("This stamp PDF can't be read.") }
            content.append(r.data); content.append(10)
        }
        var d: [String: PDFObj] = ["Type": .name("XObject"), "Subtype": .name("Form"), "BBox": box.obj, "Resources": im.copy(.dict(s.resolve(page["Resources"]).dict ?? [:])), "Filter": .name("FlateDecode")]
        if let g = page["Group"] { d["Group"] = im.copy(g) }
        return out.add(.stream(PDFStream(d, try Zlib.deflated(content))))
    }

    /// Writes page numbers or a watermark.
    public static func stampText(_ f: PDFFile, _ t: PDFTextStamp, under: Bool = false, pages: Set<Int>? = nil, control: JobControl? = nil) throws -> Data {
        try check(f)
        let (out, nums) = PDFOutput.whole(f)
        let bold = t.place == .diagonal || t.place == .center
        let font = out.add(.dict(["Type": .name("Font"), "Subtype": .name("Type1"), "BaseFont": .name(bold ? "Helvetica-Bold" : "Helvetica"), "Encoding": .name("WinAnsiEncoding")]))
        let gs = out.add(.dict(["Type": .name("ExtGState"), "ca": .real(t.opacity), "CA": .real(t.opacity)]))
        let chosen = nums.indices.filter { pages?.contains($0) ?? true }
        for (k, i) in chosen.enumerated() {
            let n = nums[i], (b, turn) = out.pageBox(n)
            let w = turn % 180 == 90 ? b.height : b.width, h = turn % 180 == 90 ? b.width : b.height
            let s = t.text.replacingOccurrences(of: "{page}", with: String(k + t.first)).replacingOccurrences(of: "{pages}", with: String(chosen.count + t.first - 1))
            guard let bytes = Helvetica.encode(s) else { throw TandemError("Stamps can only use Western European letters.") }
            let tw = Helvetica.width(bytes) * (bold ? 1.06 : 1) / 1000 * t.size, edge = 28.0
            var m: PDFMatrix
            switch t.place {
            case .center: m = PDFMatrix(e: (w - tw) / 2, f: h / 2 - t.size * 0.35)
            case .diagonal: let a = atan2(h, w); m = PDFMatrix(e: -tw / 2, f: -t.size * 0.35) * PDFMatrix(a: cos(a), b: sin(a), c: -sin(a), d: cos(a), e: w / 2, f: h / 2)
            default:
                let left = t.place == .topLeft || t.place == .bottomLeft, right = t.place == .topRight || t.place == .bottomRight
                let top = t.place == .top || left && t.place == .topLeft || t.place == .topRight
                m = PDFMatrix(e: left ? edge : right ? w - edge - tw : (w - tw) / 2, f: top ? h - edge - t.size * 0.7 : edge)
            }
            m = m * PDFMatrix.upright(b, turn).inverse
            let fn = out.addResource(page: n, "Font", .ref(font)), gn = out.addResource(page: n, "ExtGState", .ref(gs))
            var str = Data(); PDFWriterSyntax.write(.string(bytes), into: &str)
            let draw = "q /\(gn) gs \(PDFWriterSyntax.number(t.gray)) g BT /\(fn) \(PDFWriterSyntax.number(t.size)) Tf \(m.text) Tm \(str.latin1) Tj ET Q"
            out.wrap(page: n, under: under ? draw : "", over: under ? "" : draw)
        }
        return try finish(out, PDFOptions(), control)
    }

    /// Places a picture (a signature, a logo). `rgb` has 3 bytes per pixel and `alpha` 1.
    /// The rectangle is measured from the top left of the page as it is seen.
    public static func placeImage(_ f: PDFFile, page: Int, rgb: Data, alpha: Data?, width: Int, height: Int, x: Double, y: Double, w: Double, h: Double) throws -> Data {
        try check(f)
        guard rgb.count == width * height * 3, alpha == nil || alpha!.count == width * height, f.pages.indices.contains(page) else { throw TandemError("The picture couldn't be used.") }
        let (out, nums) = PDFOutput.whole(f)
        func image(_ d: Data, _ space: String) throws -> PDFStream {
            PDFStream(["Type": .name("XObject"), "Subtype": .name("Image"), "Width": .int(width), "Height": .int(height), "ColorSpace": .name(space), "BitsPerComponent": .int(8), "Filter": .name("FlateDecode")], try Zlib.deflated(d))
        }
        var img = try image(rgb, "DeviceRGB")
        if let alpha { img.dict["SMask"] = .ref(out.add(.stream(try image(alpha, "DeviceGray")))) }
        let n = nums[page], (b, turn) = out.pageBox(n), ph = turn % 180 == 90 ? b.width : b.height
        let m = PDFMatrix(a: w, d: h, e: x, f: ph - y - h) * PDFMatrix.upright(b, turn).inverse
        let name = out.addResource(page: n, "XObject", .ref(out.add(.stream(img))))
        out.wrap(page: n, under: "", over: "q \(m.text) cm /\(name) Do Q")
        return try finish(out, PDFOptions(), nil)
    }

    // MARK: Information and bookmarks

    public static func info(_ f: PDFFile) -> [(key: String, value: String)] {
        (f.resolve(f.trailer["Info"]).dict ?? [:]).compactMap { k, v in f.resolve(v).string.map { (k, PDFText.decode($0)) } }.sorted { $0.0 < $1.0 }
    }
    /// Sets the given entries (an empty value removes one) and replaces the bookmarks when given.
    public static func update(_ f: PDFFile, info: [String: String] = [:], bookmarks: [PDFBookmark]? = nil, control: JobControl? = nil) throws -> Data {
        try check(f)
        let (out, nums) = PDFOutput.whole(f)
        if !info.isEmpty {
            var d = out.deref(out.info).dict ?? [:]
            for (k, v) in info { d[k] = v.isEmpty ? nil : .text(v) }
            out.info = .ref(out.add(.dict(d)))
        }
        var c = out.objects[out.root].dict!
        if !info.isEmpty { c["Metadata"] = nil }   // the XML copy would still say the old values
        if let bookmarks { c["Outlines"] = out.addOutline(bookmarks, pages: nums).map { .ref($0) } }
        out.objects[out.root] = .dict(c)
        return try finish(out, PDFOptions(), control)
    }
    /// The text that pdftk's dump_data_utf8 prints.
    public static func report(_ f: PDFFile) -> String {
        var s = ""
        for (k, v) in info(f) { s += "InfoBegin\nInfoKey: \(k)\nInfoValue: \(v.replacingOccurrences(of: "\n", with: " "))\n" }
        s += "NumberOfPages: \(f.pageCount)\n"
        for b in f.bookmarks { s += "BookmarkBegin\nBookmarkTitle: \(b.title.replacingOccurrences(of: "\n", with: " "))\nBookmarkLevel: \(b.level)\nBookmarkPageNumber: \((b.page ?? -1) + 1)\n" }
        let n = PDFWriterSyntax.number
        for i in 0..<f.pageCount {
            let m = PDFBox(f.resolve(f.pages[i].dict["MediaBox"]).array?.map { f.resolve($0) }) ?? PDFBox(0, 0, 612, 792)
            s += "PageMediaBegin\nPageMediaNumber: \(i + 1)\nPageMediaRotation: \(f.rotation(of: i))\nPageMediaRect: \(n(m.x0)) \(n(m.y0)) \(n(m.x1)) \(n(m.y1))\nPageMediaDimensions: \(n(m.width)) \(n(m.height))\n"
        }
        return s
    }
    /// Reads such a text back.
    public static func parseReport(_ s: String) -> (info: [String: String], bookmarks: [PDFBookmark]) {
        var info: [String: String] = [:], marks: [PDFBookmark] = [], key = ""
        for l in s.split(whereSeparator: \.isNewline) {
            let p = l.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let v = p.count == 2 ? p[1].trimmingCharacters(in: .whitespaces) : ""
            switch p[0].trimmingCharacters(in: .whitespaces) {
            case "InfoKey": key = v
            case "InfoValue": if !key.isEmpty { info[key] = v }
            case "BookmarkBegin": marks.append(PDFBookmark(title: "", level: 1, page: nil))
            case "BookmarkTitle": if !marks.isEmpty { marks[marks.count - 1].title = v }
            case "BookmarkLevel": if !marks.isEmpty { marks[marks.count - 1].level = max(1, Int(v) ?? 1) }
            case "BookmarkPageNumber": if !marks.isEmpty, let n = Int(v), n > 0 { marks[marks.count - 1].page = n - 1 }
            default: break
            }
        }
        return (info, marks)
    }

    // MARK: Attachments

    private static func embedded(_ f: PDFFile) -> [(name: String, spec: [String: PDFObj], stream: PDFStream)] {
        var specs = f.nameTree("EmbeddedFiles").map { (PDFText.decode($0.0), f.resolve($0.1).dict) }
        for p in f.pages { for a in f.resolve(p.dict["Annots"]).array ?? [] { if let d = f.resolve(a).dict, d["Subtype"]?.name == "FileAttachment" { specs.append(("", f.resolve(d["FS"]).dict)) } } }
        return specs.compactMap { n, spec in
            guard let spec, let ef = f.resolve(spec["EF"]).dict, case .stream(let s) = f.resolve(ef["UF"] ?? ef["F"]) else { return nil }
            let name = f.resolve(spec["UF"] ?? spec["F"]).string.map(PDFText.decode) ?? n
            return ((name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent, spec, s)
        }
    }
    public static func attachments(_ f: PDFFile) -> [PDFAttachment] {
        embedded(f).enumerated().map { i, a in
            PDFAttachment(id: i, name: a.name.isEmpty ? "Attachment \(i + 1)" : a.name, note: f.resolve(a.spec["Desc"]).string.map(PDFText.decode) ?? "",
                          size: f.resolve(f.resolve(a.stream.dict["Params"]).dict?["Size"]).int ?? a.stream.data.count)
        }
    }
    public static func attachmentData(_ f: PDFFile, _ id: Int) throws -> Data {
        let all = embedded(f)
        guard all.indices.contains(id) else { throw TandemError("That attachment is gone.") }
        return try f.decoded(all[id].stream)
    }
    public static func attach(_ f: PDFFile, add: [(name: String, data: Data)], remove: Set<String> = [], control: JobControl? = nil) throws -> Data {
        try check(f)
        let (out, _) = PDFOutput.whole(f), im = PDFOutput.Importer(f, into: out, whole: true)
        var items: [(Data, PDFObj)] = f.nameTree("EmbeddedFiles").filter { k, v in
            let n = f.resolve(f.resolve(v).dict?["UF"] ?? f.resolve(v).dict?["F"]).string.map(PDFText.decode) ?? PDFText.decode(k)
            return !remove.contains((n as NSString).lastPathComponent)
        }.map { ($0.0, im.copy($0.1)) }
        for a in add {
            let s = out.add(.stream(PDFStream(["Type": .name("EmbeddedFile"), "Filter": .name("FlateDecode"), "Params": .dict(["Size": .int(a.data.count)])], try Zlib.deflated(a.data))))
            let spec = out.add(.dict(["Type": .name("Filespec"), "F": .text(a.name), "UF": .text(a.name), "EF": .dict(["F": .ref(s), "UF": .ref(s)])]))
            var key = PDFText.encode(a.name); while items.contains(where: { $0.0 == key }) { key.append(contentsOf: PDFText.encode(" ").suffix(1)) }
            items.append((key, .ref(spec)))
        }
        items.sort { $0.0.lexicographicallyPrecedes($1.0) }
        var c = out.objects[out.root].dict!, names = out.deref(c["Names"]).dict ?? [:]
        names["EmbeddedFiles"] = items.isEmpty ? nil : .dict(["Names": .array(items.flatMap { [.string($0.0), $0.1] })])
        c["Names"] = names.isEmpty ? nil : .dict(names)
        out.objects[out.root] = .dict(c)
        return try finish(out, PDFOptions(), control)
    }
}

/// Widths and encoding of the built-in Helvetica font.
enum Helvetica {
    private static let widths = [278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333, 278, 278, 556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556, 1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778, 667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556, 333, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556, 556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584]
    static func width(_ d: Data) -> Double { d.reduce(0) { $0 + Double($1 >= 32 && $1 < 127 ? widths[Int($1) - 32] : $1 >= 0xC0 && $1 < 0xE0 ? 700 : 556) } }
    private static let extra: [Character: UInt8] = ["€": 0x80, "‚": 0x82, "ƒ": 0x83, "„": 0x84, "…": 0x85, "†": 0x86, "‡": 0x87, "‰": 0x89, "Š": 0x8a, "‹": 0x8b, "Œ": 0x8c, "Ž": 0x8e, "‘": 0x91, "’": 0x92, "“": 0x93, "”": 0x94, "•": 0x95, "–": 0x96, "—": 0x97, "™": 0x99, "š": 0x9a, "›": 0x9b, "œ": 0x9c, "ž": 0x9e, "Ÿ": 0x9f]
    static func encode(_ s: String) -> Data? {
        var out = Data()
        for c in s.precomposedStringWithCanonicalMapping {
            if let b = extra[c] { out.append(b); continue }
            guard c.unicodeScalars.count == 1, let v = c.unicodeScalars.first?.value, v == 10 || (32..<127).contains(v) || (160..<256).contains(v) else { return nil }
            out.append(UInt8(v))
        }
        return out
    }
}

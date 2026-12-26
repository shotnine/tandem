import Foundation

/// Collects objects for a new PDF. Pages come over with everything they use and nothing else;
/// their content is copied as is, never redrawn.
final class PDFOutput {
    var objects: [PDFObj] = [.null]            // the index is the object number
    var root = 0, info: PDFObj = .null
    var version = "1.7"
    func add(_ o: PDFObj) -> Int { objects.append(o); return objects.count - 1 }

    /// Copies from one source file.
    final class Importer {
        let file: PDFFile, out: PDFOutput
        var map: [Int: Int] = [:]
        private var queue: [(Int, Int)] = []
        private let whole: Bool
        init(_ file: PDFFile, into out: PDFOutput, whole: Bool = false) { self.file = file; self.out = out; self.whole = whole }

        func copy(_ o: PDFObj) -> PDFObj { let r = convert(o); drain(); return r }
        private func drain() {
            while let (n, to) = queue.popLast() { out.objects[to] = convert(file.object(n)) }
        }
        func convert(_ o: PDFObj) -> PDFObj {
            switch o {
            case .ref(let n):
                if let m = map[n] { return m == 0 ? .null : .ref(m) }
                // Pages that weren't chosen must not come along through links.
                if !whole, file.pageIndex[n] != nil || isTreeNode(n) { return .null }
                if file.object(n).isNull { map[n] = 0; return .null }
                let m = out.add(.null); map[n] = m; queue.append((n, m))
                return .ref(m)
            case .array(let a): return .array(a.map { convert($0) })
            case .dict(let d): return .dict(convert(d))
            case .stream(let s): return .stream(PDFStream(convert(s.dict.filter { $0.key != "Length" }), s.data))
            default: return o
            }
        }
        private func isTreeNode(_ n: Int) -> Bool { file.object(n).dict?["Type"]?.name == "Pages" }
        func convert(_ d: [String: PDFObj]) -> [String: PDFObj] {
            var d = d
            if !whole, d["Subtype"]?.name == "Link" || d["S"]?.name == "GoTo" {
                // Named targets are looked up now, because the name list stays behind.
                for k in ["Dest", "D"] { if let t = d[k], file.resolve(t).array == nil, let a = file.destination(t) { d[k] = .array(a) } }
            }
            return d.compactMapValues { let v = convert($0); return v.isNull ? nil : v }
        }
    }

    // MARK: Writing

    enum Streams { case keep, compress, uncompress }

    func data(streams: Streams = .keep, protection: PDFProtection? = nil, control: JobControl? = nil) throws -> Data {
        // Only what can be reached from the root is written, renumbered.
        var order: [Int] = [], number = [Int](repeating: 0, count: objects.count), stack: [Int] = []
        func visit(_ o: PDFObj) {
            switch o {
            case .ref(let n): if n < number.count, number[n] == 0, !objects[n].isNull { order.append(n); number[n] = order.count; stack.append(n) }
            case .array(let a): a.forEach(visit)
            case .dict(let d): d.keys.sorted().forEach { visit(d[$0]!) }
            case .stream(let s): s.dict.keys.sorted().forEach { visit(s.dict[$0]!) }
            default: break
            }
        }
        visit(.ref(root)); while let n = stack.popLast() { visit(objects[n]) }
        visit(info); while let n = stack.popLast() { visit(objects[n]) }
        func renumber(_ o: PDFObj) -> PDFObj {
            switch o {
            case .ref(let n): return n < number.count && number[n] > 0 ? .ref(number[n]) : .null
            case .array(let a): return .array(a.map(renumber))
            case .dict(let d): return .dict(d.mapValues(renumber))
            case .stream(let s): return .stream(PDFStream(s.dict.mapValues(renumber), s.data))
            default: return o
            }
        }
        var out = Data("%PDF-\(protection == nil ? version : "2.0")\n%".utf8); out.append(contentsOf: [0xe2, 0xe3, 0xcf, 0xd3, 10])
        let locked = protection.map { PDFCrypt.make(user: $0.openPassword, owner: $0.ownerPassword.isEmpty ? randomBytes(16).map { String($0, radix: 16) }.joined() : $0.ownerPassword, permissions: $0.permissions.rawValue | ~0xF3C | 0x200) }
        let aes = locked.map { AES(key: $0.key) }
        let encrypt: ((Data) -> Data)? = aes.map { a in { d in let iv = randomBytes(16); return Data(iv + a.cbcEncrypt([UInt8](d), iv: iv, pad: true)) } }
        var offsets: [Int] = []
        for n in order {
            try control?.advance()
            var o = renumber(objects[n])
            if case .stream(var s) = o {
                func look(_ o: PDFObj?) -> PDFObj { if case .ref(let r)? = o { return r <= order.count ? renumber(self.objects[order[r - 1]]) : .null }; return o ?? .null }
                switch streams {
                case .keep: break
                case .compress:
                    // Loose or wastefully coded data is packed again; pictures stay as they are.
                    if s.data.count > 64, look(s.dict["Filter"]).name != "FlateDecode", let r = try? PDFFilters.decode(s, resolve: look), r.left.isEmpty {
                        let z = try Zlib.deflated(r.data, level: 9)
                        if z.count < s.data.count { s = PDFStream(s.dict, z); s.dict["Filter"] = .name("FlateDecode"); s.dict["DecodeParms"] = nil }
                    }
                case .uncompress:
                    if s.dict["Filter"] != nil, let r = try? PDFFilters.decode(s, resolve: look), r.left.isEmpty {
                        s = PDFStream(s.dict, r.data); s.dict["Filter"] = nil; s.dict["DecodeParms"] = nil
                    }
                }
                if let encrypt { s.data = encrypt(s.data) }
                o = .stream(s)
            }
            offsets.append(out.count)
            out.append(contentsOf: "\(offsets.count) 0 obj\n".utf8)
            PDFWriterSyntax.write(o, into: &out, encrypt: encrypt)
            out.append(contentsOf: "\nendobj\n".utf8)
        }
        var size = order.count + 1
        let id = Data(randomBytes(16))
        var trailer: [String: PDFObj] = ["Root": .ref(number[root]), "ID": .array([.string(id), .string(id)])]
        if case .ref(let n) = info, number[n] > 0 { trailer["Info"] = .ref(number[n]) }
        if let locked {
            offsets.append(out.count)
            out.append(contentsOf: "\(size) 0 obj\n".utf8); PDFWriterSyntax.write(.dict(locked.dict), into: &out); out.append(contentsOf: "\nendobj\n".utf8)
            trailer["Encrypt"] = .ref(size); size += 1
        }
        trailer["Size"] = .int(size)
        let start = out.count
        out.append(contentsOf: "xref\n0 \(size)\n0000000000 65535 f \n".utf8)
        for o in offsets { let s = String(o); out.append(contentsOf: (String(repeating: "0", count: max(0, 10 - s.count)) + s + " 00000 n \n").utf8) }
        out.append(contentsOf: "trailer\n".utf8); PDFWriterSyntax.write(.dict(trailer), into: &out)
        out.append(contentsOf: "\nstartxref\n\(start)\n%%EOF\n".utf8)
        return out
    }
}

public struct PDFProtection: Sendable {
    public var openPassword: String, ownerPassword: String, permissions: PDFPermissions
    public init(openPassword: String, ownerPassword: String = "", permissions: PDFPermissions = .all) { self.openPassword = openPassword; self.ownerPassword = ownerPassword; self.permissions = permissions }
}

/// One page of a new document.
public struct PDFPageRef: Hashable, Sendable {
    public var file: Int       // which source
    public var page: Int       // zero-based
    public var turn: Int       // degrees added to the page's own rotation
    public init(file: Int = 0, page: Int, turn: Int = 0) { self.file = file; self.page = page; self.turn = turn }
}

public struct PDFBookmark: Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var title: String, level: Int, page: Int?   // zero-based
    public init(title: String, level: Int, page: Int?) { self.title = title; self.level = level; self.page = page }
    public static func == (a: PDFBookmark, b: PDFBookmark) -> Bool { a.title == b.title && a.level == b.level && a.page == b.page }
}

extension PDFFile {
    public var bookmarks: [PDFBookmark] {
        var out: [PDFBookmark] = [], seen = Set<Int>()
        func walk(_ first: PDFObj?, _ level: Int) {
            var o = first
            while let n = o?.ref, seen.insert(n).inserted, level < 50, let d = resolve(o).dict {
                var dest = destination(d["Dest"])
                if dest == nil, let a = resolve(d["A"]).dict, resolve(a["S"]).name == "GoTo" { dest = destination(a["D"]) }
                let page = dest?.first.flatMap { p in p.ref.flatMap { pageIndex[$0] } ?? p.int }
                out.append(PDFBookmark(title: PDFText.decode(resolve(d["Title"]).string ?? Data()), level: level, page: page))
                walk(d["First"], level + 1)
                o = d["Next"]
            }
        }
        walk(resolve(catalog["Outlines"]).dict?["First"], 1)
        return out
    }
}

extension PDFOutput {
    /// Writes an outline and returns its object number.
    func addOutline(_ marks: [PDFBookmark], pages: [Int]) -> Int? {
        if marks.isEmpty { return nil }
        let top = add(.null)
        var dicts = marks.map { m -> [String: PDFObj] in
            var d: [String: PDFObj] = ["Title": .text(m.title)]
            if let p = m.page, pages.indices.contains(p) { d["Dest"] = .array([.ref(pages[p]), .name("XYZ"), .null, .null, .null]) }
            return d
        }
        let nums = marks.map { _ in add(.null) }
        var stack: [(level: Int, index: Int?)] = [(0, nil)], last: [Int?: Int] = [:], first: [Int?: Int] = [:], count: [Int?: Int] = [:]
        for i in marks.indices {
            while stack.count > 1, stack.last!.level >= marks[i].level { stack.removeLast() }
            let parent = stack.last!.index
            dicts[i]["Parent"] = .ref(parent.map { nums[$0] } ?? top)
            if let l = last[parent] { dicts[l]["Next"] = .ref(nums[i]); dicts[i]["Prev"] = .ref(nums[l]) } else { first[parent] = i }
            last[parent] = i; count[parent, default: 0] += 1
            stack.append((marks[i].level, i))
        }
        for i in marks.indices { if let f = first[i] { dicts[i]["First"] = .ref(nums[f]); dicts[i]["Last"] = .ref(nums[last[i]!]); dicts[i]["Count"] = .int(-count[i]!) }; objects[nums[i]] = .dict(dicts[i]) }
        objects[top] = .dict(["Type": .name("Outlines"), "First": .ref(nums[first[nil]!]), "Last": .ref(nums[last[nil]!]), "Count": .int(count[nil]!)])
        return top
    }

    func addPageTree(_ pages: [Int]) -> Int {
        // Groups of 50 keep long documents quick to open.
        func build(_ kids: [(Int, Int)]) -> Int {
            if kids.count <= 50 {
                let n = add(.dict(["Type": .name("Pages"), "Count": .int(kids.reduce(0) { $0 + $1.1 }), "Kids": .array(kids.map { .ref($0.0) })]))
                for k in kids { if var d = objects[k.0].dict { d["Parent"] = .ref(n); objects[k.0] = .dict(d) } }
                return n
            }
            return build(stride(from: 0, to: kids.count, by: 50).map { s in let g = Array(kids[s..<min(s + 50, kids.count)]); return (build(g), g.reduce(0) { $0 + $1.1 }) })
        }
        return build(pages.map { ($0, 1) })
    }

    /// A new document from pages of one or more files, in any order.
    static func assemble(_ files: [PDFFile], _ pages: [PDFPageRef], fileTitles: [String]? = nil) throws -> PDFOutput {
        guard !pages.isEmpty else { throw TandemError("No pages were chosen.") }
        let out = PDFOutput()
        let importers = files.map { Importer($0, into: out) }
        var numbers: [Int] = [], firstUse: [PDFPageRef: Int] = [:], widgets: [Set<Int>] = files.map { _ in [] }
        // Page numbers first, so links between chosen pages stay intact.
        for p in pages {
            guard files.indices.contains(p.file), files[p.file].pages.indices.contains(p.page) else { throw TandemError("Page \(p.page + 1) doesn't exist.") }
            let n = out.add(.null); numbers.append(n)
            let key = PDFPageRef(file: p.file, page: p.page)
            if firstUse[key] == nil { firstUse[key] = n; importers[p.file].map[files[p.file].pages[p.page].number] = n }
        }
        for (i, p) in pages.enumerated() {
            let f = files[p.file], repeated = firstUse[PDFPageRef(file: p.file, page: p.page)] != numbers[i]
            var d = f.pages[p.page].dict
            for k in ["Parent", "StructParents", "B"] { d[k] = nil }
            if p.turn % 360 != 0 { d["Rotate"] = .int(((f.rotation(of: p.page) + p.turn) % 360 + 360) % 360) }
            if let annots = f.resolve(d["Annots"]).array {
                var keep = annots
                if repeated {
                    // A second copy of a page gets its own notes; form fields stay on the first.
                    keep = annots.compactMap { a in guard var x = f.resolve(a).dict, x["Subtype"]?.name != "Widget", x["Subtype"]?.name != "Popup" else { return nil }; x["P"] = nil; x["Popup"] = nil; return .dict(x) }
                } else { for a in annots { if let r = a.ref, f.resolve(a).dict?["Subtype"]?.name == "Widget" { widgets[p.file].insert(r) } } }
                d["Annots"] = keep.isEmpty ? nil : .array(keep)
            }
            out.objects[numbers[i]] = importers[p.file].copy(.dict(d))
        }
        var cat: [String: PDFObj] = ["Type": .name("Catalog"), "Pages": .ref(out.addPageTree(numbers))]
        // Bookmarks whose page was chosen, under a heading per file when asked.
        var marks: [PDFBookmark] = []
        for (fi, f) in files.enumerated() {
            guard let start = pages.firstIndex(where: { $0.file == fi }) else { continue }
            if let t = fileTitles, t.indices.contains(fi) { marks.append(PDFBookmark(title: t[fi], level: 1, page: start)) }
            var position: [Int: Int] = [:]
            for (i, p) in pages.enumerated() where p.file == fi && position[p.page] == nil { position[p.page] = i }
            for m in f.bookmarks { if let p = m.page, let q = position[p] { marks.append(PDFBookmark(title: m.title, level: m.level + (fileTitles == nil ? 0 : 1), page: q)) } }
        }
        if let o = out.addOutline(marks, pages: numbers) { cat["Outlines"] = .ref(o) }
        // Form fields of the chosen pages.
        var fields: [PDFObj] = [], form: [String: PDFObj] = [:], names = Set<String>()
        for (fi, f) in files.enumerated() where !widgets[fi].isEmpty {
            guard let af = f.resolve(f.catalog["AcroForm"]).dict else { continue }
            for fld in f.resolve(af["Fields"]).array ?? [] {
                guard let r = fld.ref, f.reaches(fld, widgets[fi]) else { continue }
                guard let n = importers[fi].copy(.ref(r)).ref, var d = out.objects[n].dict else { continue }
                var name = PDFText.decode(f.resolve(d["T"]).string ?? Data()); let base = name; var k = 2
                while !names.insert(name).inserted { name = "\(base) \(k)"; k += 1 }   // equal names in two files would share one value
                if name != base { d["T"] = .text(name); out.objects[n] = .dict(d) }
                fields.append(.ref(n))
            }
            var rest = af; rest["Fields"] = nil; rest["XFA"] = nil
            for (k, v) in rest {
                let c = importers[fi].copy(v)
                if k == "DR", let old = out.deref(form["DR"]).dict, let new = out.deref(c).dict {
                    form["DR"] = .dict(old.merging(new) { a, b in if let x = out.deref(a).dict, let y = out.deref(b).dict { return .dict(x.merging(y) { p, _ in p }) }; return a })
                } else if form[k] == nil { form[k] = c }
            }
        }
        if !fields.isEmpty { form["Fields"] = .array(fields); cat["AcroForm"] = .dict(form) }
        // Settings of the first file.
        let f0 = pages[0].file
        for k in ["ViewerPreferences", "PageLayout", "Lang", "OCProperties"] { if let v = files[f0].catalog[k] { cat[k] = importers[f0].copy(v) } }
        if let i = files[f0].resolve(files[f0].trailer["Info"]).dict { out.info = .ref(out.add(.dict(importers[f0].convert(i)))) }
        out.root = out.add(.dict(cat))
        return out
    }

    func deref(_ o: PDFObj?) -> PDFObj { var o = o ?? .null, n = 0; while case .ref(let r) = o, n < 32 { o = objects[r]; n += 1 }; return o }

    /// The whole file with everything in it, ready for changes.
    static func whole(_ f: PDFFile) -> (out: PDFOutput, pages: [Int]) {
        let out = PDFOutput(), im = Importer(f, into: out, whole: true)
        out.version = max(f.version, "1.7")
        var cat = f.catalog
        cat["Pages"] = nil
        // Pages are rebuilt flat, so inherited values and broken trees stop mattering.
        var numbers: [Int] = []
        for p in f.pages { let n = out.add(.null); numbers.append(n); if im.map[p.number] == nil { im.map[p.number] = n } }
        for (i, p) in f.pages.enumerated() { var d = p.dict; d["Parent"] = nil; out.objects[numbers[i]] = im.copy(.dict(d)) }
        guard case .dict(var c) = im.copy(.dict(cat)) else { return (out, numbers) }
        c["Type"] = .name("Catalog"); c["Pages"] = .ref(out.addPageTree(numbers))
        out.root = out.add(.dict(c))
        if let i = f.trailer["Info"], let d = f.resolve(i).dict { out.info = .ref(out.add(im.copy(.dict(d)))) }
        return (out, numbers)
    }
}

extension PDFFile {
    /// True when a form field has one of these widgets below it.
    func reaches(_ o: PDFObj, _ widgets: Set<Int>, _ depth: Int = 0) -> Bool {
        if let r = o.ref, widgets.contains(r) { return true }
        guard depth < 40 else { return false }
        return (resolve(resolve(o).dict?["Kids"]).array ?? []).contains { reaches($0, widgets, depth + 1) }
    }
}

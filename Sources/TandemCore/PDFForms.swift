import Foundation

public struct PDFField: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable { case text, multiline, password, checkbox, radio, choice, list, button, signature }
    public var id: String { name }
    public let name: String, label: String, kind: Kind
    public var value: String
    /// The values a checkbox, radio group or choice accepts.
    public let options: [String]
    public let readOnly: Bool, required: Bool, maxLength: Int?
    public let page: Int?
}

/// One field while walking the tree, with values inherited from its parents.
private struct RawField { var number: Int?, name: String, values: [String: PDFObj], widgets: [(number: Int?, dict: [String: PDFObj])] }

private func walkFields(_ fields: [PDFObj], _ resolve: (PDFObj?) -> PDFObj) -> [RawField] {
    var out: [RawField] = [], seen = Set<Int>()
    func walk(_ o: PDFObj, _ prefix: String, _ inherited: [String: PDFObj], _ depth: Int) {
        if let r = o.ref, !seen.insert(r).inserted { return }
        guard depth < 40, let d = resolve(o).dict else { return }
        var v = inherited
        for k in ["FT", "Ff", "V", "DV", "DA", "Q", "MaxLen", "Opt", "TU"] { if let x = d[k] { v[k] = x } }
        let part = resolve(d["T"]).string.map(PDFText.decode)
        let name = part == nil ? prefix : prefix.isEmpty ? part! : prefix + "." + part!
        let kids = resolve(d["Kids"]).array ?? []
        if kids.contains(where: { resolve(resolve($0).dict?["T"]).string != nil }) { for k in kids { walk(k, name, v, depth + 1) }; return }
        let widgets = kids.isEmpty ? [(o.ref, d)] : kids.compactMap { k in resolve(k).dict.map { (k.ref, $0) } }
        out.append(RawField(number: o.ref, name: name, values: v, widgets: widgets))
    }
    for f in fields { walk(f, "", [:], 0) }
    return out
}
private func onStates(_ w: [String: PDFObj], _ resolve: (PDFObj?) -> PDFObj) -> [String] {
    (resolve(resolve(w["AP"]).dict?["N"]).dict?.keys.filter { $0 != "Off" } ?? []).sorted()
}
private func kind(_ f: RawField, _ resolve: (PDFObj?) -> PDFObj) -> PDFField.Kind? {
    let ff = resolve(f.values["Ff"]).int ?? 0
    switch resolve(f.values["FT"]).name {
    case "Tx": return ff & 1 << 13 != 0 ? .password : ff & 1 << 12 != 0 ? .multiline : .text
    case "Btn": return ff & 1 << 16 != 0 ? .button : ff & 1 << 15 != 0 ? .radio : .checkbox
    case "Ch": return ff & 1 << 17 != 0 ? .choice : .list
    case "Sig": return .signature
    default: return nil
    }
}

extension PDFTools {
    public static func fields(_ f: PDFFile) -> [PDFField] {
        let r: (PDFObj?) -> PDFObj = { f.resolve($0) }
        guard let form = r(f.catalog["AcroForm"]).dict else { return [] }
        var pageOf: [Int: Int] = [:]
        for (i, p) in f.pages.enumerated() { for a in r(p.dict["Annots"]).array ?? [] { if let n = a.ref { pageOf[n] = i } } }
        return walkFields(r(form["Fields"]).array ?? [], r).compactMap { x in
            guard let k = kind(x, r) else { return nil }
            var options: [String] = []
            if k == .checkbox || k == .radio { for w in x.widgets { for s in onStates(w.dict, r) where !options.contains(s) { options.append(s) } } }
            if k == .choice || k == .list { options = (r(x.values["Opt"]).array ?? []).compactMap { o in let v = r(o); return (v.string ?? r(v.array?.last).string).map(PDFText.decode) } }
            let v = r(x.values["V"])
            var value = v.name.map(nameText) ?? v.string.map(PDFText.decode) ?? r(v.array?.first).string.map(PDFText.decode) ?? ""
            if case .stream(let s) = v { value = (try? f.decoded(s)).map(PDFText.decode) ?? "" }
            let ff = r(x.values["Ff"]).int ?? 0
            return PDFField(name: x.name, label: r(x.values["TU"]).string.map(PDFText.decode) ?? "", kind: k, value: value, options: options.map(nameText),
                            readOnly: ff & 1 != 0, required: ff & 2 != 0, maxLength: r(x.values["MaxLen"]).int, page: x.widgets.compactMap { $0.number.flatMap { pageOf[$0] } }.first)
        }
    }
    /// Names hold raw bytes, nearly always UTF-8.
    private static func nameText(_ s: String) -> String { String(data: s.latin1Data, encoding: .utf8) ?? s }

    public static func fill(_ f: PDFFile, _ values: [String: String], flatten: Bool = false, control: JobControl? = nil) throws -> Data {
        if !f.hasFullAccess, !f.permissions.contains(.fillForms) { throw TandemError("This PDF doesn't allow filling in forms.") }
        if flatten { try check(f) }
        let (out, nums) = PDFOutput.whole(f)
        let r: (PDFObj?) -> PDFObj = { out.deref($0) }
        var cat = out.objects[out.root].dict!
        guard var form = r(cat["AcroForm"]).dict else { if flatten { return try flat(out, nums, control) }; throw TandemError("This PDF has no form fields.") }
        for x in walkFields(r(form["Fields"]).array ?? [], r) {
            guard let v = values[x.name], let n = x.number, let k = kind(x, r), k != .button, k != .signature else { continue }
            var d = out.objects[n].dict!
            switch k {
            case .checkbox, .radio:
                let raw = Data(v.utf8).latin1
                let on = x.widgets.flatMap { onStates($0.dict, r) }
                let state = v.isEmpty || v == "Off" ? "Off" : on.contains(raw) ? raw : on.contains(v) ? v : ""
                guard !state.isEmpty else { throw TandemError("“\(x.name)” doesn't have the choice “\(v)”.") }
                d["V"] = .name(state); out.objects[n] = .dict(d)
                for w in x.widgets { if let wn = w.number, var wd = out.objects[wn].dict { wd["AS"] = .name(onStates(wd, r).contains(state) ? state : "Off"); out.objects[wn] = .dict(wd) } }
            default:
                var v = v
                if k == .choice || k == .list, let o = r(x.values["Opt"]).array {   // options can store another value than they show
                    for e in o { if let p = r(e).array, p.count == 2, let shown = r(p[1]).string, PDFText.decode(shown) == v { v = r(p[0]).string.map(PDFText.decode) ?? v; break } }
                    d["I"] = nil
                }
                if let m = r(x.values["MaxLen"]).int, k != .choice, k != .list, m > 0 { v = String(v.prefix(m)) }
                d["V"] = .text(v); d["RV"] = nil; out.objects[n] = .dict(d)
                let da = r(x.values["DA"] ?? form["DA"]).string?.latin1 ?? "/Helv 0 Tf 0 g"
                let shown = values[x.name].map { k == .password ? String(repeating: "*", count: $0.count) : k == .choice || k == .list ? $0 : v } ?? v
                for w in x.widgets { if let wn = w.number { drawText(out, wn, shown, da: r(out.objects[wn].dict?["DA"]).string?.latin1 ?? da, multiline: k == .multiline, align: r(x.values["Q"]).int ?? 0, resources: r(form["DR"]).dict ?? [:]) } }
            }
        }
        // Text is drawn here already; viewers only have to redo letters that Helvetica lacks.
        form["NeedAppearances"] = values.values.contains { Helvetica.encode($0) == nil } ? .bool(true) : nil
        form["XFA"] = nil
        cat["AcroForm"] = .dict(form); out.objects[out.root] = .dict(cat)
        return flatten ? try flat(out, nums, control) : try out.data(control: control)
    }

    /// Draws a field's text, so it shows in viewers that don't do it themselves.
    private static func drawText(_ out: PDFOutput, _ n: Int, _ text: String, da: String, multiline: Bool, align: Int, resources: [String: PDFObj]) {
        guard var w = out.objects[n].dict, let rect = PDFBox(out.deref(w["Rect"]).array?.map { out.deref($0) }) else { return }
        var words = da.split { $0 == " " || $0.isNewline }.map(String.init), size = 0.0, font = "Helv"
        if let i = words.firstIndex(of: "Tf"), i >= 2 { size = Double(words[i - 1]) ?? 0; font = String(words[i - 2].dropFirst()); words.removeSubrange((i - 2)...i) }
        let color = words.joined(separator: " ")
        let turn = ((out.deref(out.deref(w["MK"]).dict?["R"]).int ?? 0) % 360 + 360) % 360
        let W = turn % 180 == 90 ? rect.height : rect.width, H = turn % 180 == 90 ? rect.width : rect.height
        func width(_ s: String, _ z: Double) -> Double { Helvetica.width(Helvetica.encode(s) ?? Data(repeating: 65, count: s.count)) / 1000 * z }
        func wrap(_ z: Double) -> [String] {
            text.components(separatedBy: .newlines).flatMap { line -> [String] in
                var rows: [String] = [], cur = ""
                for word in line.components(separatedBy: " ") { let t = cur.isEmpty ? word : cur + " " + word; if width(t, z) > W - 6, !cur.isEmpty { rows.append(cur); cur = word } else { cur = t } }
                return rows + [cur]
            }
        }
        if size <= 0 {
            size = multiline ? 12 : min(12, max(4, H * 0.7))
            if multiline { while size > 5, Double(wrap(size).count) * size * 1.15 > H - 4 { size -= 0.5 } } else { while size > 4, width(text, size) > W - 6 { size -= 0.5 } }
        }
        let rows = multiline ? wrap(size) : [text.replacingOccurrences(of: "\n", with: " ")]
        // The field's own background and border.
        let mk = out.deref(w["MK"]).dict ?? [:]
        func paint(_ k: String, _ ops: [Int: String]) -> String? {
            guard let c = out.deref(mk[k]).array?.compactMap({ out.deref($0).number }), let op = ops[c.count] else { return nil }
            return c.map(PDFWriterSyntax.number).joined(separator: " ") + " " + op
        }
        let line = out.deref(out.deref(w["BS"]).dict?["W"]).number ?? out.deref(w["Border"]).array.flatMap { $0.count > 2 ? out.deref($0[2]).number : nil } ?? 1
        var s = ""
        if let c = paint("BG", [1: "g", 3: "rg", 4: "k"]) { s += "q \(c) 0 0 \(PDFWriterSyntax.number(W)) \(PDFWriterSyntax.number(H)) re f Q\n" }
        if line > 0, let c = paint("BC", [1: "G", 3: "RG", 4: "K"]) {
            s += "q \(c) \(PDFWriterSyntax.number(line)) w \([line / 2, line / 2, W - line, H - line].map(PDFWriterSyntax.number).joined(separator: " ")) re S Q\n"
        }
        s += "/Tx BMC q 1 1 \(PDFWriterSyntax.number(max(0, W - 2))) \(PDFWriterSyntax.number(max(0, H - 2))) re W n BT \(color) /\(font) \(PDFWriterSyntax.number(size)) Tf\n"
        var y = multiline ? H - 3 - size * 0.9 : (H - size) / 2 + size * 0.22
        for row in rows {
            let x = align == 1 ? (W - width(row, size)) / 2 : align == 2 ? W - 3 - width(row, size) : 3
            var b = Data(); PDFWriterSyntax.write(.string(Helvetica.encode(row) ?? Data(row.unicodeScalars.map { $0.value < 256 ? UInt8($0.value) : 63 })), into: &b)
            s += "1 0 0 1 \(PDFWriterSyntax.number(x)) \(PDFWriterSyntax.number(y)) Tm \(b.latin1) Tj\n"; y -= size * 1.15
        }
        s += "ET Q EMC"
        var res = resources, fonts = out.deref(res["Font"]).dict ?? [:]
        if fonts[font] == nil { fonts[font] = .dict(["Type": .name("Font"), "Subtype": .name("Type1"), "BaseFont": .name("Helvetica"), "Encoding": .name("WinAnsiEncoding")]) }
        res["Font"] = .dict(fonts)
        var d: [String: PDFObj] = ["Type": .name("XObject"), "Subtype": .name("Form"), "BBox": PDFBox(0, 0, max(1, W), max(1, H)).obj, "Resources": .dict(res)]
        if turn != 0 { d["Matrix"] = .array((turn == 90 ? [0, 1, -1, 0, H, 0] : turn == 180 ? [-1, 0, 0, -1, W, H] : [0, -1, 1, 0, 0, W]).map { .real($0) }) }
        let a = out.add(.stream(PDFStream(d, s.latin1Data)))
        w["AP"] = .dict(["N": .ref(a)]); out.objects[n] = .dict(w)
    }

    /// Makes fields and notes a fixed part of the pages.
    public static func flatten(_ f: PDFFile, control: JobControl? = nil) throws -> Data { try check(f); let (o, n) = PDFOutput.whole(f); return try flat(o, n, control) }

    private static func flat(_ out: PDFOutput, _ pages: [Int], _ control: JobControl?) throws -> Data {
        drawNotes(out, pages)
        var c = out.objects[out.root].dict!; c["AcroForm"] = nil; out.objects[out.root] = .dict(c)
        return try out.data(control: control)
    }
    /// Makes filled-in fields and notes part of the page itself.
    static func drawNotes(_ out: PDFOutput, _ pages: [Int]) {
        let r: (PDFObj?) -> PDFObj = { out.deref($0) }
        for n in pages {
            guard let annots = r(out.objects[n].dict?["Annots"]).array else { continue }
            var keep: [PDFObj] = [], draw = ""
            for a in annots {
                guard let d = r(a).dict else { continue }
                let sub = r(d["Subtype"]).name
                if sub == "Link" { keep.append(a); continue }
                let flags = r(d["F"]).int ?? 0
                if flags & 0b10_0010 != 0 || sub == "Popup" { continue }   // hidden ones vanish
                var ap = r(d["AP"]).dict?["N"]
                if case .dict(let states) = r(ap) { ap = r(d["AS"]).name.flatMap { states[$0] } }
                guard case .stream(let s) = r(ap), let box = PDFBox(r(s.dict["BBox"]).array?.map(r)), let rect = PDFBox(r(d["Rect"]).array?.map(r)) else {
                    if sub != "Widget", sub != nil { keep.append(a) }   // nothing to draw: leave the note alone
                    continue
                }
                let m = PDFMatrix(r(s.dict["Matrix"]).array?.map(r)) ?? PDFMatrix()
                let c = [m.apply(box.x0, box.y0), m.apply(box.x1, box.y0), m.apply(box.x0, box.y1), m.apply(box.x1, box.y1)]
                let x0 = c.map(\.0).min()!, x1 = c.map(\.0).max()!, y0 = c.map(\.1).min()!, y1 = c.map(\.1).max()!
                guard x1 - x0 > 0, y1 - y0 > 0 else { continue }
                let sx = rect.width / (x1 - x0), sy = rect.height / (y1 - y0)
                var fs = s; fs.dict["Type"] = .name("XObject"); fs.dict["Subtype"] = .name("Form")
                let ref: PDFObj
                if case .ref(let k)? = ap { out.objects[k] = .stream(fs); ref = .ref(k) } else { ref = .ref(out.add(.stream(fs))) }
                let name = out.addResource(page: n, "XObject", ref)
                draw += "q \(PDFMatrix(a: sx, d: sy, e: rect.x0 - x0 * sx, f: rect.y0 - y0 * sy).text) cm /\(name) Do Q\n"
            }
            if !draw.isEmpty { out.wrap(page: n, under: "", over: draw) }
            var d = out.objects[n].dict!; d["Annots"] = keep.isEmpty ? nil : .array(keep); out.objects[n] = .dict(d)
        }
    }

    // MARK: Form data files

    public static func fdf(_ f: PDFFile) -> Data {
        let items = fields(f).filter { $0.kind != .button && $0.kind != .signature }.map { x -> PDFObj in
            .dict(["T": .text(x.name), "V": x.kind == .checkbox || x.kind == .radio ? .name(x.value.isEmpty ? "Off" : Data(x.value.utf8).latin1) : .text(x.value)])
        }
        var d = Data("%FDF-1.2\n1 0 obj\n".utf8)
        PDFWriterSyntax.write(.dict(["FDF": .dict(["Fields": .array(items)])]), into: &d)
        d.append(contentsOf: "\nendobj\ntrailer\n<</Root 1 0 R>>\n%%EOF\n".utf8)
        return d
    }
    public static func parseFDF(_ data: Data) throws -> [String: String] {
        guard data.prefix(1024).range(of: Data("%FDF".utf8)) != nil else { throw TandemError("This isn't an FDF file.") }
        var objects: [Int: PDFObj] = [:]
        data.withUnsafeBytes { raw in
            var l = PDFLexer(raw.bindMemory(to: UInt8.self)), a: Int?, b: Int?
            loop: while true {
                switch l.token() {
                case .obj(.int(let n)): a = b; b = n
                case .word("obj"): if let n = a, let v = l.value() { objects[n] = v }
                case .end: break loop
                default: break
                }
            }
        }
        let r: (PDFObj?) -> PDFObj = { o in var o = o ?? .null, n = 0; while case .ref(let k) = o, n < 32 { o = objects[k] ?? .null; n += 1 }; return o }
        guard let fdf = objects.values.compactMap({ r($0.dict?["FDF"]).dict }).first else { throw TandemError("This FDF file has no form data.") }
        var out: [String: String] = [:]
        func walk(_ o: PDFObj, _ prefix: String, _ depth: Int) {
            guard depth < 40, let d = r(o).dict else { return }
            let t = r(d["T"]).string.map(PDFText.decode) ?? "", name = prefix.isEmpty ? t : t.isEmpty ? prefix : prefix + "." + t
            let v = r(d["V"])
            if let s = v.string.map(PDFText.decode) ?? v.name.map(nameText) { out[name] = s }
            for k in r(d["Kids"]).array ?? [] { walk(k, name, depth + 1) }
        }
        for f in r(fdf["Fields"]).array ?? [] { walk(f, "", 0) }
        return out
    }
}

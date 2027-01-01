import Foundation

/// How pages are laid out on sheets of paper.
public struct PDFSheetLayout: Hashable, Sendable {
    public enum Paper: String, CaseIterable, Sendable {
        case letter, a4, legal, tabloid, a3, a5
        public var name: String { switch self { case .letter: "Letter"; case .a4: "A4"; case .legal: "Legal"; case .tabloid: "Tabloid"; case .a3: "A3"; case .a5: "A5" } }
        /// Upright, in points.
        public var size: (width: Double, height: Double) {
            switch self { case .letter: (612, 792); case .a4: (595.276, 841.89); case .legal: (612, 1008); case .tabloid: (792, 1224); case .a3: (841.89, 1190.551); case .a5: (419.528, 595.276) }
        }
    }
    public enum Orientation: String, CaseIterable, Sendable { case automatic, portrait, landscape }
    public static let counts = [1, 2, 3, 4, 6, 8, 9, 12, 16]
    public var perSheet: Int, paper: Paper, orientation: Orientation
    /// Fills columns from top to bottom instead of rows from left to right.
    public var down: Bool
    public var border: Bool
    /// Around the sheet and between pages, in points.
    public var margin: Double, gap: Double
    public init(perSheet: Int = 2, paper: Paper = .letter, orientation: Orientation = .automatic, down: Bool = false, border: Bool = false, margin: Double = 18, gap: Double = 9) {
        self.perSheet = perSheet; self.paper = paper; self.orientation = orientation; self.down = down; self.border = border; self.margin = margin; self.gap = gap
    }

    struct Grid { var width, height: Double, columns, rows: Int }
    /// The paper direction and grid that show these pages largest.
    func grid(for pages: [(width: Double, height: Double)]) -> Grid {
        let n = max(1, perSheet), (w, h) = paper.size
        var best = Grid(width: w, height: h, columns: 1, rows: n), top = -1.0
        for wide in [false, true] where orientation == .automatic || wide == (orientation == .landscape) {
            for c in 1...n where n % c == 0 {
                let g = Grid(width: wide ? h : w, height: wide ? w : h, columns: c, rows: n / c), cell = cell(g)
                guard cell.width > 0, cell.height > 0 else { continue }
                // Printed area, so a few odd pages don't decide for the rest.
                let area = pages.reduce(0.0) { let z = min(cell.width / $1.width, cell.height / $1.height); return $0 + z * z * $1.width * $1.height }
                if area > top * 1.0001 { top = area; best = g }
            }
        }
        return best
    }
    func cell(_ g: Grid) -> (width: Double, height: Double) {
        ((g.width - 2 * margin - gap * Double(g.columns - 1)) / Double(g.columns), (g.height - 2 * margin - gap * Double(g.rows - 1)) / Double(g.rows))
    }
}

extension PDFTools {
    /// Several pages on each sheet. Pages stay sharp: text and drawings are placed smaller, not turned into pictures.
    /// Filled-in fields and notes are drawn in, web links keep working, bookmarks lead to the sheet.
    public static func sheets(_ f: PDFFile, _ layout: PDFSheetLayout, pages: [PDFPageRef]? = nil, control: JobControl? = nil) throws -> Data {
        try check(f); return try layOut(f, layout, pages, control)
    }
    /// A document for the printer. Files that only allow reading and printing work too. Without a layout, pages keep their size.
    public static func printable(_ f: PDFFile, _ layout: PDFSheetLayout?, pages: [PDFPageRef]? = nil, control: JobControl? = nil) throws -> Data {
        guard f.hasFullAccess || f.permissions.contains(.print) else { throw TandemError("This PDF doesn't allow printing. Open it with its owner password.") }
        if let layout { return try layOut(f, layout, pages, control) }
        return try (pages.map { try PDFOutput.assemble([f], $0) } ?? PDFOutput.whole(f).out).data(control: control)
    }

    private static func layOut(_ f: PDFFile, _ layout: PDFSheetLayout, _ chosen: [PDFPageRef]?, _ control: JobControl?) throws -> Data {
        let refs = chosen ?? (0..<f.pageCount).map { PDFPageRef(page: $0) }
        guard !refs.isEmpty else { throw TandemError("No pages were chosen.") }
        let (out, nums) = PDFOutput.whole(f), n = max(1, layout.perSheet)
        for r in refs where !nums.indices.contains(r.page) { throw TandemError("Page \(r.page + 1) doesn't exist.") }
        drawNotes(out, Array(Set(refs.map(\.page))).sorted().map { nums[$0] })

        let seen = refs.map { r -> (box: PDFBox, turn: Int, width: Double, height: Double) in
            let (b, t) = out.pageBox(nums[r.page]), turn = ((t + r.turn) % 360 + 360) % 360, side = turn % 180 == 90
            return (b, turn, side ? b.height : b.width, side ? b.width : b.height)
        }
        let common = layout.grid(for: seen.map { ($0.width, $0.height) })
        var forms: [Int: Int] = [:], sheets: [Int] = []
        for start in stride(from: 0, to: refs.count, by: n) {
            // Single pages turn the paper one by one; groups all use the same direction.
            let g = n == 1 ? layout.grid(for: [(seen[start].width, seen[start].height)]) : common, cell = layout.cell(g)
            var draw = "", objects: [String: PDFObj] = [:], links: [PDFObj] = []
            for i in start..<min(start + n, refs.count) {
                let k = i - start, p = seen[i], page = nums[refs[i].page]
                let column = layout.down ? k / g.rows : k % g.columns, row = layout.down ? k % g.rows : k / g.columns
                let z = min(cell.width / p.width, cell.height / p.height)
                let x = layout.margin + Double(column) * (cell.width + layout.gap) + (cell.width - p.width * z) / 2
                let y = g.height - layout.margin - Double(row) * (cell.height + layout.gap) - cell.height + (cell.height - p.height * z) / 2
                let m = PDFMatrix.upright(p.box, p.turn) * PDFMatrix(a: z, d: z, e: x, f: y)
                if forms[page] == nil { forms[page] = try pageForm(out, page, p.box) }
                objects["P\(k)"] = .ref(forms[page]!)
                draw += "q \(m.text) cm /P\(k) Do Q\n"
                if layout.border { draw += "q 0.5 w 0.6 G \([x, y, p.width * z, p.height * z].map(PDFWriterSyntax.number).joined(separator: " ")) re S Q\n" }
                links += webLinks(out, page, p.box, m)
            }
            let content = out.add(.stream(PDFStream([:], Data(draw.utf8))))
            var d: [String: PDFObj] = ["Type": .name("Page"), "MediaBox": PDFBox(0, 0, g.width, g.height).obj, "Resources": .dict(["XObject": .dict(objects)]), "Contents": .ref(content)]
            if !links.isEmpty { d["Annots"] = .array(links) }
            sheets.append(out.add(.dict(d)))
        }

        // Anything else in the catalog would point to the old pages.
        let old = out.objects[out.root].dict ?? [:]
        var cat: [String: PDFObj] = ["Type": .name("Catalog"), "Pages": .ref(out.addPageTree(sheets))]
        for k in ["OCProperties", "Lang"] { cat[k] = old[k] }
        if let e = out.deref(old["Names"]).dict?["EmbeddedFiles"] { cat["Names"] = .dict(["EmbeddedFiles": e]) }
        var sheet: [Int: Int] = [:]
        for (i, r) in refs.enumerated() where sheet[r.page] == nil { sheet[r.page] = i / n }
        let marks = f.bookmarks.compactMap { m in m.page.flatMap { sheet[$0] }.map { PDFBookmark(title: m.title, level: m.level, page: $0) } }
        if let o = out.addOutline(marks, pages: sheets) { cat["Outlines"] = .ref(o) }
        out.root = out.add(.dict(cat))
        return try out.data(control: control)
    }

    /// A page as a drawing that can be placed anywhere.
    private static func pageForm(_ out: PDFOutput, _ page: Int, _ box: PDFBox) throws -> Int {
        let d = out.objects[page].dict ?? [:], c = out.deref(d["Contents"])
        var content = Data()
        for o in c.array ?? [c] {
            guard case .stream(let s) = out.deref(o) else { continue }
            let r = try PDFFilters.decode(s, resolve: { out.deref($0) })
            guard r.left.isEmpty else { throw TandemError("A page of this PDF can't be read.") }
            content.append(r.data); content.append(10)
        }
        var form: [String: PDFObj] = ["Type": .name("XObject"), "Subtype": .name("Form"), "BBox": box.obj, "Resources": d["Resources"] ?? .dict([:]), "Filter": .name("FlateDecode")]
        form["Group"] = d["Group"]
        return out.add(.stream(PDFStream(form, try Zlib.deflated(content))))
    }
    private static func webLinks(_ out: PDFOutput, _ page: Int, _ box: PDFBox, _ m: PDFMatrix) -> [PDFObj] {
        (out.deref(out.objects[page].dict?["Annots"]).array ?? []).compactMap { a in
            guard let d = out.deref(a).dict, out.deref(d["Subtype"]).name == "Link", let action = out.deref(d["A"]).dict, out.deref(action["S"]).name == "URI", let uri = action["URI"],
                  let r = PDFBox(out.deref(d["Rect"]).array?.map { out.deref($0) }), r.x0 < box.x1, r.x1 > box.x0, r.y0 < box.y1, r.y1 > box.y0 else { return nil }
            let p = m.apply(r.x0, r.y0), q = m.apply(r.x1, r.y1)
            return .dict(["Type": .name("Annot"), "Subtype": .name("Link"), "Rect": PDFBox(p.0, p.1, q.0, q.1).obj, "Border": .array([.int(0), .int(0), .int(0)]), "A": .dict(["S": .name("URI"), "URI": uri])])
        }
    }
}

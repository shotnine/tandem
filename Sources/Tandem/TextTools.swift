import PDFKit
import SwiftUI
import TandemCore

/// A page as it is seen, with things drawn over it in page points from the top left. Zooming scrolls.
struct PageStage<Over: View>: View {
    @ObservedObject var pdf: PDFStudio
    let page: Int, zoom: Double, scrolls: Bool
    @ViewBuilder let over: (_ scale: Double, _ size: CGSize) -> Over
    @State private var image: UIImage?
    var body: some View {
        GeometryReader { g in
            let s = pdf.seenSize(page), z = min(g.size.width / s.width, g.size.height / s.height) * zoom, w = s.width * z, h = s.height * z
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    if let image { Image(uiImage: image).resizable() } else { Color.white }
                    over(z, s)
                }
                .frame(width: w, height: h).clipped().border(Color(.separator))
                .frame(minWidth: g.size.width, minHeight: g.size.height)
            }.scrollDisabled(!scrolls || zoom == 1)
        }
        .background(Color(.secondarySystemBackground))
        .task(id: "\(page)|\(zoom)|\(pdf.slotKey(page))") {
            guard pdf.state.slots.indices.contains(page) else { return }
            let t = pdf.state.slots[page], s = pdf.state.sources[t.source], side = 1200 * min(zoom, 2)
            image = await Task.detached { PDFStudio.image(s, t.page, turn: t.turn, side: side) }.value
        }
    }
}
extension PDFStudio {
    /// A page's size as it is seen, in points.
    func seenSize(_ i: Int) -> CGSize {
        guard state.slots.indices.contains(i), let p = state.sources[state.slots[i].source].doc.page(at: state.slots[i].page) else { return CGSize(width: 612, height: 792) }
        let b = p.bounds(for: .cropBox), side = (p.rotation + state.slots[i].turn) % 180 != 0
        return side ? CGSize(width: b.height, height: b.width) : b.size
    }
    /// Changes whenever a page looks different.
    func slotKey(_ i: Int) -> String { state.slots.indices.contains(i) ? "\(state.slots[i])\(ObjectIdentifier(state.sources[state.slots[i].source].doc).hashValue)" : "" }
}
private struct PageBar: View {
    @Binding var page: Int
    @Binding var zoom: Double
    let count: Int
    var body: some View {
        HStack(spacing: 18) {
            Button { page -= 1 } label: { Image(systemName: "chevron.left").frame(width: 32, height: 32) }.disabled(page == 0).accessibilityLabel("Previous page")
            Text("\(page + 1) of \(count)").monospacedDigit()
            Button { page += 1 } label: { Image(systemName: "chevron.right").frame(width: 32, height: 32) }.disabled(page >= count - 1).accessibilityLabel("Next page")
            Spacer()
            Button { withAnimation { zoom = max(1, zoom - 1) } } label: { Image(systemName: "minus.magnifyingglass").frame(width: 32, height: 32) }.disabled(zoom == 1).accessibilityLabel("Smaller")
            Button { withAnimation { zoom = min(4, zoom + 1) } } label: { Image(systemName: "plus.magnifyingglass").frame(width: 32, height: 32) }.disabled(zoom == 4).accessibilityLabel("Larger")
        }.padding(.horizontal)
    }
}

/// Tap a line, type, done. Each change is a step that can be undone.
struct RetextTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var page = 0
    @State private var zoom = 1.0
    @State private var lines: [PDFTextLine] = []
    @State private var reading = true
    @State private var chosen: PDFTextLine?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                PageStage(pdf: pdf, page: page, zoom: zoom, scrolls: true) { z, _ in
                    ForEach(lines) { l in
                        Rectangle().fill(Color.accentColor.opacity(chosen?.id == l.id ? 0.3 : 0.08)).overlay(Rectangle().strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 0.5))
                            .frame(width: max(4, l.width * z), height: max(4, l.height * z)).offset(x: l.x * z, y: l.y * z)
                            .accessibilityElement().accessibilityLabel(l.text).accessibilityAddTraits(.isButton).accessibilityAction { pick(l) }
                    }
                    Color.clear.contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { t in near(t.location.x / z, t.location.y / z, 14 / z).map(pick) }).accessibilityHidden(true)
                }
                .overlay { if pdf.busy || reading { ProgressView().controlSize(.large) } }
                PageBar(page: $page, zoom: $zoom, count: pdf.state.slots.count)
                Text(!reading && lines.isEmpty ? "No text to change on this page. Scans and text inside placed drawings can't be edited." : "Tap a line to change, move or restyle it. Text doesn't wrap to the next line.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
            }
            .padding(.bottom, 8).disabled(pdf.busy)
            .navigationTitle("Edit Text").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .cancellationAction) { Button { pdf.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(!pdf.canUndo || pdf.busy).accessibilityLabel("Undo") }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(pdf.busy) }
            }
        }
        .interactiveDismissDisabled(pdf.busy)
        .onAppear { page = pdf.chosenPages?.min() ?? 0 }
        .onChange(of: pdf.state.slots.count) { page = min(page, pdf.state.slots.count - 1) }
        .task(id: "\(page)|\(pdf.slotKey(page))") { await read() }
        .sheet(item: $chosen) { l in let n = page; LineEditor(line: l, page: n, state: pdf.state) { c in pdf.apply { try PDFTools.changeText($0, page: n, [l.id: c]) } } }
    }
    private func pick(_ l: PDFTextLine) { chosen = l }
    private func near(_ x: Double, _ y: Double, _ reach: Double) -> PDFTextLine? {
        func far(_ l: PDFTextLine) -> Double { hypot(max(l.x - x, 0, x - l.x - l.width), max(l.y - y, 0, y - l.y - l.height)) }
        return lines.min { far($0) < far($1) }.flatMap { far($0) <= reach ? $0 : nil }
    }
    private func read() async {
        reading = true; lines = []
        let s = pdf.state, n = page
        // The same file that the change will be made in, so the numbers of the lines agree.
        let r = await Task.detached { Result { try PDFTools.textLines(PDFStudio.current(s), page: n) } }.value
        if Task.isCancelled { return }
        switch r { case .success(let l): lines = l; case .failure(let e): pdf.error = e.localizedDescription }
        reading = false
    }
}

/// Black boxes that really remove what is under them.
struct RedactTool: View {
    @ObservedObject var pdf: PDFStudio
    private struct Box: Identifiable { let id = UUID(); let rect: CGRect }
    @State private var page = 0
    @State private var zoom = 1.0
    @State private var boxes: [Int: [Box]] = [:]
    @State private var drawing: CGRect?
    @State private var moves = false
    @State private var find = ""
    @State private var found: String?
    @State private var searching = false
    @State private var sure = false
    @Environment(\.dismiss) private var dismiss
    private var count: Int { boxes.values.reduce(0) { $0 + $1.count } }
    private var pages: [Int] { boxes.filter { !$0.value.isEmpty }.keys.sorted() }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                HStack {
                    TextField("Find text to black out", text: $find).textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.search).onSubmit(search)
                    Button("Find", action: search).disabled(find.trimmingCharacters(in: .whitespaces).isEmpty || searching)
                }.padding(.horizontal)
                if let found { Text(found).font(.footnote).foregroundStyle(.secondary) }
                PageStage(pdf: pdf, page: page, zoom: zoom, scrolls: moves) { z, size in
                    Color.clear.contentShape(Rectangle()).gesture(draw(z, size), including: moves ? .none : .all)
                    ForEach(boxes[page] ?? []) { b in
                        Rectangle().fill(.black.opacity(0.75)).overlay(Rectangle().strokeBorder(.red, lineWidth: 1))
                            .frame(width: b.rect.width * z, height: b.rect.height * z).offset(x: b.rect.minX * z, y: b.rect.minY * z)
                            .onTapGesture { boxes[page]?.removeAll { $0.id == b.id } }.accessibilityLabel("Black box").accessibilityHint("Removes it")
                    }
                    if let d = drawing { Rectangle().fill(.black.opacity(0.5)).frame(width: d.width * z, height: d.height * z).offset(x: d.minX * z, y: d.minY * z).allowsHitTesting(false) }
                }
                .overlay { if searching { ProgressView().controlSize(.large) } }
                if zoom > 1 { Picker("Finger", selection: $moves) { Text("Draw Boxes").tag(false); Text("Move Page").tag(true) }.pickerStyle(.segmented).padding(.horizontal) }
                PageBar(page: $page, zoom: $zoom, count: pdf.state.slots.count)
                Text(count == 0 ? "Drag over what should disappear." : "\(count) \(count == 1 ? "box" : "boxes") on \(pages.count) \(pages.count == 1 ? "page" : "pages"). Tap a box to remove it.").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)
            .navigationTitle("Redact").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Redact") { sure = true }.disabled(count == 0) }
            }
            .confirmationDialog("Redact \(pages.count) \(pages.count == 1 ? "page" : "pages")?", isPresented: $sure, titleVisibility: .visible) { Button("Redact", role: .destructive, action: go) } message: {
                Text("These pages become pictures, so nothing stays under the boxes. Their text can't be selected or searched afterwards. Form fields in the whole PDF become fixed. Save to make it permanent.")
            }
        }
        .interactiveDismissDisabled(count > 0)
        .onAppear { page = pdf.chosenPages?.min() ?? 0 }
        .onChange(of: zoom) { if zoom == 1 { moves = false } }
    }
    private func draw(_ z: Double, _ size: CGSize) -> some Gesture {
        func rect(_ v: DragGesture.Value) -> CGRect {
            CGRect(x: min(v.startLocation.x, v.location.x) / z, y: min(v.startLocation.y, v.location.y) / z, width: abs(v.translation.width) / z, height: abs(v.translation.height) / z).intersection(CGRect(origin: .zero, size: size))
        }
        return DragGesture(minimumDistance: 4).onChanged { drawing = rect($0) }.onEnded { v in let r = rect(v); drawing = nil; if !r.isNull, r.width > 2, r.height > 2 { boxes[page, default: []].append(Box(rect: r)) } }
    }
    /// Marks every place where the text is found.
    private func search() {
        let t = find.trimmingCharacters(in: .whitespaces), s = pdf.state
        guard !t.isEmpty else { return }
        searching = true
        Task {
            let hits = await Task.detached { RedactWork.find(t, s) }.value
            searching = false
            for (i, r) in hits { boxes[i, default: []] += r.filter { n in !(boxes[i] ?? []).contains { $0.rect.contains(n) } }.map { Box(rect: $0) } }
            let n = hits.values.reduce(0) { $0 + $1.count }
            found = n == 0 ? "“\(t)” wasn't found. Text in scans and pictures has to be marked by hand." : "Marked \(n) \(n == 1 ? "place" : "places"). Check every page: text in pictures isn't found."
            if let first = hits.keys.min(), (boxes[page] ?? []).isEmpty { page = first }
        }
    }
    private func go() {
        let marks = boxes.filter { !$0.value.isEmpty }.mapValues { $0.map(\.rect) }
        dismiss()
        pdf.apply { f in try RedactWork.run(f, marks) }
    }
}

enum RedactWork {
    /// Places of a text on each page, from the top left of the page as it is seen.
    static func find(_ text: String, _ s: PDFStudio.State) -> [Int: [CGRect]] {
        guard let d = try? PDFStudio.current(s), let data = try? PDFTools.resave(d), let doc = PDFDocument(data: data) else { return [:] }
        var out: [Int: [CGRect]] = [:]
        for hit in doc.findString(text, withOptions: [.caseInsensitive, .diacriticInsensitive]) {
            for part in hit.selectionsByLine() {
                for p in part.pages {
                    let b = part.bounds(for: p); guard b.width > 0, b.height > 0 else { continue }
                    let seen = b.applying(p.transform(for: .cropBox)), box = p.bounds(for: .cropBox), h = p.rotation % 180 == 0 ? box.height : box.width
                    out[doc.index(for: p), default: []].append(CGRect(x: seen.minX, y: h - seen.maxY, width: seen.width, height: seen.height).insetBy(dx: -1.5, dy: -1))
                }
            }
        }
        return out
    }
    static func run(_ f: PDFFile, _ marks: [Int: [CGRect]]) throws -> Data {
        guard let doc = PDFDocument(data: try PDFTools.resave(f)) else { throw TandemError("The pages couldn't be drawn.") }
        var pictures: [Int: PDFPagePicture] = [:]
        for (i, rects) in marks { pictures[i] = try autoreleasepool { try picture(doc, i, rects) } }
        return try PDFTools.redact(f, pictures)
    }
    /// The boxes are painted into the pixels before anything is stored.
    private static func picture(_ doc: PDFDocument, _ i: Int, _ rects: [CGRect]) throws -> PDFPagePicture {
        guard let p = doc.page(at: i) else { throw TandemError("Page \(i + 1) doesn't exist.") }
        let b = p.bounds(for: .cropBox), size = p.rotation % 180 == 0 ? b.size : CGSize(width: b.height, height: b.width)
        // 250 dpi, less for posters.
        let z = min(250 / 72, 6000 / max(size.width, size.height)), w = max(1, Int((size.width * z).rounded())), h = max(1, Int((size.height * z).rounded()))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw TandemError("There isn't enough memory to draw page \(i + 1).") }
        c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Drawn the same way as the page the boxes were marked on, so they can't end up elsewhere.
        guard let page = p.thumbnail(of: CGSize(width: w, height: h), for: .cropBox).cgImage else { throw TandemError("Page \(i + 1) couldn't be drawn.") }
        c.interpolationQuality = .high; c.draw(page, in: CGRect(x: 0, y: 0, width: w, height: h))
        c.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); c.setShouldAntialias(false)
        for r in rects { c.fill(CGRect(x: r.minX * CGFloat(w) / size.width, y: (size.height - r.maxY) * CGFloat(h) / size.height, width: r.width * CGFloat(w) / size.width, height: r.height * CGFloat(h) / size.height).integral) }
        guard let image = c.makeImage(), let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.85) else { throw TandemError("Page \(i + 1) couldn't be drawn.") }
        return PDFPagePicture(jpeg: jpeg, width: w, height: h)
    }
}

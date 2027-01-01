import PDFKit
import SwiftUI
import TandemCore
import UniformTypeIdentifiers

struct PDFToolSheet: View {
    let tool: PDFTool
    @ObservedObject var pdf: PDFStudio
    var body: some View {
        content.alert("PDF", isPresented: Binding(get: { pdf.error != nil }, set: { if !$0 { pdf.error = nil } })) { Button("OK") {} } message: { Text(pdf.error ?? "") }
    }
    @ViewBuilder private var content: some View {
        switch tool {
        case .ranges: RangesTool(pdf: pdf)
        case .split: SplitTool(pdf: pdf)
        case .numbers: TextTool(pdf: pdf, isWatermark: false)
        case .watermark: TextTool(pdf: pdf, isWatermark: true)
        case .stamp: StampTool(pdf: pdf)
        case .picture: PictureTool(pdf: pdf)
        case .crop: CropTool(pdf: pdf)
        case .form: FormTool(pdf: pdf)
        case .attachments: AttachmentsTool(pdf: pdf)
        case .details: DetailsTool(pdf: pdf)
        case .protect: ProtectTool(pdf: pdf)
        case .retext: RetextTool(pdf: pdf)
        case .redact: RedactTool(pdf: pdf)
        case .sheets: SheetsTool(pdf: pdf, printing: false)
        case .print: SheetsTool(pdf: pdf, printing: true)
        }
    }
}
@MainActor private func chosenNote(_ p: PDFStudio) -> String { p.selection.isEmpty ? "Applies to all pages." : "Applies to the \(p.selection.count) selected pages." }

struct RangesTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var text = ""
    var body: some View {
        SmallSheet(title: "Arrange by Ranges", button: "Apply", ready: !text.isEmpty, go: { do { try pdf.arrange(text) } catch { pdf.tell(error.localizedDescription) } }) {
            Section { TextField("1-5 8 end-6", text: $text).font(.body.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never) } footer: {
                Text("The new document has these pages, in this order.\n\n1-5  first five pages\nend-1  all, backwards\n1-endodd  odd pages\n1-end~4-6  all but 4 to 6\n3east  page 3, turned right\nr2  second to last page")
            }
        }
    }
}
struct SplitTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var how = 0
    @State private var every = 1
    @State private var ranges = ""
    var body: some View {
        SmallSheet(title: "Split into Files", button: "Split", ready: how != 2 || !ranges.isEmpty, go: go) {
            Picker("Split", selection: $how) { Text("Every few pages").tag(0); Text("At bookmarks").tag(1); Text("By ranges").tag(2) }.pickerStyle(.inline).labelsHidden()
            if how == 0 { Stepper("\(every) \(every == 1 ? "page" : "pages") per file", value: $every, in: 1...500) }
            if how == 2 { TextField("1-3 4-8 9-end", text: $ranges).font(.body.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never) }
            Section {} footer: { Text("The parts go into a new folder next to this PDF.") }
        }
    }
    private func go() {
        let h: PDFTools.Split = how == 0 ? .every(every) : how == 1 ? .bookmarks : .ranges(ranges)
        let dir = FileNames.free(pdf.url.deletingLastPathComponent().appendingPathComponent(FileNames.withoutExtension(pdf.url.lastPathComponent) + " parts"))
        pdf.work({ s in
            let f = try PDFStudio.current(s), parts = try PDFTools.split(f, h)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            do { for p in parts { try PDFTools.arrange([f], p.pages).write(to: FileNames.free(dir.appendingPathComponent(p.name + ".pdf"))) } } catch { try? FileManager.default.removeItem(at: dir); throw error }
        }) { Workspace.shared.refresh(); pdf.tell("The parts are in “\(dir.lastPathComponent)”.") }
    }
}
struct TextTool: View {
    @ObservedObject var pdf: PDFStudio
    let isWatermark: Bool
    @State private var text = ""
    @State private var place = PDFTextStamp.Place.bottom
    @State private var size = 11.0
    @State private var opacity = 1.0
    @State private var first = 1
    @State private var under = false
    var body: some View {
        SmallSheet(title: isWatermark ? "Watermark" : "Page Numbers", button: "Add", ready: !text.isEmpty, go: go) {
            Section { TextField("Text", text: $text) } footer: { Text(isWatermark ? chosenNote(pdf) : "{page} is the number and {pages} the total. " + chosenNote(pdf)) }
            Picker("Position", selection: $place) { ForEach(PDFTextStamp.Place.allCases, id: \.self) { Text(name($0)).tag($0) } }
            LabeledContent("Size \(Int(size))") { Slider(value: $size, in: 6...120).frame(maxWidth: 200) }
            LabeledContent("Opacity \(Int(opacity * 100))%") { Slider(value: $opacity, in: 0.05...1).frame(maxWidth: 200) }
            if isWatermark { Toggle("Behind the page", isOn: $under) } else { Stepper("Start at \(first)", value: $first, in: 0...100_000) }
        }.onAppear { if text.isEmpty { if isWatermark { text = "DRAFT"; place = .diagonal; size = 72; opacity = 0.2 } else { text = "{page} / {pages}" } } }
    }
    private func name(_ p: PDFTextStamp.Place) -> String { switch p { case .topLeft: "Top left"; case .top: "Top"; case .topRight: "Top right"; case .center: "Center"; case .diagonal: "Diagonal"; case .bottomLeft: "Bottom left"; case .bottom: "Bottom"; case .bottomRight: "Bottom right" } }
    private func go() { let t = PDFTextStamp(text: text, place: place, size: size.rounded(), opacity: opacity, first: first), u = under, p = pdf.chosenPages; pdf.apply { try PDFTools.stampText($0, t, under: u, pages: p) } }
}
struct StampTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var picking = false
    @State private var data: Data?
    @State private var name = ""
    @State private var under = false
    @State private var each = false
    var body: some View {
        SmallSheet(title: "Stamp or Background", button: "Apply", ready: data != nil, go: { let d = data!, u = under, e = each, p = pdf.chosenPages; pdf.apply { try PDFTools.stamp($0, with: PDFFile(data: d), under: u, each: e, pages: p) } }) {
            Section { Button(name.isEmpty ? "Choose PDF…" : name) { picking = true } } footer: { Text("Its pages are scaled to fit. " + chosenNote(pdf)) }
            Picker("Place", selection: $under) { Text("On top (stamp)").tag(false); Text("Behind (background)").tag(true) }
            Picker("Use", selection: $each) { Text("First page everywhere").tag(false); Text("Page by page").tag(true) }
        }.fileImporter(isPresented: $picking, allowedContentTypes: [.pdf]) { r in if case .success(let u) = r { let ok = u.startAccessingSecurityScopedResource(); data = try? Data(contentsOf: u); name = data == nil ? "" : u.lastPathComponent; if ok { u.stopAccessingSecurityScopedResource() } } }
    }
}
struct CropTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var v = [0.0, 0, 0, 0]
    var body: some View {
        SmallSheet(title: "Crop", button: "Crop", ready: v.contains { $0 > 0 }, go: { let v = v, p = pdf.chosenPages; pdf.apply { try PDFTools.crop($0, left: v[0], top: v[1], right: v[2], bottom: v[3], pages: p) } }) {
            Section { ForEach(Array(["Left", "Top", "Right", "Bottom"].enumerated()), id: \.offset) { i, n in LabeledContent("\(n) \((v[i] / 72 * 25.4).formatted(.number.precision(.fractionLength(0)))) mm") { Slider(value: $v[i], in: 0...250).frame(maxWidth: 200) } } } footer: { Text("The cropped part is hidden, not deleted. " + chosenNote(pdf)) }
        }
    }
}
struct ProtectTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var open = ""
    @State private var owner = ""
    @State private var limit = false
    @State private var allow: PDFPermissions = [.print, .printHigh, .accessibility]
    private let choices: [(String, PDFPermissions)] = [("Printing", [.print, .printHigh]), ("Copying text", .copy), ("Filling in forms", .fillForms), ("Adding notes", .annotate), ("Changing pages", [.modify, .assemble])]
    var body: some View {
        SmallSheet(title: "Password and Limits", button: "Set", ready: limit ? !owner.isEmpty && owner != open : !open.isEmpty, go: go) {
            Section { SecureField("Password to open", text: $open).textContentType(.newPassword) } footer: { Text("AES-256. Applied when you save. There is no way to open the file without the password.") }
            Section { Toggle("Limit what readers may do", isOn: $limit); if limit { SecureField("Owner password", text: $owner).textContentType(.newPassword); ForEach(choices, id: \.0) { c in Toggle(c.0, isOn: Binding(get: { allow.isSuperset(of: c.1) }, set: { if $0 { allow.formUnion(c.1) } else { allow.subtract(c.1) } })) } } } footer: { if limit { Text("Limits rely on the reader app respecting them. The owner password lifts them and must differ from the first one.") } }
            if pdf.state.protection != nil { Button("Don't Protect", role: .destructive) { pdf.change { $0.protection = nil } } }
        }
    }
    private func go() { let p = PDFProtection(openPassword: open, ownerPassword: limit ? owner : "", permissions: limit ? allow : .all); pdf.change { $0.protection = p } }
}

struct FormTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var fields: [PDFField] = []
    @State private var values: [String: String] = [:]
    @State private var loaded = false
    @State private var flat = false
    @State private var picking = false
    var body: some View {
        SmallSheet(title: "Fill In Form", button: "Fill In", ready: !fields.isEmpty, go: go) {
            if loaded, fields.isEmpty { ContentUnavailableView("No Form Fields", systemImage: "list.bullet.rectangle", description: Text("Use Markup to write on this PDF instead.")) }
            ForEach(fields.filter { $0.kind != .button && $0.kind != .signature }) { f in row(f).disabled(f.readOnly) }
            if !fields.isEmpty {
                Section { Toggle("Make it permanent (flatten)", isOn: $flat) } footer: { Text("Flattened forms can't be changed any more.") }
                Section { Button("Fill from FDF File…") { picking = true }; Button("Save Data as FDF") { export() } }
            }
        }
        .task {
            let s = pdf.state
            do { fields = try await Task.detached { PDFTools.fields(try PDFStudio.current(s)) }.value; values = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a }) } catch { pdf.tell(error.localizedDescription) }
            loaded = true
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { r in
            guard case .success(let u) = r else { return }
            let ok = u.startAccessingSecurityScopedResource(); defer { if ok { u.stopAccessingSecurityScopedResource() } }
            do { for (k, v) in try PDFTools.parseFDF(Data(contentsOf: u)) where values[k] != nil { values[k] = v } } catch { pdf.tell(error.localizedDescription) }
        }
    }
    private func title(_ f: PDFField) -> String { (f.label.isEmpty ? f.name : f.label) + (f.required ? " *" : "") }
    private func bind(_ f: PDFField) -> Binding<String> { Binding(get: { values[f.name] ?? "" }, set: { v in values[f.name] = f.maxLength.flatMap { $0 > 0 ? String(v.prefix($0)) : nil } ?? v }) }
    @ViewBuilder private func row(_ f: PDFField) -> some View {
        switch f.kind {
        case .checkbox: Toggle(title(f), isOn: Binding(get: { !["", "Off"].contains(values[f.name] ?? "") }, set: { values[f.name] = $0 ? f.options.first ?? "Yes" : "Off" }))
        case .radio, .choice, .list: Picker(title(f), selection: bind(f)) { Text("None").tag(f.kind == .radio ? "Off" : ""); if !(values[f.name] ?? "").isEmpty, !f.options.contains(values[f.name]!), values[f.name] != "Off" { Text(values[f.name]!).tag(values[f.name]!) }; ForEach(Array(Set(f.options)).sorted { f.options.firstIndex(of: $0)! < f.options.firstIndex(of: $1)! }, id: \.self) { Text($0).tag($0) } }
        case .password: SecureField(title(f), text: bind(f))
        default: VStack(alignment: .leading, spacing: 2) { Text(title(f)).font(.caption).foregroundStyle(.secondary); TextField("", text: bind(f), axis: f.kind == .multiline ? .vertical : .horizontal).accessibilityLabel(title(f)) }
        }
    }
    private func go() { let old = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a }), new = values.filter { old[$0.key] != $0.value }, f = flat; if new.isEmpty, !f { return }; pdf.apply { try PDFTools.fill($0, new, flatten: f) } }
    private func export() {
        let u = FileNames.free(pdf.url.deletingPathExtension().appendingPathExtension("fdf")), v = values
        pdf.work({ s in try PDFTools.fdf(PDFFile(data: PDFTools.fill(PDFStudio.current(s), v))).write(to: u) }) { Workspace.shared.refresh(); pdf.tell("Saved as “\(u.lastPathComponent)”.") }
    }
}

struct AttachmentsTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var list: [PDFAttachment] = []
    @State private var picking = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                ForEach(list) { a in HStack { VStack(alignment: .leading) { Text(a.name); Text(Int64(a.size).formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary) }; Spacer(); Button("Save") { save(a) }.buttonStyle(.bordered).font(.footnote) } }
                    .onDelete { x in let names = Set(x.map { list[$0].name }); pdf.apply { try PDFTools.attach($0, add: [], remove: names) } }
            }
            .overlay { if list.isEmpty { ContentUnavailableView("No Attachments", systemImage: "paperclip", description: Text("Any file can travel inside a PDF.")) } }
            .navigationTitle("Attachments").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }; ToolbarItem(placement: .primaryAction) { Button("Attach…", systemImage: "plus") { picking = true } } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
                guard case .success(let u) = r else { return }
                var add: [(name: String, data: Data)] = []
                for x in u { let ok = x.startAccessingSecurityScopedResource(); if let d = try? Data(contentsOf: x) { add.append((x.lastPathComponent, d)) }; if ok { x.stopAccessingSecurityScopedResource() } }
                let items = add; pdf.apply { try PDFTools.attach($0, add: items) }
            }
            .task(id: pdf.state.sources.first.map { ObjectIdentifier($0.file) }) { let s = pdf.state; list = await Task.detached { (try? PDFStudio.current(s)).map(PDFTools.attachments) ?? [] }.value }
        }
    }
    private func save(_ a: PDFAttachment) {
        let u = FileNames.free(pdf.url.deletingLastPathComponent().appendingPathComponent(FileNames.safeRelative(a.name).map { ($0 as NSString).lastPathComponent } ?? "Attachment"))
        pdf.work({ s in try PDFTools.attachmentData(PDFStudio.current(s), a.id).write(to: u) }) { Workspace.shared.refresh(); dismiss() }
    }
}

struct DetailsTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var info: [String: String] = [:]
    @State private var old: [String: String] = [:]
    @State private var marks: [PDFBookmark] = []
    @State private var oldMarks: [PDFBookmark] = []
    @State private var report = ""
    private let keys = ["Title", "Author", "Subject", "Keywords", "Creator", "Producer"]
    var body: some View {
        SmallSheet(title: "Details and Bookmarks", button: "Apply", ready: info != old || marks != oldMarks, go: go) {
            Section("Details") { ForEach(keys + info.keys.filter { !keys.contains($0) }.sorted(), id: \.self) { k in LabeledContent(k) { TextField("None", text: Binding(get: { info[k] ?? "" }, set: { info[k] = $0 })).multilineTextAlignment(.trailing) } } }
            Section {
                ForEach($marks) { $m in
                    HStack(spacing: 8) {
                        TextField("Title", text: $m.title).padding(.leading, CGFloat(min(m.level - 1, 5)) * 14)
                        Menu { Button("Indent") { m.level += 1 }; Button("Outdent") { m.level = max(1, m.level - 1) } } label: { Image(systemName: "increase.indent") }.accessibilityLabel("Level")
                        TextField("–", value: Binding(get: { m.page.map { $0 + 1 } }, set: { m.page = $0.map { max(0, min(pdf.state.slots.count, $0) - 1) } }), format: .number).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 46).accessibilityLabel("Page")
                    }
                }.onDelete { marks.remove(atOffsets: $0) }.onMove { marks.move(fromOffsets: $0, toOffset: $1) }
                Button("Add Bookmark", systemImage: "plus") { marks.append(PDFBookmark(title: "New bookmark", level: 1, page: pdf.chosenPages?.min() ?? 0)) }
            } header: { Text("Bookmarks") } footer: { Text("The number is the page it opens.") }
            Section { ShareLink("Share Report", item: report) } footer: { Text("The same text as pdftk's dump_data.") }
        }
        .task {
            let s = pdf.state
            guard let r = try? await Task.detached(operation: { () -> ([String: String], [PDFBookmark], String) in let f = try PDFStudio.current(s); return (Dictionary(PDFTools.info(f).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a }), f.bookmarks, PDFTools.report(f)) }).value else { return }
            info = r.0; old = r.0; marks = r.1; oldMarks = r.1; report = r.2
        }
    }
    private func go() { let i = info.filter { old[$0.key] != $0.value }, m = marks == oldMarks ? nil : marks; pdf.apply { try PDFTools.update($0, info: i, bookmarks: m) } }
}

/// A picture or signature, dragged into place on the page.
struct PictureTool: View {
    @ObservedObject var pdf: PDFStudio
    @State private var picking = false
    @State private var image: UIImage?
    @State private var page = 0
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var width = 0.35
    @State private var white = true
    @Environment(\.dismiss) private var dismiss
    private var slot: PDFStudio.Slot { pdf.state.slots[min(page, pdf.state.slots.count - 1)] }
    /// The page's size as it is seen, in points.
    private var size: CGSize {
        guard let p = pdf.state.sources[slot.source].doc.page(at: slot.page) else { return CGSize(width: 612, height: 792) }
        let b = p.bounds(for: .cropBox), side = (p.rotation + slot.turn) % 180 != 0
        return side ? CGSize(width: b.height, height: b.width) : b.size
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                GeometryReader { g in
                    let s = size, z = min(g.size.width / s.width, g.size.height / s.height), w = s.width * z, h = s.height * z
                    ZStack(alignment: .topLeading) {
                        if let i = PDFStudio.image(pdf.state.sources[slot.source], slot.page, turn: slot.turn, side: 1200) { Image(uiImage: i).resizable().frame(width: w, height: h) }
                        if let image {
                            let iw = w * width
                            Image(uiImage: image).resizable().frame(width: iw, height: iw * image.size.height / image.size.width).blendMode(white ? .multiply : .normal)
                                .overlay(Rectangle().strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4])))
                                .position(x: center.x * w, y: center.y * h)
                                .gesture(DragGesture(coordinateSpace: .named("page")).onChanged { center = CGPoint(x: max(0, min(1, $0.location.x / w)), y: max(0, min(1, $0.location.y / h))) })
                        }
                    }.frame(width: w, height: h).coordinateSpace(name: "page").clipped().border(Color(.separator)).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Stepper("Page \(page + 1) of \(pdf.state.slots.count)", value: $page, in: 0...max(0, pdf.state.slots.count - 1))
                if image != nil { LabeledContent("Size") { Slider(value: $width, in: 0.05...1) }; Toggle("Make white see-through", isOn: $white) }
                Button(image == nil ? "Choose Picture…" : "Change Picture…") { picking = true }.buttonStyle(.bordered)
                if image == nil { Text("To sign with your finger, use Markup instead.").font(.footnote).foregroundStyle(.secondary) }
            }.padding()
            .navigationTitle("Signature or Picture").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }; ToolbarItem(placement: .confirmationAction) { Button("Place", action: go).disabled(image == nil) } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.image]) { r in if case .success(let u) = r { let ok = u.startAccessingSecurityScopedResource(); image = (try? Data(contentsOf: u)).flatMap(UIImage.init); if ok { u.stopAccessingSecurityScopedResource() } } }
        }.onAppear { page = pdf.chosenPages?.min() ?? 0 }
    }
    private func go() {
        guard let image else { return }
        let z = min(1, 1600 / max(image.size.width * image.scale, image.size.height * image.scale)), w = max(1, Int(image.size.width * image.scale * z)), h = max(1, Int(image.size.height * image.scale * z))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { b in
            guard let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            UIGraphicsPushContext(c); c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1); image.draw(in: CGRect(x: 0, y: 0, width: w, height: h)); UIGraphicsPopContext()
        }
        var rgb = Data(capacity: w * h * 3), alpha = Data(capacity: w * h)
        for i in stride(from: 0, to: px.count, by: 4) {
            var a = Int(px[i + 3]); var c = [0, 1, 2].map { a == 0 ? 0 : min(255, Int(px[i + $0]) * 255 / a) }
            if white {   // paper turns transparent, ink stays
                let k = 255 - c.min()!; if k < 255 { c = c.map { k == 0 ? 0 : max(0, 255 - (255 - $0) * 255 / k) }; a = a * k / 255 }
            }
            rgb.append(contentsOf: c.map { UInt8($0) }); alpha.append(UInt8(a))
        }
        let s = size, pw = s.width * width, ph = pw * image.size.height / image.size.width, x = center.x * s.width - pw / 2, y = center.y * s.height - ph / 2, n = page, r = rgb, al = alpha
        dismiss()
        pdf.apply { try PDFTools.placeImage($0, page: n, rgb: r, alpha: al, width: w, height: h, x: x, y: y, w: pw, h: ph) }
    }
}

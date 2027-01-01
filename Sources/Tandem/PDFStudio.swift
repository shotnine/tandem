import PDFKit
import QuickLook
import SwiftUI
import TandemCore
import UniformTypeIdentifiers

/// An open PDF. Every step gives a new state, so everything can be undone until it is saved.
@MainActor final class PDFStudio: ObservableObject {
    struct Source: @unchecked Sendable { let file: PDFFile, doc: PDFDocument, name: String }
    struct Slot: Identifiable, Hashable, Sendable { var id = UUID(); var source: Int, page: Int, turn = 0 }
    struct State: @unchecked Sendable { var sources: [Source] = [], slots: [Slot] = [], protection: PDFProtection? }

    let url: URL
    @Published private(set) var state = State()
    @Published var selection = Set<UUID>()
    @Published private(set) var busy = false
    @Published var error: String?
    @Published var needsPassword = false
    @Published private(set) var loaded = false
    @Published private(set) var changed = false
    private(set) var wasProtected = false
    private var past: [State] = [], future: [State] = []
    private var savedData: Data?
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var hasFullAccess: Bool { state.sources.allSatisfy { $0.file.hasFullAccess } }

    init(_ u: URL) { url = u }

    nonisolated static func source(_ d: Data, _ name: String, password: String? = nil) throws -> Source {
        let f = try PDFFile(data: d, password: password)
        guard let doc = PDFDocument(data: d) else {
            // Damaged files that only our reader understands are shown in repaired form.
            guard let r = PDFDocument(data: try PDFTools.resave(f)) else { throw TandemError("This PDF is too damaged to open.") }
            return Source(file: f, doc: r, name: name)
        }
        if doc.isLocked { doc.unlock(withPassword: password ?? "") }
        return Source(file: f, doc: doc, name: name)
    }
    func load(password: String? = nil) async {
        let u = url
        do {
            let s = try await Task.detached { try PDFStudio.source(Data(contentsOf: u), u.lastPathComponent, password: password) }.value
            wasProtected = s.file.isEncrypted
            state = State(sources: [s], slots: PDFStudio.slots(0, s.file.pageCount)); loaded = true; needsPassword = false
        } catch let e as TandemError where e == .needsPassword { needsPassword = true }
        catch let e as TandemError where e == .wrongPassword { needsPassword = true; error = e.message }
        catch { self.error = error.localizedDescription }
    }
    nonisolated static func slots(_ s: Int, _ n: Int) -> [Slot] { (0..<n).map { Slot(source: s, page: $0) } }

    func change(_ body: (inout State) -> Void) { past.append(state); if past.count > 40 { past.removeFirst() }; future = []; body(&state); changed = true; trim() }
    func undo() { guard let s = past.popLast() else { return }; future.append(state); state = s; changed = true; trim() }
    func redo() { guard let s = future.popLast() else { return }; past.append(state); state = s; changed = true; trim() }
    private func trim() { selection.formIntersection(state.slots.map(\.id)) }

    nonisolated static func isWhole(_ s: State) -> Bool { s.sources.count == 1 && s.slots.count == s.sources[0].file.pageCount && s.slots.enumerated().allSatisfy { $0 == $1.page && $1.turn % 360 == 0 } }
    nonisolated static func pages(_ s: State) -> [PDFPageRef] { s.slots.map { PDFPageRef(file: $0.source, page: $0.page, turn: $0.turn) } }
    /// The document as it stands now.
    nonisolated static func current(_ s: State) throws -> PDFFile {
        if isWhole(s) { return s.sources[0].file }
        return try PDFFile(data: PDFTools.arrange(s.sources.map(\.file), pages(s)))
    }
    nonisolated static func render(_ s: State, protect: Bool, streams: PDFOptions.Streams = .keep) throws -> Data {
        let o = PDFOptions(streams: streams, protection: protect ? s.protection : nil)
        return isWhole(s) ? try PDFTools.resave(s.sources[0].file, options: o) : try PDFTools.arrange(s.sources.map(\.file), pages(s), options: o)
    }

    /// Shows a message once a closing sheet is out of the way.
    func tell(_ s: String) { Task { try? await Task.sleep(for: .milliseconds(650)); error = s } }

    func work(_ body: @escaping @Sendable (State) throws -> Void, then: (() -> Void)? = nil) {
        let s = state; busy = true
        Task {
            do { try await Task.detached(priority: .userInitiated) { try body(s) }.value; busy = false; then?() } catch { busy = false; tell(error.localizedDescription) }
        }
    }
    /// Runs a tool on the current document and continues with its result.
    func apply(_ tool: @escaping @Sendable (PDFFile) throws -> Data) {
        let s = state; busy = true
        Task {
            do {
                let n = try await Task.detached(priority: .userInitiated) { try PDFStudio.source(tool(PDFStudio.current(s)), s.sources[0].name) }.value
                busy = false; replace(n)
            } catch { busy = false; tell(error.localizedDescription) }
        }
    }
    private func replace(_ n: Source) {
        let keep = state.slots.enumerated().filter { selection.contains($0.element.id) }.map(\.offset)
        change { $0.sources = [n]; $0.slots = PDFStudio.slots(0, n.file.pageCount) }
        if state.slots.count > (keep.max() ?? 0) { selection = Set(keep.map { state.slots[$0].id }) }
    }
    func take(_ d: Data) { do { replace(try PDFStudio.source(d, url.lastPathComponent)) } catch { self.error = error.localizedDescription } }

    // MARK: Pages
    var targets: Set<UUID> { selection.isEmpty ? Set(state.slots.map(\.id)) : selection }
    /// Chosen page positions for tools, or nil for all.
    var chosenPages: Set<Int>? { selection.isEmpty ? nil : Set(state.slots.indices.filter { selection.contains(state.slots[$0].id) }) }
    func rotate(_ by: Int) { let t = targets; change { for i in $0.slots.indices where t.contains($0.slots[i].id) { $0.slots[i].turn = ($0.slots[i].turn + by + 360) % 360 } } }
    func removeSelected() { let s = selection; guard s.count < state.slots.count else { error = "A PDF needs at least one page."; return }; change { $0.slots.removeAll { s.contains($0.id) } } }
    func duplicate() { let s = selection; change { st in st.slots = st.slots.flatMap { s.contains($0.id) ? [$0, Slot(source: $0.source, page: $0.page, turn: $0.turn)] : [$0] } } }
    func reverse() { change { $0.slots.reverse() } }
    func move(_ id: UUID, before target: UUID) {
        let set = selection.contains(id) ? selection : [id]
        guard !set.contains(target) else { return }
        let from = state.slots.firstIndex { $0.id == id } ?? 0, to = state.slots.firstIndex { $0.id == target } ?? 0
        change { s in
            let moving = s.slots.filter { set.contains($0.id) }
            s.slots.removeAll { set.contains($0.id) }
            let i = s.slots.firstIndex { $0.id == target } ?? s.slots.count
            s.slots.insert(contentsOf: moving, at: from < to ? min(i + 1, s.slots.count) : i)   // dropping further down lands after the page
        }
    }
    func insert(_ new: [Source]) {
        let at = state.slots.lastIndex { selection.contains($0.id) }.map { $0 + 1 } ?? state.slots.count
        change { s in
            var add: [Slot] = []
            for n in new { s.sources.append(n); add += PDFStudio.slots(s.sources.count - 1, n.file.pageCount) }
            s.slots.insert(contentsOf: add, at: at)
        }
    }
    func arrange(_ text: String) throws {
        let parts = try PageRanges.parse(text, counts: [state.slots.count])
        change { s in let old = s.slots; s.slots = parts.flatMap { $0 }.map { Slot(source: old[$0.page].source, page: old[$0.page].page, turn: (old[$0.page].turn + $0.turn) % 360) } }
    }

    func save(copy: Bool, then: @escaping () -> Void) {
        let u = copy ? FileNames.free(url.deletingLastPathComponent().appendingPathComponent(FileNames.withoutExtension(url.lastPathComponent) + " edited.pdf")) : url
        let s0 = state
        work({ s in try PDFStudio.render(s, protect: true).write(to: u, options: .atomic) }) { [self] in if copy { tell("Saved as “\(u.lastPathComponent)”.") } else { changed = false; wasProtected = s0.protection != nil }; Workspace.shared.refresh(); then() }
    }
    nonisolated(unsafe) private static let cache: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.countLimit = 300; return c }()
    /// PDFKit doesn't promise to draw one document from several threads at once.
    nonisolated private static let drawing = NSLock()
    nonisolated static func image(_ s: Source, _ page: Int, turn: Int, side: CGFloat) -> UIImage? {
        let key = "\(ObjectIdentifier(s.doc).hashValue)|\(page)|\(turn)|\(side)" as NSString
        if let i = cache.object(forKey: key) { return i }
        guard let p = s.doc.page(at: page) else { return nil }
        drawing.lock(); defer { drawing.unlock() }
        var i = p.thumbnail(of: CGSize(width: side, height: side), for: .cropBox)
        if turn != 0, let c = i.cgImage { i = UIImage(cgImage: c, scale: i.scale, orientation: turn == 90 ? .right : turn == 180 ? .down : .left) }
        cache.setObject(i, forKey: key); return i
    }
}

enum PDFTool: String, Identifiable {
    case ranges, split, numbers, watermark, stamp, picture, crop, form, attachments, details, protect, sheets, print, retext, redact
    var id: String { rawValue }
}

struct PDFStudioView: View {
    @StateObject private var pdf: PDFStudio
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var reading = true
    @State private var tool: PDFTool?
    @State private var password = ""
    @State private var askSave = false
    @State private var askUnprotected = false
    @State private var asCopy = false
    @State private var insert = false
    @State private var markup: MarkupFile?
    @State private var columns = 110.0
    private let printFirst: Bool
    init(url: URL, printFirst: Bool = false) { _pdf = StateObject(wrappedValue: PDFStudio(url)); self.printFirst = printFirst }

    var body: some View {
        NavigationStack {
            Group {
                if pdf.needsPassword { unlock }
                else if !pdf.loaded { if let e = pdf.error { ContentUnavailableView("Can't Open This PDF", systemImage: "exclamationmark.triangle", description: Text(e)) } else { ProgressView() } }
                else if reading { Reader(state: pdf.state) }
                else { grid }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { if pdf.busy { ProgressView().controlSize(.large).padding(28).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) } }
            .navigationTitle(pdf.url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
            .toolbar { bars }
            .disabled(pdf.busy)
        }
        .task { await pdf.load() }
        .onChange(of: pdf.loaded) { if pdf.loaded, printFirst { tool = .print } }
        .sheet(item: $tool) { PDFToolSheet(tool: $0, pdf: pdf) }
        .fullScreenCover(item: $markup) { m in MarkupView(url: m.url) { pdf.take($0) }.ignoresSafeArea() }
        .fileImporter(isPresented: $insert, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: true) { r in if case .success(let u) = r { add(u) } }
        .alert("PDF", isPresented: Binding(get: { pdf.error != nil && tool == nil && (pdf.loaded || pdf.needsPassword) }, set: { if !$0 { pdf.error = nil } })) { Button("OK") {} } message: { Text(pdf.error ?? "") }
        .confirmationDialog("Save your changes?", isPresented: $askSave, titleVisibility: .visible) { Button("Save") { save(false, close: true) }; Button("Discard Changes", role: .destructive) { dismiss() } }
        .confirmationDialog("Save without the password?", isPresented: $askUnprotected, titleVisibility: .visible) {
            Button("Set a Password…") { tool = .protect }
            Button("Save Without Password", role: .destructive) { pdf.save(copy: asCopy) {} }
        } message: { Text("This PDF was protected. Changed files need their password set again.") }
    }

    @ToolbarContentBuilder private var bars: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { if pdf.changed { askSave = true } else { dismiss() } } }
        if pdf.loaded {
            ToolbarItemGroup(placement: .primaryAction) {
                toolsMenu
                Menu { Button("Save", systemImage: "square.and.arrow.down") { save(false, close: false) }.disabled(!pdf.changed); Button("Save as Copy", systemImage: "doc.on.doc") { save(true, close: false) } } label: { Text("Save").fontWeight(.semibold) } primaryAction: { save(false, close: false) }.disabled(!pdf.changed)
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Picker("View", selection: $reading) { Text("Read").tag(true); Text("Pages").tag(false) }.pickerStyle(.segmented).frame(width: 140)
                Spacer()
                Button { pdf.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(!pdf.canUndo).accessibilityLabel("Undo")
                Button { pdf.redo() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(!pdf.canRedo).accessibilityLabel("Redo")
                Spacer()
                if reading { Button { startMarkup() } label: { Label("Markup", systemImage: "pencil.tip.crop.circle") } }
                else {
                    Button { pdf.rotate(90) } label: { Image(systemName: "rotate.right") }.accessibilityLabel(pdf.selection.isEmpty ? "Turn all pages" : "Turn selected pages")
                    Button { insert = true } label: { Image(systemName: "doc.badge.plus") }.accessibilityLabel("Insert pages")
                    Button(role: .destructive) { pdf.removeSelected() } label: { Image(systemName: "trash") }.disabled(pdf.selection.isEmpty).accessibilityLabel("Delete selected pages")
                }
            }
        }
    }
    private var toolsMenu: some View {
        Menu {
            Button("Print…", systemImage: "printer") { tool = .print }
            Section(pdf.selection.isEmpty ? "All pages" : "\(pdf.selection.count) selected") {
                Button("Turn Right", systemImage: "rotate.right") { pdf.rotate(90) }; Button("Turn Left", systemImage: "rotate.left") { pdf.rotate(270) }
                if !pdf.selection.isEmpty { Button("Duplicate Pages", systemImage: "plus.square.on.square") { pdf.duplicate() }; Button("Extract to New PDF", systemImage: "arrow.up.doc") { extract() } }
                Button("Insert PDF or Pictures…", systemImage: "doc.badge.plus") { insert = true }
                Button("Reverse Order", systemImage: "arrow.up.arrow.down") { pdf.reverse() }
                Button("Arrange by Ranges…", systemImage: "list.number") { tool = .ranges }
                Button("Split into Files…", systemImage: "scissors") { tool = .split }
                Button("Pages per Sheet…", systemImage: "rectangle.split.2x2") { tool = .sheets }
            }
            Section {
                Button("Markup", systemImage: "pencil.tip.crop.circle") { startMarkup() }
                Button("Edit Text…", systemImage: "character.cursor.ibeam") { tool = .retext }
                Button("Redact…", systemImage: "rectangle.fill.on.rectangle.fill") { tool = .redact }
                Button("Fill In Form…", systemImage: "list.bullet.rectangle") { tool = .form }
                Button("Add Signature or Picture…", systemImage: "signature") { tool = .picture }
                Button("Page Numbers…", systemImage: "number") { tool = .numbers }
                Button("Watermark…", systemImage: "drop") { tool = .watermark }
                Button("Stamp or Background PDF…", systemImage: "square.on.square") { tool = .stamp }
                Button("Crop…", systemImage: "crop") { tool = .crop }
            }
            Section {
                Button("Details and Bookmarks…", systemImage: "info.circle") { tool = .details }
                Button("Attachments…", systemImage: "paperclip") { tool = .attachments }
                Button("Password and Limits…", systemImage: "lock") { tool = .protect }
                if !pdf.hasFullAccess { Button("Unlock with Owner Password…", systemImage: "key") { password = ""; pdf.needsPassword = true } }
            }
            Menu("More", systemImage: "wrench.and.screwdriver") {
                Button("Flatten Forms and Notes") { pdf.apply { try PDFTools.flatten($0) } }
                Button("Compress") { pdf.apply { try PDFTools.resave($0, options: .init(streams: .compress)) } }
                Button("Uncompress for Text Editors") { pdf.apply { try PDFTools.resave($0, options: .init(streams: .uncompress)) } }
                Button("Repair") { pdf.apply { try PDFTools.resave($0) } }
            }
        } label: { Label("Tools", systemImage: "wand.and.stars") }
    }
    private var unlock: some View {
        Form {
            Section { SecureField("Password", text: $password).onSubmit { Task { await pdf.load(password: password) } } } header: { Text("This PDF is protected") } footer: { Text("The owner password allows all changes.") }
            Button("Open") { Task { await pdf.load(password: password) } }.disabled(password.isEmpty)
        }
    }
    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: columns), spacing: 12)], spacing: 16) {
                ForEach(Array(pdf.state.slots.enumerated()), id: \.element.id) { i, s in
                    PageCell(source: pdf.state.sources[s.source], slot: s, number: i + 1, selected: pdf.selection.contains(s.id), side: columns)
                        .onTapGesture { if pdf.selection.remove(s.id) == nil { pdf.selection.insert(s.id) } }
                        .draggable(s.id.uuidString) { PageCell(source: pdf.state.sources[s.source], slot: s, number: i + 1, selected: false, side: 80).frame(width: 80) }
                        .dropDestination(for: String.self) { x, _ in guard let d = x.first.flatMap(UUID.init) else { return false }; withAnimation(.snappy) { pdf.move(d, before: s.id) }; return true }
                }
            }.padding(14)
            HStack { Button(pdf.selection.count == pdf.state.slots.count ? "Select None" : "Select All") { pdf.selection = pdf.selection.count == pdf.state.slots.count ? [] : Set(pdf.state.slots.map(\.id)) }; Spacer(); Text("Drag pages to reorder").foregroundStyle(.secondary); Spacer(); Button(columns > 130 ? "Smaller" : "Larger") { withAnimation { columns = columns > 130 ? 80 : columns > 90 ? 170 : 110 } } }.font(.footnote).padding()
        }.background(Color(.secondarySystemBackground))
    }

    private func save(_ copy: Bool, close: Bool) {
        if pdf.wasProtected, pdf.state.protection == nil { asCopy = copy; askUnprotected = true; return }
        pdf.save(copy: copy) { if close { dismiss() } }
    }
    private func add(_ urls: [URL]) {
        var new: [PDFStudio.Source] = []
        for u in urls {
            let ok = u.startAccessingSecurityScopedResource(); defer { if ok { u.stopAccessingSecurityScopedResource() } }
            do { let d = try Item.kind(u.lastPathComponent, folder: false) == .image ? PDFImages.make([u]) : Data(contentsOf: u); new.append(try PDFStudio.source(d, u.lastPathComponent)) } catch { pdf.error = "“\(u.lastPathComponent)”: \(error.localizedDescription)" }
        }
        if !new.isEmpty { pdf.insert(new); reading = false }
    }
    private func extract() {
        let chosen = pdf.selection, u = FileNames.free(pdf.url.deletingLastPathComponent().appendingPathComponent(FileNames.withoutExtension(pdf.url.lastPathComponent) + " pages.pdf"))
        pdf.work({ s in try PDFTools.arrange(s.sources.map(\.file), PDFStudio.pages(PDFStudio.State(sources: s.sources, slots: s.slots.filter { chosen.contains($0.id) }))).write(to: u, options: .atomic) }) { ws.refresh(); pdf.tell("Saved as “\(u.lastPathComponent)”.") }
    }
    private func startMarkup() {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        pdf.work({ s in try PDFStudio.render(s, protect: false).write(to: u) }) { markup = MarkupFile(url: u) }
    }
}
struct MarkupFile: Identifiable { let url: URL; var id: URL { url } }

struct PageCell: View {
    let source: PDFStudio.Source, slot: PDFStudio.Slot, number: Int, selected: Bool, side: Double
    @State private var image: UIImage?
    var body: some View {
        VStack(spacing: 5) {
            ZStack { if let image { Image(uiImage: image).resizable().scaledToFit().border(Color(.separator), width: 0.5) } else { Color(.tertiarySystemFill) } }
                .frame(height: side * 1.35).padding(5)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3))
                .overlay(alignment: .topTrailing) { if selected { Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor).font(.title3).padding(8) } }
            Text("\(number)").font(.caption.monospacedDigit()).foregroundStyle(selected ? Color.accentColor : .secondary)
        }
        .contentShape(Rectangle()).accessibilityElement().accessibilityLabel("Page \(number)").accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .task(id: "\(slot)|\(side)|\(ObjectIdentifier(source.doc).hashValue)") { let s = source, t = slot, w = side * 2.5; image = await Task.detached { PDFStudio.image(s, t.page, turn: t.turn, side: w) }.value }
    }
}

/// The finished document, for reading, searching and copying text.
struct Reader: View {
    let state: PDFStudio.State
    @State private var doc: PDFDocument?
    var body: some View {
        ZStack { if let doc { PDFKitView(doc: doc) } else { ProgressView() } }
            .task(id: state.slots.map(\.id).hashValue ^ state.slots.map(\.turn).hashValue ^ (state.sources.first.map { ObjectIdentifier($0.doc).hashValue } ?? 0)) {
                let s = state
                doc = PDFStudio.isWhole(s) ? s.sources[0].doc : await Task.detached { (try? PDFStudio.render(s, protect: false)).flatMap { PDFDocument(data: $0) } }.value
            }
    }
}
/// Asks the reader to show a page. Each one counts once, so the reader can be scrolled freely afterwards.
struct PDFJump: Equatable { let id = UUID(); let page: Int }
struct PDFKitView: UIViewRepresentable {
    let doc: PDFDocument
    var jump: PDFJump?
    final class C { var last: UUID? }
    func makeCoordinator() -> C { C() }
    func makeUIView(context: Context) -> PDFView { let v = PDFView(); v.autoScales = true; v.displayMode = .singlePageContinuous; v.isFindInteractionEnabled = true; v.document = doc; return v }
    func updateUIView(_ v: PDFView, context: Context) {
        if v.document !== doc { let p = v.currentPage.flatMap { v.document?.index(for: $0) }; v.document = doc; if let p, let q = doc.page(at: min(p, doc.pageCount - 1)) { v.go(to: q) } }
        if let jump, context.coordinator.last != jump.id { context.coordinator.last = jump.id; if let q = doc.page(at: min(jump.page, doc.pageCount - 1)) { v.go(to: q) } }
    }
}

/// Apple's own Markup: drawing, highlighting, text, shapes and signatures.
struct MarkupView: UIViewControllerRepresentable {
    let url: URL
    let done: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    func makeCoordinator() -> C { C(self) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let q = QLPreviewController(); q.dataSource = context.coordinator; q.delegate = context.coordinator
        q.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [c = context.coordinator] _ in c.finish() })
        context.coordinator.q = q
        return UINavigationController(rootViewController: q)
    }
    func updateUIViewController(_ c: UINavigationController, context: Context) {}
    final class C: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let p: MarkupView; weak var q: QLPreviewController?; var changed = false
        init(_ p: MarkupView) { self.p = p }
        func numberOfPreviewItems(in c: QLPreviewController) -> Int { 1 }
        func previewController(_ c: QLPreviewController, previewItemAt i: Int) -> QLPreviewItem { p.url as NSURL }
        func previewController(_ c: QLPreviewController, editingModeFor i: QLPreviewItem) -> QLPreviewItemEditingMode { .updateContents }
        func previewController(_ c: QLPreviewController, didUpdateContentsOf i: QLPreviewItem) { changed = true }
        func finish() {
            q?.setEditing(false, animated: true)
            // The last strokes are written shortly after editing ends.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in if changed, let d = try? Data(contentsOf: p.url) { p.done(d) }; try? FileManager.default.removeItem(at: p.url); p.dismiss() }
        }
    }
}

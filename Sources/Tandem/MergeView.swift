import PDFKit
import SwiftUI
import TandemCore

/// Files on their way into one PDF, and the pages they give.
@MainActor final class Merge: ObservableObject {
    struct File: Identifiable {
        enum State { case loading, ready(PDFStudio.Source), locked, failed(String) }
        let id = UUID(), url: URL
        var state = State.loading
        var name: String { url.lastPathComponent }
        var source: PDFStudio.Source? { if case .ready(let s) = state { s } else { nil } }
        var needsPassword: Bool { if case .locked = state { true } else { false } }
    }
    struct Page: Identifiable, Hashable { let id: String, file: UUID, page: Int; var turn: Int }
    /// What the preview is made from.
    struct Plan: Hashable { var files: [UUID], pages: [PDFPageRef], marks: Bool, layout: PDFSheetLayout? }

    @Published private(set) var files: [File] = []
    @Published private(set) var pages: [Page] = []
    /// Pages were moved, turned or removed by hand, so the files no longer decide their order.
    @Published private(set) var byHand = false
    @Published private(set) var problem: String?
    @Published var error: String?
    @Published var ranges = "" { didSet { if ranges != oldValue { rebuild() } } }
    @Published var shuffle = false { didSet { if shuffle != oldValue { rebuild() } } }
    var isReady: Bool { !pages.isEmpty && problem == nil && files.allSatisfy { $0.source != nil } }

    func add(_ urls: [URL]) {
        let new = urls.map { File(url: $0) }; files += new
        Task { for f in new { await load(f.id) } }
    }
    func load(_ id: UUID, password: String? = nil) async {
        guard let f = files.first(where: { $0.id == id }) else { return }
        let u = f.url, state: File.State
        do {
            state = .ready(try await Task.detached(priority: .userInitiated) {
                let ok = u.startAccessingSecurityScopedResource(); defer { if ok { u.stopAccessingSecurityScopedResource() } }
                return try PDFStudio.source(Item.kind(u.lastPathComponent, folder: false) == .image ? PDFImages.make([u]) : Data(contentsOf: u), u.lastPathComponent, password: password)
            }.value)
        } catch let e as TandemError where e == .needsPassword { state = .locked }
        catch let e as TandemError where e == .wrongPassword { state = .locked; error = e.message }
        catch { state = .failed(error.localizedDescription) }
        guard let i = files.firstIndex(where: { $0.id == id }) else { return }   // removed meanwhile
        files[i].state = state
        if byHand, let s = files[i].source { pages += (0..<s.file.pageCount).map { Page(id: "\(id)-\($0)-0", file: id, page: $0, turn: 0) } } else if !byHand { rebuild() }
    }
    /// Pages in the order of the files, or as the ranges say.
    func rebuild() {
        byHand = false; problem = nil
        let ready = files.compactMap(\.source)
        guard !files.isEmpty, ready.count == files.count else { pages = []; return }
        do {
            let parts = try PageRanges.parse(ranges, counts: ready.map(\.file.pageCount)), refs = shuffle ? PageRanges.shuffle(parts) : parts.flatMap { $0 }
            var used: [PDFPageRef: Int] = [:]
            pages = refs.map { r in let n = used[r, default: 0]; used[r] = n + 1; return Page(id: "\(files[r.file].id)-\(r.page)-\(r.turn)-\(n)", file: files[r.file].id, page: r.page, turn: r.turn) }
        } catch { pages = []; problem = error.localizedDescription }
    }
    func moveFiles(_ from: IndexSet, _ to: Int) { files.move(fromOffsets: from, toOffset: to); rebuild() }
    func remove(_ id: UUID) { files.removeAll { $0.id == id }; if byHand { pages.removeAll { $0.file == id } } else { rebuild() } }
    func movePages(_ from: IndexSet, _ to: Int) { byHand = true; pages.move(fromOffsets: from, toOffset: to) }
    func remove(page id: String) { byHand = true; pages.removeAll { $0.id == id } }
    func turn(_ id: String) { guard let i = pages.firstIndex(where: { $0.id == id }) else { return }; byHand = true; pages[i].turn = (pages[i].turn + 90) % 360 }

    func plan(marks: Bool, layout: PDFSheetLayout?) -> Plan {
        let ready = files.filter { $0.source != nil }, index = Dictionary(uniqueKeysWithValues: ready.enumerated().map { ($1.id, $0) })
        return Plan(files: ready.map(\.id), pages: pages.compactMap { p in index[p.file].map { PDFPageRef(file: $0, page: p.page, turn: p.turn) } }, marks: marks, layout: layout)
    }
    func make(_ p: Plan, _ control: JobControl) async throws -> Data {
        let chosen = p.files.compactMap { id in files.first { $0.id == id } }, sources = chosen.compactMap(\.source), titles = p.marks ? chosen.map { FileNames.withoutExtension($0.name) } : nil
        return try await Task.detached(priority: .userInitiated) {
            let d = try PDFTools.arrange(sources.map(\.file), p.pages, titles: titles, control: control)
            return try p.layout.map { try PDFTools.sheets(PDFFile(data: d), $0, control: control) } ?? d
        }.value
    }
}

/// Combining with a preview. The sidebar orders whole files or single pages.
struct MergeView: View {
    let urls: [URL], dir: URL
    @StateObject private var merge = Merge()
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var width
    @AppStorage("paper") private var paper = PDFSheetLayout.Paper.usual
    @State private var byPage = false
    @State private var sidebar = true
    @State private var marks = true
    @State private var perSheet = 1
    @State private var name = "Combined"
    @State private var naming = false
    @State private var options = false
    @State private var adding = false
    @State private var unlocking: UUID?
    @State private var password = ""
    @State private var doc: PDFDocument?
    @State private var data: Data?
    @State private var problem: String?
    @State private var working = true
    @State private var jump: PDFJump?

    private var plan: Merge.Plan { merge.plan(marks: marks, layout: perSheet > 1 ? PDFSheetLayout(perSheet: perSheet, paper: paper) : nil) }
    private var wide: Bool { width == .regular }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                if sidebar { side.frame(width: wide ? 240 : 138); Divider() }
                preview
            }
            .navigationTitle("Combine").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { withAnimation { sidebar.toggle() } } label: { Image(systemName: "sidebar.left") }.accessibilityLabel(sidebar ? "Hide sidebar" : "Show sidebar")
                    Button { options = true } label: { Image(systemName: "slider.horizontal.3") }.accessibilityLabel("Options")
                    Button("Combine") { naming = true }.fontWeight(.semibold).disabled(working || data == nil || !merge.isReady)
                }
            }
        }
        .onAppear { if merge.files.isEmpty { merge.add(urls) } }
        .task(id: plan) { await update(plan) }
        .sheet(isPresented: $options) { optionsSheet }
        .fileImporter(isPresented: $adding, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: true) { r in if case .success(let u) = r { merge.add(u) } }
        .alert("Name", isPresented: $naming) { TextField("Name", text: $name); Button("Cancel", role: .cancel) {}; Button("Combine", action: save) } message: { Text("The new PDF goes next to the first files you chose.") }
        .alert("Password", isPresented: Binding(get: { unlocking != nil }, set: { if !$0 { unlocking = nil } }), presenting: unlocking) { id in
            SecureField("Password", text: $password); Button("Cancel", role: .cancel) {}; Button("Open") { let p = password; Task { await merge.load(id, password: p) } }
        } message: { _ in Text("This file is protected.") }
        .alert("Combine", isPresented: Binding(get: { merge.error != nil }, set: { if !$0 { merge.error = nil } })) { Button("OK") {} } message: { Text(merge.error ?? "") }
    }

    // MARK: Sidebar

    private var side: some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $byPage) { Text("Files").tag(false); Text("Pages").tag(true) }.pickerStyle(.segmented).padding(8)
            List {
                if byPage {
                    ForEach(Array(merge.pages.enumerated()), id: \.element.id) { i, p in pageRow(i, p) }.onMove { merge.movePages($0, $1) }
                } else {
                    ForEach(Array(merge.files.enumerated()), id: \.element.id) { i, f in fileRow(i, f) }.onMove { merge.moveFiles($0, $1) }
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            Divider()
            VStack(spacing: 6) {
                if merge.byHand { Button("Reset Page Order") { withAnimation { merge.rebuild() } } }
                Button { adding = true } label: { Label("Add Files", systemImage: "plus") }
                Text(merge.byHand && !byPage ? "Moving a file resets the page order" : "Hold and drag to reorder").font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }.font(.footnote.weight(.medium)).buttonStyle(.borderless).padding(8)
        }.background(Color(.systemBackground))
    }
    private func fileRow(_ i: Int, _ f: Merge.File) -> some View {
        Button {
            if f.needsPassword { password = ""; unlocking = f.id } else if case .failed(let e) = f.state { merge.error = e } else if let p = merge.pages.firstIndex(where: { $0.file == f.id }) { show(p) }
        } label: {
            VStack(spacing: 4) {
                switch f.state {
                case .ready(let s): PageThumb(source: s, page: 0, turn: 0, side: wide ? 120 : 84)
                case .loading: ProgressView().frame(height: 84)
                case .locked: Image(systemName: "lock.fill").font(.title2).foregroundStyle(.orange).frame(height: 60)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.red).frame(height: 60)
                }
                Text("\(Text(PageRanges.handle(i)).fontWeight(.bold).foregroundStyle(.secondary)) \(f.name)").font(.caption).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
                Text(note(f)).font(.caption2).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain).listRowInsets(EdgeInsets(top: 8, leading: 6, bottom: 8, trailing: 6))
        .swipeActions { Button("Remove", systemImage: "trash", role: .destructive) { merge.remove(f.id) }.labelStyle(.iconOnly) }
    }
    private func note(_ f: Merge.File) -> String {
        switch f.state { case .ready(let s): s.file.pageCount == 1 ? "1 page" : "\(s.file.pageCount) pages"; case .loading: "Opening…"; case .locked: "Tap for password"; case .failed: "Can't be opened" }
    }
    private func pageRow(_ i: Int, _ p: Merge.Page) -> some View {
        let f = merge.files.firstIndex { $0.id == p.file }
        return Button { show(i) } label: {
            VStack(spacing: 4) {
                if let f, let s = merge.files[f].source { PageThumb(source: s, page: p.page, turn: p.turn, side: wide ? 120 : 84) }
                Text("\(i + 1)").font(.caption.monospacedDigit()) + Text("  \(f.map(PageRanges.handle) ?? "")\(p.page + 1)").font(.caption2.monospaced()).foregroundColor(.secondary)
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("Page \(i + 1), from \(f.map { merge.files[$0].name } ?? "")").listRowInsets(EdgeInsets(top: 8, leading: 6, bottom: 8, trailing: 6))
        .swipeActions { Button("Remove", systemImage: "trash", role: .destructive) { merge.remove(page: p.id) }.labelStyle(.iconOnly) }
        .swipeActions(edge: .leading) { Button("Turn", systemImage: "rotate.right") { merge.turn(p.id) }.tint(.blue).labelStyle(.iconOnly) }
    }
    private func show(_ page: Int) { jump = PDFJump(page: page / perSheet) }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            Color(.secondarySystemBackground)
            if let p = merge.problem ?? problem { ContentUnavailableView("No Preview", systemImage: "doc.questionmark", description: Text(p)) }
            else if merge.files.isEmpty { ContentUnavailableView("No Files", systemImage: "doc.on.doc", description: Text("Add PDFs or pictures.")) }
            else if let doc, !merge.pages.isEmpty { PDFKitView(doc: doc, jump: jump).opacity(working ? 0.6 : 1) }
            else if merge.files.contains(where: \.needsPassword) { ContentUnavailableView("Password Needed", systemImage: "lock", description: Text("Tap the locked file in the sidebar.")) }
            else if !working, merge.files.allSatisfy({ $0.source != nil }) { ContentUnavailableView("No Pages", systemImage: "doc") }
            else if merge.files.contains(where: { if case .failed = $0.state { true } else { false } }) { ContentUnavailableView("A File Can't Be Opened", systemImage: "exclamationmark.triangle", description: Text("Remove it from the sidebar to continue.")) }
            else { ProgressView() }
        }
        .overlay(alignment: .bottom) {
            if let n = doc?.pageCount, !merge.pages.isEmpty, merge.problem == nil, problem == nil { Text("\(n) \(perSheet > 1 ? (n == 1 ? "sheet" : "sheets") : (n == 1 ? "page" : "pages"))").font(.caption.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 5).background(.regularMaterial, in: Capsule()).padding(8) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func update(_ p: Merge.Plan) async {
        working = true; data = nil
        if p.pages.isEmpty { doc = nil; problem = nil; working = false; return }
        try? await Task.sleep(for: .milliseconds(200))
        if Task.isCancelled { return }
        let control = JobControl()
        do {
            let d = try await withTaskCancellationHandler { try await merge.make(p, control) } onCancel: { control.cancel() }
            if Task.isCancelled { return }
            guard let new = PDFDocument(data: d) else { throw TandemError("The preview couldn't be made.") }
            doc = new; data = d; problem = nil
        } catch { if Task.isCancelled { return }; problem = error.localizedDescription }
        working = false
    }
    private var optionsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("All pages", text: $merge.ranges).font(.body.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Toggle("Take turns between ranges", isOn: $merge.shuffle)
                } header: { Text("Pages") } footer: { Text("Like in pdftk: “A1-5 B Cend-1” or “A1-endeast”. Taking turns joins front and back scans: “A Bend-1”." + (merge.byHand ? "\n\nChanging this replaces the order you made by hand." : "") + (merge.problem.map { "\n\n" + $0 } ?? "")) }
                Section {
                    Picker("Pages per sheet", selection: $perSheet) { ForEach(PDFSheetLayout.counts, id: \.self) { Text("\($0)").tag($0) } }
                    if perSheet > 1 { Picker("Paper", selection: $paper) { ForEach(PDFSheetLayout.Paper.allCases, id: \.self) { Text($0.name).tag($0) } } }
                }
                Section { Toggle("Bookmark for each file", isOn: $marks) }
            }
            .navigationTitle("Options").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { options = false } } }
        }.presentationDetents([.medium, .large])
    }
    /// Writes exactly what the preview shows.
    private func save() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard let data, !n.isEmpty, !n.contains("/") else { merge.error = "Choose a name without “/”."; return }
        let dst = FileNames.free(dir.appendingPathComponent(n + ".pdf")), count = merge.pages.count
        dismiss()
        ws.jobs.run("Combining", { _ in
            try data.write(to: dst, options: .atomic)
            return .init(message: "Created “\(dst.lastPathComponent)” with \(count) pages", made: [dst])
        })
    }
}

struct PageThumb: View {
    let source: PDFStudio.Source, page: Int, turn: Int, side: Double
    @State private var image: UIImage?
    var body: some View {
        ZStack { if let image { Image(uiImage: image).resizable().scaledToFit().border(Color(.separator), width: 0.5) } else { Color(.tertiarySystemFill).frame(width: side * 0.75) } }
            .frame(height: side)
            .task(id: "\(page)|\(turn)|\(side)") { let s = source, p = page, t = turn, w = side * 2.5; image = await Task.detached { PDFStudio.image(s, p, turn: t, side: w) }.value }
    }
}

import UniformTypeIdentifiers
import SwiftUI
import TandemCore

struct SheetContent: View {
    let kind: Workspace.SheetKind
    var body: some View {
        switch kind {
        case .compress(let i, let p): CompressSheet(items: i, pane: p)
        case .extract(let i, let p): ExtractSheet(items: i, pane: p)
        case .convert(let u, let d): ConvertSheet(urls: u, dir: d)
        case .merge(let u, let d): MergeSheet(urls: u, dir: d)
        case .pdf(let u): PDFStudioView(url: u).interactiveDismissDisabled()
        case .text(let u): TextEditorView(url: u)
        case .tags(let u): MetadataView(urls: u)
        case .info(let i): InfoSheet(item: i)
        case .rename(let i, let p): NameSheet(title: "Rename", button: "Rename", name: i.name) { Workspace.shared.rename(i, in: p, to: $0) }
        case .newFolder(let p): NameSheet(title: "New Folder", button: "Create", name: "New Folder") { Workspace.shared.newFolder($0, in: p) }
        case .password(let p, let then): PasswordSheet(pane: p, then: then)
        case .jobs: JobsSheet()
        case .settings: SettingsSheet()
        }
    }
}

/// A small form with Cancel and one main button.
struct SmallSheet<C: View>: View {
    let title: String, button: String, ready: Bool
    let go: () -> Void
    @ViewBuilder var content: C
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form { content }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button(button) { dismiss(); go() }.disabled(!ready) }
                }
        }.presentationDetents([.medium, .large])
    }
}

struct NameSheet: View {
    let title: String, button: String
    @State var name: String
    let done: (String) -> Void
    @FocusState private var focus: Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        SmallSheet(title: title, button: button, ready: !name.trimmingCharacters(in: .whitespaces).isEmpty, go: { done(name) }) {
            TextField("Name", text: $name).focused($focus).autocorrectionDisabled().onSubmit { dismiss(); done(name) }.onAppear { focus = true }
        }.presentationDetents([.height(200), .medium])
    }
}

struct PasswordSheet: View {
    @ObservedObject var pane: Pane
    let then: () -> Void
    @State private var text = ""
    @State private var wrong = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section { SecureField("Password", text: $text).textContentType(.password).onSubmit(check) } footer: { Text(wrong ? "That password doesn't open this archive." : "This archive is protected.").foregroundStyle(wrong ? .red : .secondary) }
            }.navigationTitle("Password").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }; ToolbarItem(placement: .confirmationAction) { Button("Open", action: check).disabled(text.isEmpty) } }
        }.presentationDetents([.height(220), .medium])
    }
    private func check() {
        guard let m = pane.mount, let e = m.reader.entries.filter({ $0.isEncrypted && !$0.isDirectory }).min(by: { $0.packedSize < $1.packedSize }) else { return dismiss() }
        let pw = text
        Task {
            do { try await Task.detached { try m.reader.read(e, password: pw) { _ in } }.value; m.password = pw; dismiss(); try? await Task.sleep(for: .milliseconds(400)); then() }
            catch { wrong = true }
        }
    }
}

struct CompressSheet: View {
    let items: [Item], pane: Pane
    enum Kind: String, CaseIterable, Identifiable { case zip = "Zip", tgz = "Tar.gz", tar = "Tar"; var id: String { rawValue }; var ext: String { self == .zip ? "zip" : self == .tar ? "tar" : "tar.gz" } }
    @State private var name = ""
    @State private var kind = Kind.zip
    @State private var password = ""
    @State private var level = 6.0
    @State private var across = false
    @EnvironmentObject var ws: Workspace
    var body: some View {
        SmallSheet(title: "Compress \(items.count.items)", button: "Compress", ready: !name.isEmpty && !name.contains("/"), go: go) {
            Section { TextField("Name", text: $name).autocorrectionDisabled(); Picker("Format", selection: $kind) { ForEach(Kind.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented) }
            if kind == .zip {
                Section { SecureField("Password (optional)", text: $password).textContentType(.newPassword) } footer: { Text("Protected zips use AES-256. File names stay visible.") }
                Section { Picker("Compression", selection: $level) { Text("None").tag(0.0); Text("Fast").tag(1.0); Text("Normal").tag(6.0); Text("Smallest").tag(9.0) } }
            }
            if ws.opposite(pane).folder != nil { Toggle("Save on the other side", isOn: $across) }
        }.onAppear { if name.isEmpty { name = items.count == 1 ? FileNames.withoutExtension(items[0].name) : pane.trail.last?.name ?? "Archive" } }
    }
    private func go() {
        let urls = items.compactMap(\.url)
        guard let dir = across ? ws.opposite(pane).folder : pane.folder else { return }
        let dst = FileNames.free(dir.appendingPathComponent(name + "." + kind.ext)), k = kind, pw = password, l = Int(level)
        pane.isSelecting = false
        ws.jobs.run("Compressing", { c in
            if k == .zip { try Archives.createZip(urls, at: dst, password: pw, level: l, control: c) } else { try Archives.createTar(urls, at: dst, gzip: k == .tgz, control: c) }
            return .init(message: "Created “\(dst.lastPathComponent)” (\((FileInfo(dst)?.size ?? 0).formatted(.byteCount(style: .file))))", made: [dst])
        })
    }
}

struct ExtractSheet: View {
    let items: [Item], pane: Pane
    @State private var across = false
    @State private var folder = true
    @State private var password = ""
    @EnvironmentObject var ws: Workspace
    var body: some View {
        SmallSheet(title: "Extract", button: "Extract", ready: true, go: go) {
            Section { Toggle("Into a new folder", isOn: $folder); if ws.opposite(pane).folder != nil { Toggle("Save on the other side", isOn: $across) } }
            Section { SecureField("Password, if there is one", text: $password).textContentType(.password) } footer: { Text("To take out only some files, tap the archive and look inside.") }
        }
    }
    private func go() {
        let urls = items.compactMap(\.url), pw = password.isEmpty ? nil : password, own = folder
        guard let dir = across ? ws.opposite(pane).folder : pane.folder else { return }
        pane.isSelecting = false
        ws.jobs.run("Extracting \(urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : urls.count.items)", { c in
            let readers = try urls.map { try Archives.open($0) }
            c.total = readers.reduce(0) { $0 + $1.entries.reduce(0) { $0 + $1.size } }
            var made: [URL] = []
            for (u, r) in zip(urls, readers) {
                let to = own ? FileNames.free(dir.appendingPathComponent(FileNames.withoutExtension(u.lastPathComponent))) : dir
                do { try Archives.extract(r, into: to, password: pw, control: c) } catch { if own { try? FileManager.default.removeItem(at: to) }; throw error }
                made.append(to)
            }
            return .init(message: "Extracted \(readers.reduce(0) { $0 + $1.entries.filter { !$0.isDirectory }.count }) files", made: made)
        })
    }
}

struct ConvertSheet: View {
    let urls: [URL], dir: URL
    @State private var target: Target?
    @State private var o = ConvertOptions()
    @State private var across = false
    @State private var notes: [String] = []
    @State private var anyLossy = false
    @State private var blocked: [AudioFormat: String] = [:]
    @EnvironmentObject var ws: Workspace
    var body: some View {
        SmallSheet(title: urls.count == 1 ? "Convert" : "Convert \(urls.count.items)", button: "Convert", ready: target != nil, go: go) {
            Section {
                ForEach(Converter.targets(urls)) { t in
                    let stop = { () -> String? in if case .audio(let f) = t { return blocked[f] }; return nil }()
                    Button { target = t } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title).foregroundStyle(stop == nil ? .primary : .secondary)
                                if let s = stop ?? subtitle(t) { Text(s).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if target == t { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(stop != nil).accessibilityAddTraits(target == t ? .isSelected : [])
                }
            } header: { Text(notes.first ?? urls[0].lastPathComponent).textCase(nil) } footer: { if anyLossy { Text("MP3 and AAC already lost some sound when they were made. A lossless copy keeps exactly what is left.") } }
            options
            if ws.other.folder != nil { Section { Toggle("Save on the other side", isOn: $across) } }
        }
        .task {
            guard Item.kind(urls[0].lastPathComponent, folder: false) == .audio else { return }
            let d = urls.compactMap { try? AudioConvert.details($0) }
            if urls.count == 1, let x = d.first { notes = [x.text] }
            anyLossy = d.contains(where: \.isLossy)
            for f in AudioFormat.allCases { if let b = d.compactMap({ AudioConvert.obstacle($0, to: f) }).first { blocked[f] = b } }
        }
    }
    private func subtitle(_ t: Target) -> String? {
        switch t {
        case .audio(let f): f == .aac ? "Smaller, loses some quality" : f == .flac || f == .alac ? "Lossless, compressed" : "Lossless, uncompressed"
        case .video(let f): f.note
        default: nil
        }
    }
    @ViewBuilder private var options: some View {
        switch target {
        case .audio(.aac): Section { Picker("Quality", selection: $o.bitrate) { ForEach([128, 192, 256, 320], id: \.self) { Text("\($0) kbit/s").tag($0 * 1000) } } }
        case .audio: Section {} footer: { Label("Every copy is compared with the original, sample by sample. Tags and cover come along, except into CAF.", systemImage: "checkmark.seal") }
        case .image(let f): Section {
            if f.isLossy { quality }
            Picker("Longest side", selection: $o.maxSide) { Text("Original").tag(0); ForEach([4096, 2048, 1080, 512], id: \.self) { Text("\($0) px").tag($0) } }
            Toggle("Keep date, place and camera", isOn: $o.keepInfo)
        }
        case .pdfPages(let f): Section { Picker("Resolution", selection: $o.dpi) { ForEach([72.0, 150, 200, 300, 600], id: \.self) { Text("\(Int($0)) dpi").tag($0) } }; if f.isLossy { quality } }
        default: EmptyView()
        }
    }
    private var quality: some View { LabeledContent("Quality \(Int(o.quality * 100))%") { Slider(value: $o.quality, in: 0.3...1).frame(maxWidth: 180) } }
    private func go() {
        guard let t = target else { return }
        let to = across ? ws.other.folder ?? dir : dir, urls = urls, o = o
        ws.a.isSelecting = false; ws.b.isSelecting = false
        ws.jobs.run("Converting to \(t.title)", { c in
            var made: [URL] = [], failed: [String] = []
            for u in urls {
                do {
                    // Each file gets its own share of the progress bar.
                    made += try await Converter.run(u, t, into: to, o, control: c)
                } catch is CancellationError { throw CancellationError() } catch { if urls.count == 1 { throw error }; failed.append(error.localizedDescription) }
            }
            if let f = failed.first { throw TandemError("\(made.count) of \(urls.count) converted. \(f)") }
            let exact: Bool = { if case .audio(let f) = t { return f.isLossless }; return false }()
            return .init(message: "Converted \(urls.count.items)" + (exact ? ", verified identical" : ""), made: made)
        })
    }
}

struct MergeSheet: View {
    let urls: [URL], dir: URL
    @State private var list: [URL] = []
    @State private var name = "Combined"
    @State private var marks = true
    @State private var shuffle = false
    @State private var ranges = ""
    @EnvironmentObject var ws: Workspace
    var body: some View {
        SmallSheet(title: "Combine into One PDF", button: "Combine", ready: !name.isEmpty && !name.contains("/") && !list.isEmpty, go: go) {
            Section { TextField("Name", text: $name).autocorrectionDisabled() }
            Section {
                ForEach(Array(list.enumerated()), id: \.element) { i, u in HStack { Text(PageRanges.handle(i)).font(.caption.monospaced().weight(.bold)).foregroundStyle(.secondary).frame(width: 24); Text(u.lastPathComponent).lineLimit(1).truncationMode(.middle) } }
                    .onMove { list.move(fromOffsets: $0, toOffset: $1) }.onDelete { list.remove(atOffsets: $0) }
            } header: { Text("Order") } footer: { Text("Drag to reorder.") }
            Section {
                TextField("All pages", text: $ranges).font(.body.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
                Toggle("Take turns between ranges", isOn: $shuffle)
                Toggle("Bookmark for each file", isOn: $marks)
            } header: { Text("Pages") } footer: { Text("Like in pdftk: “A1-5 B Cend-1” or “A1-endeast”. Taking turns joins front and back scans: “A Bend-1”.") }
        }.environment(\.editMode, .constant(.active)).onAppear { if list.isEmpty { list = urls } }
    }
    private func go() {
        let list = list, r = ranges, sh = shuffle, m = marks, dst = FileNames.free(dir.appendingPathComponent(name + ".pdf"))
        ws.jobs.run("Combining", { c in
            let files = try list.map { u in try Item.kind(u.lastPathComponent, folder: false) == .image ? PDFFile(data: PDFImages.make([u])) : PDFFile(url: u) }
            let parts = try PageRanges.parse(r, counts: files.map(\.pageCount)), pages = sh ? PageRanges.shuffle(parts) : parts.flatMap { $0 }
            try PDFTools.arrange(files, pages, titles: m ? list.map { FileNames.withoutExtension($0.lastPathComponent) } : nil, control: c).write(to: dst, options: .atomic)
            return .init(message: "Created “\(dst.lastPathComponent)” with \(pages.count) pages", made: [dst])
        })
    }
}

struct InfoSheet: View {
    let item: Item
    @State private var size: Int64?
    @State private var count = 0
    @State private var modified = Date()
    @State private var created = Date()
    @State private var loaded = false
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section { HStack(spacing: 14) { Thumbnail(item: item, side: 64); Text(item.name).font(.headline).textSelection(.enabled) } }
                Section {
                    LabeledContent("Kind", value: item.isFolder ? "Folder" : UTTypeName(item.name))
                    LabeledContent("Size", value: (size ?? item.size).formatted(.byteCount(style: .file, includesActualByteCount: true)))
                    if item.isFolder, item.url != nil { LabeledContent("Contains", value: count.items) }
                    if let e = item.entry { LabeledContent("Compressed", value: e.packedSize.formatted(.byteCount(style: .file))) }
                }
                if item.url != nil, loaded {
                    Section("Dates") { DatePicker("Modified", selection: $modified); DatePicker("Created", selection: $created) }
                } else if let m = item.modified { Section { LabeledContent("Modified", value: m.formatted()) } }
                if Metadata.canEdit(item), let u = item.url { Section { Button("Edit Metadata…", systemImage: "tag") { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ws.sheet = .tags([u]) } } } }
            }.navigationTitle("Info").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
        }
        .task {
            guard let u = item.url, let i = FileInfo(u) else { return }
            modified = i.modified; created = i.created; loaded = true
            if item.isFolder { let r = await Task.detached { (Transfer.size(u), Archives.collect([u]).count - 1) }.value; size = r.0; count = r.1 }
        }
    }
    private func close() {
        if let u = item.url, let i = FileInfo(u) {
            var a: [FileAttributeKey: Any] = [:]
            if abs(i.modified.timeIntervalSince(modified)) > 1 { a[.modificationDate] = modified }
            if abs(i.created.timeIntervalSince(created)) > 1 { a[.creationDate] = created }
            if !a.isEmpty { do { try FileManager.default.setAttributes(a, ofItemAtPath: u.path); ws.refresh() } catch { ws.fail(error.localizedDescription) } }
        }
        dismiss()
    }
    private func UTTypeName(_ n: String) -> String { UTType(filenameExtension: (n as NSString).pathExtension)?.localizedDescription ?? (n as NSString).pathExtension.uppercased() + " file" }
}

struct JobsSheet: View {
    @EnvironmentObject var jobs: Jobs
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                ForEach(jobs.list) { j in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(j.title).font(.subheadline.weight(.medium))
                            switch j.state {
                            case .waiting: Text("Waiting").font(.caption).foregroundStyle(.secondary)
                            case .running: ProgressView()
                            case .done(let m): Text(m).font(.caption).foregroundStyle(.secondary)
                            case .failed(let m): Text(m).font(.caption).foregroundStyle(.red)
                            case .cancelled: Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if j.isActive { Button("Cancel") { j.control.cancel() }.font(.footnote).buttonStyle(.bordered) }
                    }
                }
            }
            .overlay { if jobs.list.isEmpty { ContentUnavailableView("No Activity", systemImage: "clock", description: Text("Copies, conversions and other work show up here.")) } }
            .navigationTitle("Activity").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Clear") { jobs.clear() } }; ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

struct SettingsSheet: View {
    @AppStorage("theme") private var theme = 0
    @AppStorage("showHidden") private var hidden = false
    @AppStorage("dragAction") private var drag = "move"
    @AppStorage("dual") private var dual = true
    @State private var trash: Int64 = 0
    @State private var ask = false
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section { Picker("Appearance", selection: $theme) { Text("System").tag(0); Text("Light").tag(1); Text("Dark").tag(2) }; Toggle("Show both sides", isOn: $dual); Toggle("Show hidden files", isOn: $hidden).onChange(of: hidden) { ws.refresh() } }
                Section { Picker("Dragging between folders", selection: $drag) { Text("Moves").tag("move"); Text("Copies").tag("copy") } } footer: { Text("Moves can be undone right afterwards.") }
                Section { LabeledContent("Recently Deleted", value: trash.formatted(.byteCount(style: .file))); Button("Empty Now", role: .destructive) { ask = true }.disabled(trash == 0) } footer: { Text("Deleted items are removed for good after 30 days.") }
                Section { LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") } footer: { Text("Tandem works on your device. Finding a place by name uses Apple Maps; nothing else is sent anywhere.") }
            }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                .confirmationDialog("Delete everything in Recently Deleted for good?", isPresented: $ask, titleVisibility: .visible) { Button("Delete", role: .destructive) { for r in Trash.records() { try? Trash.deleteForever(Trash.dir.appendingPathComponent(r.file)) }; trash = 0; ws.refresh() } }
                .task { trash = await Task.detached { Trash.records().reduce(0) { $0 + Transfer.size(Trash.dir.appendingPathComponent($1.file)) } }.value }
        }
    }
}

struct TextEditorView: View {
    let url: URL
    @State private var text = ""
    @State private var saved = ""
    @State private var problem: String?
    @State private var wrap = true
    @State private var leave = false
    @AppStorage("editorSize") private var size = 14.0
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Group {
                if let problem { ContentUnavailableView("Can't Edit This", systemImage: "doc.questionmark", description: Text(problem)) }
                else { TextEditor(text: $text).font(.system(size: size, design: .monospaced)).autocorrectionDisabled().textInputAutocapitalization(.never).padding(.horizontal, 6) }
            }
            .navigationTitle(url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { if text != saved { leave = true } else { dismiss() } } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu { Button("Larger Text", systemImage: "textformat.size.larger") { size = min(30, size + 2) }; Button("Smaller Text", systemImage: "textformat.size.smaller") { size = max(8, size - 2) }; Button("Share", systemImage: "square.and.arrow.up") { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ws.share = .init(urls: [url]) } } } label: { Image(systemName: "textformat.size") }.accessibilityLabel("Text options")
                    Button("Save") { _ = save() }.disabled(text == saved || problem != nil)
                }
            }
            .confirmationDialog("Save your changes?", isPresented: $leave, titleVisibility: .visible) { Button("Save") { if save() { dismiss() } }; Button("Discard Changes", role: .destructive) { dismiss() } }
        }
        .interactiveDismissDisabled(text != saved)
        .task {
            do {
                let d = try Data(contentsOf: url)
                if d.starts(with: Data("bplist".utf8)) { let p = try PropertyListSerialization.propertyList(from: d, format: nil); text = String(decoding: try PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0), as: UTF8.self) } else { text = try DataConvert.text(d) }
                saved = text
            } catch { problem = error.localizedDescription }
        }
    }
    private func save() -> Bool { do { try Data(text.utf8).write(to: url, options: .atomic); saved = text; ws.refresh(); return true } catch { ws.fail(error.localizedDescription); return false } }
}

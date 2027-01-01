import PhotosUI
import QuickLook
import SwiftUI
import TandemCore

struct MainView: View {
    @EnvironmentObject var ws: Workspace
    @EnvironmentObject var jobs: Jobs
    @AppStorage("dual") private var dual = true
    @AppStorage("ratio") private var ratio = 0.5
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { g in
            let wide = g.size.width > g.size.height
            let bar: CGFloat = 52
            Group {
                if dual {
                    let total = (wide ? g.size.width : g.size.height) - bar
                    let first = max(120, min(total - 120, total * ratio))
                    let stack = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                    stack {
                        PaneView(pane: ws.a).frame(width: wide ? first : nil, height: wide ? nil : first)
                        TransferBar(wide: wide).frame(width: wide ? bar : nil, height: wide ? nil : bar)
                            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                                .onChanged { v in let s = dragStart ?? ratio; dragStart = s; ratio = max(0.15, min(0.85, s + (wide ? v.translation.width : v.translation.height) / total)) }
                                .onEnded { _ in dragStart = nil })
                        PaneView(pane: ws.b).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        Picker("Side", selection: $ws.activeID) { Text(title(ws.a)).tag("a"); Text(title(ws.b)).tag("b") }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 6)
                        PaneView(pane: ws.active).id(ws.activeID)
                    }
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) { VStack(spacing: 0) { ToastView(); JobStrip(); BottomBar(pane: ws.active, dual: $dual) } }
        .sheet(item: Binding(get: { ws.sheet?.isFull == false ? ws.sheet : nil }, set: { if $0 == nil, ws.sheet?.isFull == false { ws.sheet = nil } })) { SheetContent(kind: $0) }
        .fullScreenCover(item: Binding(get: { ws.sheet?.isFull == true ? ws.sheet : nil }, set: { if $0 == nil, ws.sheet?.isFull == true { ws.sheet = nil } })) { SheetContent(kind: $0) }
        .sheet(item: $ws.share) { ShareSheet(items: $0.urls) }
        .quickLookPreview($ws.preview)
        .confirmationDialog(ws.clash.map { $0.count == 1 ? "One item already exists there" : "\($0.count) items already exist there" } ?? "", isPresented: Binding(get: { ws.clash != nil }, set: { if !$0 { ws.clash = nil } }), titleVisibility: .visible, presenting: ws.clash) { c in
            Button("Keep Both") { ws.start(c.urls, c.dir, c.move, .keepBoth) }
            Button("Replace") { ws.start(c.urls, c.dir, c.move, .replace) }
            Button("Skip Existing") { ws.start(c.urls, c.dir, c.move, .skip) }
        } message: { _ in Text("Replaced items go to Recently Deleted.") }
    }
    private func title(_ p: Pane) -> String { p.trail.last?.name ?? "" }
}

/// The strip between the panes: what is selected goes across from here. Drag it to resize.
struct TransferBar: View {
    @EnvironmentObject var ws: Workspace
    @ObservedObject var a = Workspace.shared.a
    @ObservedObject var b = Workspace.shared.b
    let wide: Bool

    private var from: Pane { !a.selection.isEmpty && b.selection.isEmpty ? a : !b.selection.isEmpty && a.selection.isEmpty ? b : ws.active }
    private var arrow: String { from === a ? (wide ? "arrow.right" : "arrow.down") : (wide ? "arrow.left" : "arrow.up") }

    var body: some View {
        let to = ws.opposite(from), n = from.selection.count
        let stack = wide ? AnyLayout(VStackLayout(spacing: 14)) : AnyLayout(HStackLayout(spacing: 10))
        stack {
            action("Copy", "doc.on.doc", n: n, to: to) { ws.transfer(from.chosen, from: from, to: to, move: false) }
            action("Move", "folder", n: n, to: to) { ws.transfer(from.chosen, from: from, to: to, move: true) }.disabled({ if case .archive = from.location { true } else { false } }())
            Capsule().fill(.tertiary).frame(width: wide ? 4 : 34, height: wide ? 34 : 4).accessibilityHidden(true)
            Menu {
                Button("Show This Folder on Both Sides", systemImage: "equal.square") { ws.opposite(ws.active).go(ws.active.location) }
                Button("Swap Sides", systemImage: "arrow.left.arrow.right") { let x = a.location, y = b.location; a.go(y); b.go(x) }
                Button("Equal Sizes", systemImage: "rectangle.split.2x1") { withAnimation { UserDefaults.standard.set(0.5, forKey: "ratio") } }
            } label: { Image(systemName: "arrow.left.arrow.right").frame(width: 40, height: 40).contentShape(Rectangle()) }.accessibilityLabel("Pane options")
        }
        .font(.footnote.weight(.semibold)).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
    }
    private func action(_ t: String, _ icon: String, n: Int, to: Pane, _ go: @escaping () -> Void) -> some View {
        Button(action: go) {
            Group {
                if wide { VStack(spacing: 3) { Image(systemName: arrow); Text(t).font(.caption2.weight(.semibold)) } }
                else { HStack(spacing: 5) { Text(t); if n > 0 { Text("\(n)").monospacedDigit() }; Image(systemName: arrow) } }
            }
            .padding(.horizontal, wide ? 4 : 14).frame(minWidth: 44, minHeight: wide ? 48 : 36)
            .foregroundStyle(n > 0 ? Color.white : .secondary).background(n > 0 ? to.color : Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain).disabled(n == 0).accessibilityLabel("\(t) \(n.items) to the other side")
    }
}

struct PaneView: View {
    @EnvironmentObject var ws: Workspace
    @EnvironmentObject var places: Places
    @ObservedObject var pane: Pane
    @AppStorage("sort") private var sort = SortKey.name
    @AppStorage("descending") private var descending = false
    @AppStorage("grid") private var grid = false
    @State private var target = false
    @State private var addFolder = false
    @State private var importing = false
    @State private var importsFolders = false
    @AppStorage("importBar") private var importBar = true
    @State private var photos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var searching = false

    private var isActive: Bool { ws.activeID == pane.id }

    var body: some View {
        let list = pane.visible(sort: sort, descending: descending)
        VStack(spacing: 0) {
            header
            if searching { SearchField(text: $pane.query) { searching = false; pane.query = "" } }
            content(list)
            if pane.folder != nil, !pane.isSelecting, !searching, importBar || pane.items.isEmpty { importButtons }
        }
        .background(Color(.systemBackground)).clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(target ? pane.color : isActive ? pane.color.opacity(0.75) : Color(.separator).opacity(0.5), lineWidth: target ? 3 : isActive ? 1.5 : 0.5).allowsHitTesting(false))
        .padding(.horizontal, 6).padding(.vertical, 2)
        .simultaneousGesture(TapGesture().onEnded { ws.activate(pane) })
        .onDrop(of: [.item, .fileURL], isTargeted: $target) { drop($0, nil) }
        .fileImporter(isPresented: $importing, allowedContentTypes: importsFolders ? [.folder] : [.item], allowsMultipleSelection: true) { r in
            if case .success(let u) = r, let d = pane.folder { ws.take(u, into: d) }
        }
        .background(Color.clear.fileImporter(isPresented: $addFolder, allowedContentTypes: [.folder]) { r in
            if case .success(let u) = r { if let p = places.add(u) { pane.go(.folder(p.url)) } else { ws.fail("That folder can't be opened.") } }
        })
        .photosPicker(isPresented: $photos, selection: $picked, preferredItemEncoding: .current)
        .onChange(of: picked) { _, p in if !p.isEmpty { picked = []; if let d = pane.folder { importPhotos(p, d) } } }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button { pane.goBack() } label: { Image(systemName: "chevron.backward").frame(width: 34, height: 40) }.disabled(!pane.canGoBack).accessibilityLabel("Back")
            placesMenu
            ScrollViewReader { r in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(pane.trail.enumerated()), id: \.offset) { i, t in
                            if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).font(.caption) }
                            Button(t.name) { pane.go(t.location) }.lineLimit(1).font(i == pane.trail.count - 1 ? .subheadline.weight(.semibold) : .subheadline)
                                .foregroundStyle(i == pane.trail.count - 1 ? .primary : .secondary).padding(.horizontal, 3).frame(height: 40).id(i)
                                .onDrop(of: [.item], isTargeted: nil) { p in if case .folder(let u) = t.location { return drop(p, u) }; return false }
                        }
                    }
                }.onChange(of: pane.location, initial: true) { r.scrollTo(pane.trail.count - 1, anchor: .trailing) }
            }
            if pane.mount?.isLocked == true { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Protected archive") }
            Button { searching.toggle(); if !searching { pane.query = "" } } label: { Image(systemName: "magnifyingglass").frame(width: 34, height: 40) }.accessibilityLabel("Filter")
            viewMenu
            addMenu
        }
        .buttonStyle(.plain).tint(pane.color).padding(.horizontal, 6).background(pane.color.opacity(isActive ? 0.13 : 0.05))
    }
    private var placesMenu: some View {
        Menu {
            Button("Tandem", systemImage: "internaldrive") { pane.go(.folder(places.home)) }
            ForEach(places.added) { p in Button(p.name, systemImage: "folder.badge.gearshape") { pane.go(.folder(p.url)) } }
            Button("Open a Folder from Files…", systemImage: "folder.badge.plus") { addFolder = true }
            if !places.favorites.isEmpty {
                Section("Favorites") { ForEach(places.favorites, id: \.self) { f in let u = places.favoriteURL(f); Button(u.lastPathComponent, systemImage: "star.fill") { pane.go(.folder(u)) } } }
            }
            Section { Button("Recently Deleted", systemImage: "trash") { pane.go(.trash) } }
            if let u = pane.folder {
                Section {
                    if !places.isRoot(u) { Button(places.isFavorite(u) ? "Remove from Favorites" : "Add to Favorites", systemImage: "star") { places.toggleFavorite(u) } }
                    if let p = places.added.first(where: { $0.url == u }) { Button("Disconnect This Folder", systemImage: "eject") { pane.go(.folder(places.home)); places.remove(p) } }
                }
            }
        } label: { Image(systemName: "sidebar.left").foregroundStyle(pane.color).frame(width: 34, height: 40) }.accessibilityLabel("Places")
    }
    private var viewMenu: some View {
        Menu {
            Button(pane.isSelecting ? "Done Selecting" : "Select", systemImage: "checkmark.circle") { pane.isSelecting.toggle() }
            Button("Select All", systemImage: "checklist") { pane.isSelecting = true; pane.selection = Set(pane.visible(sort: sort, descending: descending).map(\.id)) }
            Button("Refresh", systemImage: "arrow.clockwise") { pane.renew() }
            Section("Sort by") { ForEach(SortKey.allCases) { k in Button { if sort == k { descending.toggle() } else { sort = k; descending = k == .date || k == .size } } label: { if sort == k { Label(k.rawValue, systemImage: descending ? "chevron.down" : "chevron.up") } else { Text(k.rawValue) } } } }
            Section { Picker("View", selection: $grid) { Label("List", systemImage: "list.bullet").tag(false); Label("Grid", systemImage: "square.grid.2x2").tag(true) } }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 34, height: 40) }.accessibilityLabel("View and sort")
    }
    private var addMenu: some View {
        Menu {
            Button("New Folder", systemImage: "folder.badge.plus") { ws.activate(pane); ws.sheet = .newFolder(pane) }
            Button("New Text File", systemImage: "square.and.pencil") { ws.activate(pane); ws.newText(in: pane) }
            Button("Import Files…", systemImage: "square.and.arrow.down") { importsFolders = false; importing = true }
            Section("Folder from Files") { folderChoices }
            Button("Import Photos…", systemImage: "photo.on.rectangle") { photos = true }
            Section { Toggle("Keep Import Buttons on Screen", isOn: $importBar) }
        } label: { Image(systemName: "plus").frame(width: 34, height: 40) }.disabled(pane.folder == nil).accessibilityLabel("Add")
    }

    /// Stays after each import, so more can be added right away.
    private var importButtons: some View {
        HStack(spacing: 6) {
            importButton("Files", "square.and.arrow.down", "Import files") { importsFolders = false; importing = true }
            Menu { folderChoices } label: { importLabel("Folder", "folder.badge.plus") }.buttonStyle(.plain).accessibilityLabel("Add a folder")
            importButton("Photos", "photo.on.rectangle", "Import photos") { photos = true }
        }.padding(.horizontal, 8).padding(.vertical, 5).background(pane.color.opacity(0.05))
    }
    private func importButton(_ t: String, _ icon: String, _ label: String, _ go: @escaping () -> Void) -> some View {
        Button { ws.activate(pane); go() } label: { importLabel(t, icon) }.buttonStyle(.plain).accessibilityLabel(label)
    }
    /// The folder itself stays current. A copy doesn't follow the original.
    @ViewBuilder private var folderChoices: some View {
        Button { ws.activate(pane); addFolder = true } label: { Label("Open a Folder", systemImage: "folder.badge.gearshape"); Text("Stays up to date with the original") }
        Button { ws.activate(pane); importsFolders = true; importing = true } label: { Label("Copy Folders Here", systemImage: "doc.on.doc"); Text("Later changes to the original won't show") }
    }
    private func importLabel(_ t: String, _ icon: String) -> some View {
            Label(t, systemImage: icon).font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, minHeight: 34)
                .foregroundStyle(pane.color).background(pane.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
    }

    @ViewBuilder private func content(_ list: [Item]) -> some View {
        if pane.isSealed {
            ContentUnavailableView { Label("Protected Archive", systemImage: "lock.fill") } description: { Text("Its file names are hidden until you enter the password.") } actions: {
                Button("Enter Password") { ws.activate(pane); ws.sheet = .password(pane) {} }.buttonStyle(.borderedProminent)
                Button("Go Back") { if pane.canGoBack { pane.goBack() } else { pane.go(.folder(places.home)) } }
            }
        } else if let p = pane.problem {
            ContentUnavailableView { Label("Can't Open This", systemImage: "exclamationmark.triangle") } description: { Text(p) } actions: { Button("Go Back") { if pane.canGoBack { pane.goBack() } else { pane.go(.folder(places.home)) } } }
        } else if list.isEmpty {
            if pane.isLoading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if !pane.query.isEmpty { ContentUnavailableView.search(text: pane.query) }
            else { ContentUnavailableView(pane.location == .trash ? "Nothing Deleted" : "Empty Folder", systemImage: pane.location == .trash ? "trash" : "folder", description: Text(pane.location == .trash ? "Deleted items stay here for 30 days." : "Drop files here, or add some with +.")) }
        } else if grid {
            ScrollView { LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 12) { ForEach(list) { i in row(i) } }.padding(10) }.refreshable { await pane.pull() }
        } else {
            // A real list, for the system's swipe to delete.
            List(list) { i in
                row(i).listRowInsets(EdgeInsets()).listRowBackground(Color.clear).alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                    .swipeActions(edge: .trailing, allowsFullSwipe: pane.folder != nil) {
                        // A long swipe only deletes where it can be undone: not in archives or Recently Deleted.
                        if pane.canWrite || pane.location == .trash { Button("Delete", systemImage: "trash", role: .destructive) { ws.activate(pane); ws.delete([i], in: pane) } }
                    }
                    .swipeActions(edge: .leading) { if pane.location == .trash { Button("Put Back", systemImage: "arrow.uturn.backward") { ws.restore([i], in: pane) }.tint(.blue) } }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).contentMargins(.bottom, 24, for: .scrollContent).refreshable { await pane.pull() }
        }
    }
    private func row(_ i: Item) -> some View {
        ItemCell(item: i, grid: grid, color: pane.color, selecting: pane.isSelecting, selected: pane.selection.contains(i.id), pick: { ws.activate(pane); pane.toggle(i) }, drop: { drop($0, i.url) })
            .onTapGesture { ws.activate(pane); if pane.isSelecting { pane.toggle(i) } else { ws.open(i, in: pane) } }
            .accessibilityAddTraits(.isButton)
            .contextMenu { ItemMenu(items: pane.selection.contains(i.id) ? pane.chosen : [i], pane: pane) }
            .onDrag {
                let set = pane.selection.contains(i.id) ? pane.chosen : [i]
                ws.dragged = (set, pane)
                let p = i.url.flatMap { i.isFolder ? NSItemProvider() : NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
                p.suggestedName = i.name
                p.registerDataRepresentation(forTypeIdentifier: "com.shotnine.tandem.items", visibility: .ownProcess) { $0(Data([1]), nil); return nil }
                p.registerDataRepresentation(forTypeIdentifier: "public.item", visibility: .ownProcess) { $0(Data([1]), nil); return nil }
                return p
            }
    }

    private func drop(_ providers: [NSItemProvider], _ dir: URL?) -> Bool {
        if providers.contains(where: { $0.hasItemConformingToTypeIdentifier("com.shotnine.tandem.items") }), let d = ws.dragged {
            ws.dragged = nil
            if d.from === pane, dir == nil { return false }
            if let dir, d.items.contains(where: { $0.url == dir }) { return false }
            let copy = UserDefaults.standard.string(forKey: "dragAction") == "copy"
            if let dir { ws.transfer(d.items, from: d.from, into: dir, move: !copy) } else { ws.transfer(d.items, from: d.from, to: pane, move: !copy) }
            return true
        }
        guard let to = dir ?? pane.folder else { return false }
        Task {
            var got: [URL] = []
            for p in providers { if let u = await receive(p) { got.append(u) } }
            if got.isEmpty { ws.fail("Those items couldn't be read.") } else { ws.take(got, into: to, scoped: false, removeAfter: true) }
        }
        return true
    }
    private func receive(_ p: NSItemProvider) async -> URL? {
        guard let type = p.registeredTypeIdentifiers.first(where: { !$0.hasPrefix("dyn") }) else { return nil }
        return await withCheckedContinuation { k in
            _ = p.loadFileRepresentation(forTypeIdentifier: type) { u, _ in
                guard let u else { return k.resume(returning: nil) }
                // The file vanishes when this returns, so it is taken first.
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), to = dir.appendingPathComponent(u.lastPathComponent)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                k.resume(returning: (try? FileManager.default.moveItem(at: u, to: to)) != nil || (try? FileManager.default.copyItem(at: u, to: to)) != nil ? to : nil)
            }
        }
    }
    private func importPhotos(_ p: [PhotosPickerItem], _ dir: URL) {
        ws.jobs.run("Importing \(p.count.items)", { c in
            c.total = Int64(p.count); var made: [URL] = []
            for i in p {
                guard let f = try await i.loadTransferable(type: PickedMedia.self) else { continue }
                let to = FileNames.free(dir.appendingPathComponent(f.url.lastPathComponent))
                try FileManager.default.moveItem(at: f.url, to: to); made.append(to); try c.advance(1)
            }
            return .init(message: "Added \(made.count.items)", made: made)
        })
    }
}

struct PickedMedia: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { r in
            let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            let to = d.appendingPathComponent(r.file.lastPathComponent)
            try FileManager.default.copyItem(at: r.file, to: to)
            return PickedMedia(url: to)
        }
    }
}

struct SearchField: View {
    @Binding var text: String
    let close: () -> Void
    @FocusState private var focused: Bool
    var body: some View {
        HStack { Image(systemName: "magnifyingglass").foregroundStyle(.secondary); TextField("Filter by name", text: $text).focused($focused).autocorrectionDisabled().textInputAutocapitalization(.never); Button("Done", action: close) }
            .font(.subheadline).padding(8).background(Color(.secondarySystemBackground)).onAppear { focused = true }
    }
}

struct ItemCell: View {
    let item: Item, grid: Bool, color: Color, selecting: Bool, selected: Bool
    let pick: () -> Void
    let drop: ([NSItemProvider]) -> Bool
    @State private var target = false

    var body: some View {
        Group {
            if grid {
                VStack(spacing: 4) {
                    Button(action: pick) { icon(56) }.buttonStyle(.plain).accessibilityLabel("Select \(item.name)")
                    Text(item.name).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                    if !item.isFolder { Text(item.size.formatted(.byteCount(style: .file))).font(.caption2).foregroundStyle(.secondary) }
                }.padding(6).frame(maxWidth: .infinity)
            } else {
                HStack(spacing: 10) {
                    Button(action: pick) { icon(36) }.buttonStyle(.plain).accessibilityLabel("Select \(item.name)")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                        if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer(minLength: 0)
                    if item.isLocked { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                    if item.isFolder { Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary) }
                }.padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: 48)
            }
        }
        .contentShape(Rectangle())
        .background(target ? color.opacity(0.3) : selected ? color.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: grid ? 10 : 0))
        .modifier(FolderDrop(on: item.isFolder && item.url != nil, target: $target, drop: drop))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func icon(_ s: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Thumbnail(item: item, side: s)
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.system(size: 17)).symbolRenderingMode(.palette)
                    .foregroundStyle(selected ? Color.white : Color.secondary, selected ? color : Color(.systemBackground)).background(Circle().fill(Color(.systemBackground))).offset(x: 5, y: 4)
            }
        }.frame(width: s + 4, height: s + 4)
    }
}
struct FolderDrop: ViewModifier {
    let on: Bool
    @Binding var target: Bool
    let drop: ([NSItemProvider]) -> Bool
    func body(content: Content) -> some View { if on { content.onDrop(of: [.item, .fileURL], isTargeted: $target, perform: drop) } else { content } }
}

/// What can be done with files, in the long-press menu and in the bottom bar.
struct ItemMenu: View {
    @EnvironmentObject var ws: Workspace
    let items: [Item], pane: Pane
    var body: some View {
        let urls = items.compactMap(\.url), one = items.count == 1 ? items.first : nil, other = ws.opposite(pane)
        if case .trash = pane.location {
            Button("Put Back", systemImage: "arrow.uturn.backward") { ws.restore(items, in: pane) }
            Button("Delete for Good", systemImage: "trash", role: .destructive) { ws.delete(items, in: pane) }
        } else {
            Section {
                Button("Copy to Other Side", systemImage: "doc.on.doc") { ws.transfer(items, from: pane, to: other, move: false) }
                if pane.mount == nil { Button("Move to Other Side", systemImage: "folder") { ws.transfer(items, from: pane, to: other, move: true) } }
            }
            if !urls.isEmpty { FileActions(items: items, urls: urls, pane: pane) }
            Section {
                if let one, pane.canWrite { Button("Rename", systemImage: "pencil") { ws.sheet = .rename(one, pane) } }
                if !urls.isEmpty {
                    Button("Duplicate", systemImage: "plus.square.on.square") { ws.duplicate(items) }
                    Button("Share", systemImage: "square.and.arrow.up") { ws.share = .init(urls: urls) }
                }
                if let one { Button("Info", systemImage: "info.circle") { ws.sheet = .info(one) } }
            }
            if pane.canWrite { Button("Delete", systemImage: "trash", role: .destructive) { ws.delete(items, in: pane) } }
        }
    }
}
struct FileActions: View {
    @EnvironmentObject var ws: Workspace
    let items: [Item], urls: [URL], pane: Pane
    var body: some View {
        let dir = urls[0].deletingLastPathComponent(), files = items.filter { !$0.isFolder }
        Section {
            Button("Compress…", systemImage: "archivebox") { ws.sheet = .compress(items, pane) }
            if items.allSatisfy({ $0.kind == .archive }) { Button("Extract…", systemImage: "arrow.up.bin") { ws.sheet = .extract(items, pane) } }
            if items.count == 1, [.document, .other].contains(items[0].kind) { Button("Open as Archive", systemImage: "archivebox") { ws.activate(pane); pane.go(.archive(urls[0], "")) } }
            if files.count == items.count, !Converter.targets(urls).isEmpty { Button("Convert…", systemImage: "arrow.triangle.2.circlepath") { ws.sheet = .convert(urls, dir) } }
            if files.count == items.count, items.allSatisfy({ Metadata.canEdit($0) }) { Button("Edit Metadata…", systemImage: "tag") { ws.sheet = .tags(urls) } }
            if items.count > 1, items.allSatisfy({ $0.kind == .pdf || $0.kind == .image }) { Button("Combine into One PDF…", systemImage: "doc.on.doc.fill") { ws.sheet = .merge(urls, dir) } }
            if items.count == 1, items[0].kind == .pdf { Button("Print…", systemImage: "printer") { ws.sheet = .print(urls[0]) } }
            if items.count == 1, items[0].kind == .pdf || items[0].kind == .text { Button("Quick Look", systemImage: "eye") { ws.preview = urls[0] } }
        }
    }
}

struct BottomBar: View {
    @EnvironmentObject var ws: Workspace
    @EnvironmentObject var jobs: Jobs
    @ObservedObject var pane: Pane
    @Binding var dual: Bool
    var body: some View {
        HStack {
            if pane.selection.isEmpty {
                Button { withAnimation { dual.toggle() } } label: { Image(systemName: dual ? "rectangle.split.1x2" : "rectangle").frame(width: 44, height: 44) }.accessibilityLabel(dual ? "Show one side" : "Show both sides")
                Spacer()
                Text(pane.items.count.items).font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button { ws.sheet = .jobs } label: { Image(systemName: jobs.active.isEmpty ? "clock.arrow.circlepath" : "arrow.triangle.2.circlepath").frame(width: 44, height: 44) }.accessibilityLabel("Activity")
                Button { ws.sheet = .settings } label: { Image(systemName: "gearshape").frame(width: 44, height: 44) }.accessibilityLabel("Settings")
            } else {
                Button { pane.isSelecting = false } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }.accessibilityLabel("Clear selection")
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(pane.selection.count) selected").font(.subheadline.weight(.semibold))
                    Text(pane.chosen.reduce(Int64(0)) { $0 + $1.size }.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                let urls = pane.chosen.compactMap(\.url)
                if !urls.isEmpty, pane.location != .trash { Button { ws.share = .init(urls: urls) } label: { Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44) }.accessibilityLabel("Share") }
                Button(role: .destructive) { ws.delete(pane.chosen, in: pane) } label: { Image(systemName: "trash").frame(width: 44, height: 44) }.disabled(!pane.canWrite && pane.location != .trash).accessibilityLabel("Delete")
                Menu { ItemMenu(items: pane.chosen, pane: pane) } label: { Label("Actions", systemImage: "ellipsis.circle.fill").labelStyle(.titleAndIcon).font(.subheadline.weight(.semibold)).frame(height: 44) }
            }
        }.tint(pane.color).padding(.horizontal, 10).background(.bar)
    }
}

struct JobStrip: View {
    @EnvironmentObject var jobs: Jobs
    var body: some View {
        if let j = jobs.active.last {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack { Text(j.title).font(.footnote.weight(.medium)).lineLimit(1); Spacer(); if jobs.active.count > 1 { Text("+\(jobs.active.count - 1) waiting").font(.caption2).foregroundStyle(.secondary) } }
                        ProgressView(value: j.control.fraction)
                        if !j.control.detail.isEmpty { Text(j.control.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    }
                    Button { j.control.cancel() } label: { Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary).frame(width: 40, height: 40) }.accessibilityLabel("Cancel")
                }.padding(.horizontal, 14).padding(.vertical, 6).background(.bar)
            }
        }
    }
}
struct ToastView: View {
    @EnvironmentObject var jobs: Jobs
    var body: some View {
        if let t = jobs.toast {
            HStack(spacing: 10) {
                Image(systemName: t.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill").foregroundStyle(t.isError ? .orange : .green)
                Text(t.text).font(.subheadline).lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
                if !t.undo.isEmpty { Button("Undo") { jobs.undo(t.undo) }.font(.subheadline.weight(.semibold)) }
            }
            .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)).padding(.horizontal, 10).padding(.bottom, 6)
            .transition(.move(edge: .bottom).combined(with: .opacity)).onTapGesture { withAnimation { jobs.toast = nil } }
        }
    }
}

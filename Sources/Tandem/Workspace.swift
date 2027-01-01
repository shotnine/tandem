import SwiftUI
import TandemCore

/// One side of the window.
@MainActor final class Pane: ObservableObject, Identifiable {
    let id: String, color: Color
    @Published private(set) var location: Location
    @Published private(set) var items: [Item] = []
    @Published var selection = Set<String>()
    @Published var isSelecting = false { didSet { if !isSelecting { selection = [] } } }
    @Published var query = ""
    @Published var problem: String?
    @Published private(set) var isLoading = false
    /// The archive hides even its file names until the password is known.
    @Published private(set) var isSealed = false
    /// Passwords typed since the app started, for both sides.
    private static var passwords: [URL: String] = [:]
    private(set) var mount: ArchiveMount?
    private var back: [Location] = []
    private var watcher: DispatchSourceFileSystemObject?
    private var load: Task<Void, Never>?
    private var isReading = false
    private var nextLook = Date.distantPast
    private var fetching: URL?

    init(_ id: String, color: Color, at url: URL) { self.id = id; self.color = color; location = .folder(url); reload(); watch(); fetch() }

    var folder: URL? { if case .folder(let u) = location { u } else { nil } }
    var chosen: [Item] { items.filter { selection.contains($0.id) } }
    var canWrite: Bool { switch location { case .folder: true; case .archive: mount?.canEdit ?? false; case .trash: false } }
    var canGoBack: Bool { !back.isEmpty }

    func go(_ l: Location, remember: Bool = true) {
        if l == location { return }
        if remember { back.append(location); if back.count > 60 { back.removeFirst() } }
        if case .archive(let u, _) = l { if mount?.url != u { mount = nil } } else { mount = nil }
        location = l; isSelecting = false; query = ""; items = []; problem = nil; isSealed = false
        save(); reload(); watch(); fetch()
    }
    func goBack() { if let l = back.popLast() { go(l, remember: false) } }
    var parent: Location? {
        switch location {
        case .trash: return nil
        case .archive(let u, let p): return p.isEmpty ? ArchiveMount.isTemporary(u) ? nil : .folder(u.deletingLastPathComponent()) : .archive(u, (p as NSString).deletingLastPathComponent)
        case .folder(let u): return Places.shared.isRoot(u) ? nil : .folder(u.deletingLastPathComponent())
        }
    }
    /// The way from the root to here, for the path bar.
    var trail: [(name: String, location: Location)] {
        var out: [(String, Location)] = [], l: Location? = location
        while let x = l {
            switch x {
            case .trash: out.append(("Recently Deleted", x))
            case .archive(let u, let p): out.append((p.isEmpty ? u.lastPathComponent : (p as NSString).lastPathComponent, x))
            case .folder(let u): out.append((Places.shared.name(u), x))
            }
            switch x {
            case .trash: l = nil
            case .archive(let u, let p): l = p.isEmpty ? ArchiveMount.isTemporary(u) ? nil : .folder(u.deletingLastPathComponent()) : .archive(u, (p as NSString).deletingLastPathComponent)
            case .folder(let u): l = Places.shared.isRoot(u) || u.path == "/" ? nil : .folder(u.deletingLastPathComponent())
            }
        }
        return out.reversed()
    }

    private func save() {
        guard let u = folder else { return }
        let h = NSHomeDirectory()
        UserDefaults.standard.set(u.path.hasPrefix(h) ? "~" + u.path.dropFirst(h.count) : u.path, forKey: "pane." + id)
    }
    private func watch() {
        watcher?.cancel(); watcher = nil
        let u: URL
        switch location { case .folder(let x): u = x; case .trash: u = Trash.dir; case .archive: return }
        let fd = Darwin.open(u.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
        w.setEventHandler { [weak self] in Task { @MainActor in try? await Task.sleep(for: .milliseconds(150)); self?.reload() } }
        w.setCancelHandler { close(fd) }
        w.resume(); watcher = w
    }

    /// Folders of other apps and of iCloud don't always report changes, so they are looked at again while the app is in front.
    private var isOutside: Bool { folder.map { !Transfer.inside($0, URL(fileURLWithPath: NSHomeDirectory())) } ?? false }
    func look() { if isOutside, !isReading, Date() >= nextLook { reload(quiet: true) } }
    /// After the app was away, or when asked: everything again.
    func renew() { watch(); reload(); fetch() }
    func pull() async { renew(); await load?.value }
    /// Asks iCloud or another provider to bring its list up to date. This can take long without a connection, so nothing waits for it.
    private func fetch() {
        guard isOutside, let u = folder, fetching != u else { return }
        fetching = u
        Task {
            await Task.detached(priority: .utility) {
                var problem: NSError?
                NSFileCoordinator().coordinate(readingItemAt: u, options: [], error: &problem) { _ in }
            }.value
            if fetching == u { fetching = nil }
            if folder == u { reload(quiet: true) }
        }
    }

    func reload(quiet: Bool = false) {
        if quiet, isReading { return }
        load?.cancel()
        isReading = true
        let began = Date()
        let l = location, open = mount, known = { () -> String? in if case .archive(let u, _) = location { return Pane.passwords[u] }; return nil }(), hidden = UserDefaults.standard.bool(forKey: "showHidden")
        if !quiet { isLoading = items.isEmpty }
        load = Task {
            let r: Result<([Item], ArchiveMount?), Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    switch l {
                    case .folder(let u): return (try Pane.list(u, hidden), nil)
                    case .trash: return (try Pane.list(Trash.dir, false), nil)
                    case .archive(let u, let p):
                        // The other side, or another app, may have changed the archive meanwhile.
                        let m = try open.flatMap { $0.stamp == ArchiveMount.stamp(u) ? $0 : nil } ?? ArchiveMount(url: u, password: known)
                        return (m.list(p), m)
                    }
                }
            }.value
            // A newer load took over.
            if Task.isCancelled || l != location { return }
            isReading = false
            // Big folders are looked at less often.
            nextLook = Date(timeIntervalSinceNow: Date().timeIntervalSince(began) * 20)
            if isLoading { isLoading = false }
            switch r {
            case .success(let (x, m)):
                if let m { m.password = m.password ?? mount?.password; mount = m }
                // Unchanged lists stay as they are, so nothing is drawn again.
                if Set(items) != Set(x) || items.count != x.count { items = x }
                if problem != nil { problem = nil }
                if isSealed { isSealed = false }
                let left = selection.intersection(x.map(\.id))
                if left != selection { selection = left }
            case .failure(let e): items = []; problem = e.localizedDescription; isSealed = [.needsPassword, .wrongPassword].contains(e as? TandemError)
            }
        }
    }
    /// Tries a password on the archive shown here. Throws when it's wrong.
    func unlock(_ pw: String) async throws {
        guard case .archive(let u, _) = location else { return }
        if let m = mount {
            guard let e = m.reader.entries.filter({ $0.isEncrypted && !$0.isDirectory }).min(by: { $0.packedSize < $1.packedSize }) else { return }
            try await Task.detached { try m.reader.read(e, password: pw) { _ in } }.value
            m.password = pw
        } else { mount = try await Task.detached { try ArchiveMount(url: u, password: pw) }.value }
        Pane.passwords[u] = pw
        if isSealed { isSealed = false; reload() }
    }
    func reopenArchive() { mount = nil; reload() }
    nonisolated private static func list(_ u: URL, _ hidden: Bool) throws -> [Item] {
        try FileManager.default.contentsOfDirectory(atPath: u.path).compactMap { n in
            if n.hasPrefix(".tandem-") || (!hidden && n.hasPrefix(".")) { return nil }
            let f = u.appendingPathComponent(n)
            return FileInfo(f, followLinks: true).map { Item(url: f, info: $0) }
        }
    }

    func visible(sort: SortKey, descending: Bool) -> [Item] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let list = q.isEmpty ? items : items.filter { $0.name.localizedCaseInsensitiveContains(q) }
        func byName(_ a: Item, _ b: Item) -> Bool { a.name.localizedStandardCompare(b.name) == .orderedAscending }
        return list.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            let (x, y) = descending ? (b, a) : (a, b)
            switch sort {
            case .name: return byName(x, y)
            case .date: return x.modified == y.modified ? byName(a, b) : (x.modified ?? .distantPast) < (y.modified ?? .distantPast)
            case .size: return x.size == y.size ? byName(a, b) : x.size < y.size
            case .kind: return x.ext == y.ext ? byName(a, b) : x.ext < y.ext
            }
        }
    }
    func toggle(_ i: Item) {
        if !isSelecting { isSelecting = true }
        if selection.remove(i.id) == nil { selection.insert(i.id) }
        if selection.isEmpty { isSelecting = false }
    }
}

/// Folders the app can reach: its own, and ones the user added from Files.
@MainActor final class Places: ObservableObject {
    static let shared = Places()
    struct Place: Identifiable, Hashable { let id: String, name: String, url: URL }
    @Published private(set) var added: [Place] = []
    @Published var favorites: [String] = UserDefaults.standard.stringArray(forKey: "favorites") ?? [] { didSet { UserDefaults.standard.set(favorites, forKey: "favorites") } }
    let home = URL.documentsDirectory
    private var bookmarks: [String: Data] = UserDefaults.standard.dictionary(forKey: "folders") as? [String: Data] ?? [:]

    init() {
        for (k, d) in bookmarks {
            var stale = false
            guard let u = try? URL(resolvingBookmarkData: d, bookmarkDataIsStale: &stale), u.startAccessingSecurityScopedResource() else { continue }
            if stale, let n = try? u.bookmarkData() { bookmarks[k] = n }
            added.append(Place(id: k, name: u.lastPathComponent, url: u))
        }
        added.sort { $0.name < $1.name }
        UserDefaults.standard.set(bookmarks, forKey: "folders")
    }
    func add(_ u: URL) -> Place? {
        guard u.startAccessingSecurityScopedResource() else { return nil }
        if let p = added.first(where: { $0.url.standardizedFileURL == u.standardizedFileURL }) { return p }
        guard let d = try? u.bookmarkData() else { return nil }
        let p = Place(id: UUID().uuidString, name: u.lastPathComponent, url: u)
        added.append(p); bookmarks[p.id] = d; UserDefaults.standard.set(bookmarks, forKey: "folders")
        return p
    }
    func remove(_ p: Place) { added.removeAll { $0 == p }; bookmarks[p.id] = nil; UserDefaults.standard.set(bookmarks, forKey: "folders"); p.url.stopAccessingSecurityScopedResource() }
    func isRoot(_ u: URL) -> Bool { let p = u.standardizedFileURL.path; return p == home.standardizedFileURL.path || added.contains { $0.url.standardizedFileURL.path == p } }
    func name(_ u: URL) -> String { u.standardizedFileURL.path == home.standardizedFileURL.path ? "Tandem" : u.lastPathComponent }
    func toggleFavorite(_ u: URL) { let p = relative(u); if let i = favorites.firstIndex(of: p) { favorites.remove(at: i) } else { favorites.append(p) } }
    func isFavorite(_ u: URL) -> Bool { favorites.contains(relative(u)) }
    func favoriteURL(_ s: String) -> URL { URL(fileURLWithPath: s.hasPrefix("~") ? NSHomeDirectory() + s.dropFirst() : s) }
    private func relative(_ u: URL) -> String { let h = NSHomeDirectory(); return u.path.hasPrefix(h) ? "~" + u.path.dropFirst(h.count) : u.path }
}

/// Long work, one job after another, with progress and undo.
@MainActor final class Jobs: ObservableObject {
    struct Outcome { var message = "", moved: [Transfer.Moved] = [], made: [URL] = [] }
    final class Job: ObservableObject, Identifiable {
        enum State { case waiting, running, done(String), failed(String), cancelled }
        let id = UUID(), title: String, control = JobControl()
        @Published var state = State.waiting
        init(_ t: String) { title = t }
        var isActive: Bool { switch state { case .waiting, .running: true; default: false } }
    }
    @Published private(set) var list: [Job] = []
    @Published var toast: Toast?
    struct Toast: Identifiable { let id = UUID(); let text: String, isError: Bool, undo: [Transfer.Moved] }
    private var last: Task<Void, Never>?
    var active: [Job] { list.filter(\.isActive) }

    func run(_ title: String, _ work: @escaping (JobControl) async throws -> Outcome, then: (@MainActor (Outcome) -> Void)? = nil) {
        let job = Job(title); list.insert(job, at: 0)
        if list.count > 40 { list = list.filter(\.isActive) + list.filter { !$0.isActive }.prefix(20) }
        let before = last
        last = Task {
            await before?.value
            if job.control.isCancelled { job.state = .cancelled; objectWillChange.send(); return }
            job.state = .running; objectWillChange.send()
            // Ending it in time matters: iOS closes apps that don't.
            var bg = UIBackgroundTaskIdentifier.invalid
            let end = { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg); bg = .invalid } }
            bg = UIApplication.shared.beginBackgroundTask(withName: title, expirationHandler: end)
            let r = await Task.detached(priority: .userInitiated) { () -> Result<Outcome, Error> in
                do { return .success(try await work(job.control)) } catch { return .failure(error) }
            }.value
            end()
            switch r {
            case .success(let o):
                job.state = .done(o.message); show(Toast(text: o.message.isEmpty ? title : o.message, isError: false, undo: o.moved)); then?(o)
            case .failure(let e) where e is CancellationError: job.state = .cancelled
            case .failure(let e): job.state = .failed(e.localizedDescription); show(Toast(text: e.localizedDescription, isError: true, undo: []))
            }
            objectWillChange.send(); Workspace.shared.refresh()
        }
    }
    func show(_ t: Toast) {
        withAnimation(.snappy) { toast = t }
        Task { try? await Task.sleep(for: .seconds(t.isError ? 8 : 5)); if toast?.id == t.id { withAnimation { toast = nil } } }
    }
    func undo(_ m: [Transfer.Moved]) {
        toast = nil
        run("Undo", { _ in
            for x in m.reversed() {
                let to = FileNames.exists(x.from) ? FileNames.free(x.from) : x.from
                try FileManager.default.moveItem(at: x.to, to: to); Trash.forget(x.to)
            }
            return Outcome(message: "Undone")
        })
    }
    func clear() { list.removeAll { !$0.isActive } }
}

/// Everything the two panes share.
@MainActor final class Workspace: ObservableObject {
    static let shared = Workspace()
    let a: Pane, b: Pane, jobs = Jobs()
    @Published var activeID = "a"
    @Published var sheet: SheetKind?
    @Published var preview: URL?
    @Published var clash: PendingTransfer?
    @Published var share: ShareItems?
    var dragged: (items: [Item], from: Pane)?
    /// Where text files opened from archives came from.
    private var origins: [URL: (archive: URL, folder: String, password: String?, pane: Pane)] = [:]

    struct PendingTransfer: Identifiable { let id = UUID(); let urls: [URL], dir: URL, move: Bool, count: Int }
    struct ShareItems: Identifiable { let id = UUID(); let urls: [URL] }
    enum SheetKind: Identifiable {
        case compress([Item], Pane), extract([Item], Pane), convert([URL], URL), pdf(URL), print(URL), model(URL), text(URL), tags([URL]), info(Item), rename(Item, Pane), newFolder(Pane), password(Pane, () -> Void), jobs, settings, merge([URL], URL)
        var isFull: Bool { switch self { case .pdf, .print, .merge, .text, .model: true; default: false } }
        var id: String {
            switch self { case .compress: "compress"; case .extract: "extract"; case .convert: "convert"; case .pdf(let u): "pdf" + u.path; case .print(let u): "print" + u.path; case .model(let u): "model" + u.path; case .text(let u): "text" + u.path; case .tags: "tags"; case .info(let i): "info" + i.id
            case .rename: "rename"; case .newFolder: "newFolder"; case .password: "password"; case .jobs: "jobs"; case .settings: "settings"; case .merge: "merge" }
        }
    }

    init() {
        let home = URL.documentsDirectory
        _ = Places.shared
        func saved(_ k: String) -> URL {
            guard let s = UserDefaults.standard.string(forKey: "pane." + k) else { return home }
            let u = URL(fileURLWithPath: s.hasPrefix("~") ? NSHomeDirectory() + s.dropFirst() : s)
            return FileInfo(u, followLinks: true)?.kind == .folder ? u : home
        }
        a = Pane("a", color: .blue, at: saved("a")); b = Pane("b", color: .orange, at: saved("b"))
        Trash.purge()
    }
    var active: Pane { activeID == "a" ? a : b }
    var other: Pane { activeID == "a" ? b : a }
    func opposite(_ p: Pane) -> Pane { p === a ? b : a }
    func activate(_ p: Pane) { if activeID != p.id { activeID = p.id } }
    func refresh() { a.reload(); b.reload() }
    /// Runs while the app is in front.
    func keepCurrent() async {
        a.renew(); b.renew()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            if Task.isCancelled { return }
            a.look(); b.look()
        }
    }
    func fail(_ s: String) { jobs.show(.init(text: s, isError: true, undo: [])) }

    // MARK: Opening

    /// A file another app asks to open. One that is already in reach is shown, others are copied in.
    func arrive(_ u: URL) {
        let p = u.standardizedFileURL.path
        if ([Places.shared.home] + Places.shared.added.map(\.url)).contains(where: { p.hasPrefix($0.standardizedFileURL.path + "/") }), let i = FileInfo(u, followLinks: true) {
            active.go(.folder(u.deletingLastPathComponent())); open(Item(url: u, info: i), in: active)
        } else {
            let dir = active.folder ?? Places.shared.home
            active.go(.folder(dir)); take([u], into: dir)
        }
    }

    func open(_ i: Item, in p: Pane) {
        activate(p)
        if case .trash = p.location { p.toggle(i); return }
        if let u = i.url {
            switch i.kind {
            case .folder: p.go(.folder(u))
            case .archive: p.go(.archive(u, ""))
            case .pdf: sheet = .pdf(u)
            case .model: sheet = .model(u)
            case .text where i.size < 4_000_000: sheet = .text(u)
            default: preview = u
            }
            return
        }
        guard case .archive(let z, let inside) = p.location else { return }
        if i.isFolder { p.go(.archive(z, i.id)); return }
        unlocked(p, [i]) { [self] in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), m = p.mount!
            jobs.run("Opening “\(i.name)”", { c in
                try Archives.extract(m.reader, entries: m.entries([i]), relativeTo: (i.id as NSString).deletingLastPathComponent, into: dir, password: m.password, control: c)
                return .init(message: "Opened “\(i.name)”")
            }) { _ in
                let u = dir.appendingPathComponent(i.name)
                switch i.kind {
                case .archive: p.go(.archive(u, ""))
                case .model: self.sheet = .model(u)
                // Saved changes go back into the archive.
                case .text where i.size < 4_000_000 && m.canEdit: self.origins[u] = (z, inside, m.password, p); self.sheet = .text(u)
                default: self.preview = u
                }
            }
        }
    }
    /// Puts a text file that was opened from an archive back into it.
    func saved(_ u: URL) {
        guard let o = origins[u] else { return refresh() }
        jobs.run("Updating “\(o.archive.lastPathComponent)”", { c in
            try Archives.edit(o.archive, add: [u], into: o.folder, password: o.password, control: c)
            return .init(message: "Saved “\(u.lastPathComponent)” in “\(o.archive.lastPathComponent)”")
        }) { _ in o.pane.reopenArchive() }
    }
    /// Asks for the password before changing an archive that needs it.
    func editing(_ p: Pane, _ then: @escaping () -> Void) {
        if let m = p.mount, m.needsPasswordToEdit, m.password == nil { sheet = .password(p, then) } else { then() }
    }
    /// Asks for the archive's password once, when something chosen needs it.
    func unlocked(_ p: Pane, _ items: [Item], _ then: @escaping () -> Void) {
        guard let m = p.mount else { return }
        if m.password == nil, m.entries(items).contains(where: \.isEncrypted) { sheet = .password(p, then) } else { then() }
    }

    // MARK: Between panes

    func transfer(_ items: [Item], from: Pane, to: Pane, move: Bool) {
        if case .folder(let dir) = to.location { transfer(items, from: from, into: dir, move: move) }
        else if case .archive(let z, let inside) = to.location, to.canWrite {
            let urls = items.compactMap(\.url)
            guard urls.count == items.count else { return fail("Extract these first, then add them to the other archive.") }
            guard !urls.contains(where: { Transfer.inside(z, $0) }) else { return fail("An archive can't go into itself.") }
            let pw = to.mount?.password
            if to.mount?.isLocked == true, pw == nil { sheet = .password(to, { self.transfer(items, from: from, to: to, move: move) }); return }
            jobs.run("Adding to “\(z.lastPathComponent)”", { c in
                try Archives.edit(z, add: urls, into: inside, password: pw, control: c)
                var moved: [Transfer.Moved] = []
                if move { for u in urls { moved.append(.init(from: u, to: try Trash.put(u))) } }
                return .init(message: "Added \(urls.count.items) to “\(z.lastPathComponent)”")
            }) { _ in to.reopenArchive() }
            from.isSelecting = false
        } else { fail("Files can't be put there.") }
    }
    func transfer(_ items: [Item], from: Pane, into dir: URL, move: Bool) {
        if items.isEmpty { return }
        from.isSelecting = false
        if let m = from.mount {
            let base = { () -> String in if case .archive(_, let p) = from.location { return p }; return "" }()
            unlocked(from, items) { [self] in
                jobs.run("Extracting", { c in
                    try Archives.extract(m.reader, entries: m.entries(items), relativeTo: base, into: dir, password: m.password, control: c)
                    return .init(message: "Extracted \(items.count.items)")
                })
            }
            return
        }
        let urls = items.compactMap(\.url)
        let same = urls.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL }
        if move, same { return fail("Both sides show the same folder. Open another folder on one side.") }
        let n = same ? 0 : urls.filter { FileNames.exists(dir.appendingPathComponent($0.lastPathComponent)) }.count
        if n > 0 { clash = PendingTransfer(urls: urls, dir: dir, move: move, count: n) } else { start(urls, dir, move, .keepBoth) }
    }
    func start(_ urls: [URL], _ dir: URL, _ move: Bool, _ clash: Transfer.Clash) {
        jobs.run(move ? "Moving \(urls.count.items)" : "Copying \(urls.count.items)", { c in
            let r = try Transfer.run(urls, into: dir, move: move, clash: clash, control: c)
            return .init(message: "\(move ? "Moved" : "Copied") \(r.count.items) to “\(await Places.shared.name(dir))”", moved: move ? r : [], made: r.map(\.to))
        })
    }

    // MARK: Single-pane actions

    func delete(_ items: [Item], in p: Pane) {
        p.isSelecting = false
        if case .trash = p.location {
            jobs.run("Deleting", { _ in for u in items.compactMap(\.url) { try Trash.deleteForever(u) }; return .init(message: "Deleted \(items.count.items) for good") }); return
        }
        if case .archive(let z, _) = p.location {
            let gone = Set(items.map(\.id)), folders = items.filter(\.isFolder).map { $0.id + "/" }
            editing(p) { [self] in
                let pw = p.mount?.password
                jobs.run("Removing from “\(z.lastPathComponent)”", { c in
                    try Archives.edit(z, remove: { e in gone.contains(e) || folders.contains { e.hasPrefix($0) } }, password: pw, control: c)
                    return .init(message: "Removed \(items.count.items) from the archive")
                }) { _ in p.reopenArchive() }
            }
            return
        }
        jobs.run("Deleting", { _ in
            var m: [Transfer.Moved] = []
            for u in items.compactMap(\.url) { m.append(.init(from: u, to: try Trash.put(u))) }
            return .init(message: "Moved \(items.count.items) to Recently Deleted", moved: m)
        })
    }
    func restore(_ items: [Item], in p: Pane) {
        p.isSelecting = false
        jobs.run("Restoring", { _ in for u in items.compactMap(\.url) { _ = try Trash.restore(u) }; return .init(message: "Restored \(items.count.items)") })
    }
    func duplicate(_ items: [Item]) {
        let urls = items.compactMap(\.url)
        guard let dir = urls.first?.deletingLastPathComponent() else { return }
        start(urls, dir, false, .keepBoth)
    }
    func rename(_ i: Item, in p: Pane, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != i.name else { return }
        guard !name.contains("/"), name != ".", name != "..", !name.hasPrefix(".tandem-") else { return fail("That name can't be used.") }
        if let u = i.url {
            let to = u.deletingLastPathComponent().appendingPathComponent(name)
            // Changing only capital letters looks like an existing file on some disks.
            if FileNames.exists(to), name.lowercased() != i.name.lowercased() { return fail("“\(name)” already exists here.") }
            jobs.run("Renaming", { _ in try FileManager.default.moveItem(at: u, to: to); return .init(message: "Renamed to “\(name)”", moved: [.init(from: u, to: to)]) })
        } else if case .archive(let z, _) = p.location {
            let up = (i.id as NSString).deletingLastPathComponent, new = up.isEmpty ? name : up + "/" + name
            if p.items.contains(where: { $0.name == name }) { return fail("“\(name)” already exists here.") }
            editing(p) { [self] in
                let pw = p.mount?.password
                jobs.run("Renaming in archive", { c in
                    try Archives.edit(z, rename: { $0 == i.id ? new : $0.hasPrefix(i.id + "/") ? new + $0.dropFirst(i.id.count) : $0 }, password: pw, control: c)
                    return .init(message: "Renamed to “\(name)”")
                }) { _ in p.reopenArchive() }
            }
        }
    }
    func newFolder(_ name: String, in p: Pane) {
        guard let dir = p.folder, let n = FileNames.safeRelative(name) else { return }
        do { try FileManager.default.createDirectory(at: FileNames.free(dir.appendingPathComponent(n)), withIntermediateDirectories: true); refresh() } catch { fail(error.localizedDescription) }
    }
    func newText(in p: Pane) {
        guard let dir = p.folder else { return }
        let u = FileNames.free(dir.appendingPathComponent("Untitled.txt"))
        do { try Data().write(to: u); refresh(); sheet = .text(u) } catch { fail(error.localizedDescription) }
    }
    /// Files handed over by other apps, the photo picker or a drop.
    func take(_ urls: [URL], into dir: URL, scoped: Bool = true, removeAfter: Bool = false) {
        jobs.run("Importing \(urls.count.items)", { c in
            var made: [URL] = []
            for u in urls {
                let ok = scoped && u.startAccessingSecurityScopedResource(); defer { if ok { u.stopAccessingSecurityScopedResource() } }
                made += try Transfer.run([u], into: dir, move: false, clash: .keepBoth, control: c).map(\.to)
                if removeAfter { try? FileManager.default.removeItem(at: u) }
            }
            return .init(message: "Added \(made.count.items)", made: made)
        })
    }
}

extension Int { var items: String { self == 1 ? "1 item" : "\(self) items" } }

import MapKit
import SwiftUI
import TandemCore

enum Metadata {
    static func canEdit(_ i: Item) -> Bool {
        switch i.kind {
        case .audio: AudioTags.canEdit(i.name)
        case .image: ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"].contains(i.ext)
        case .video: ["mp4", "mov", "m4v"].contains(i.ext)
        case .pdf: true
        default: false
        }
    }
}

/// Edits what files say about themselves. With several files, only fields that were changed are written.
struct MetadataView: View {
    let urls: [URL]
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let kinds = Set(urls.map { Item.kind($0.lastPathComponent, folder: false) })
        NavigationStack {
            Group {
                if kinds.count > 1 { ContentUnavailableView("Mixed Files", systemImage: "tag", description: Text("Choose files of one kind, such as only songs or only photos.")) }
                else {
                    switch kinds.first {
                    case .audio: SongDetails(urls: urls)
                    case .image: PhotoDetails(urls: urls)
                    case .video: VideoDetails(urls: urls)
                    default: PDFDetails(urls: urls)
                    }
                }
            }
            .navigationTitle(urls.count == 1 ? "Metadata" : "Metadata of \(urls.count) files").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

/// Text fields for a set of keys, remembering which ones were touched.
struct FieldSet {
    var values: [String: String] = [:], mixed = Set<String>(), touched = Set<String>()
    init() {}
    init(_ all: [[String: String]], keys: [String]) {
        for k in keys { let v = Set(all.map { $0[k] ?? "" }); if v.count == 1 { values[k] = v.first } else { mixed.insert(k) } }
    }
    subscript(k: String) -> String { get { values[k] ?? "" } set { if newValue != values[k] ?? "" { values[k] = newValue; touched.insert(k) } } }
}
struct FieldRow: View {
    let title: String
    @Binding var set: FieldSet
    let key: String
    var long = false, keyboard = UIKeyboardType.default
    var body: some View {
        LabeledContent(title) {
            TextField(set.mixed.contains(key) && !set.touched.contains(key) ? "Mixed" : "None", text: Binding(get: { set[key] }, set: { set[key] = $0 }), axis: long ? .vertical : .horizontal)
                .multilineTextAlignment(long ? .leading : .trailing).lineLimit(long ? 1...8 : 1...1).keyboardType(keyboard)
        }
    }
}

struct SongDetails: View {
    let urls: [URL]
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var f = FieldSet()
    @State private var cover: Data?
    @State private var coverTouched = false
    @State private var picking = false
    @State private var format = ""
    @State private var number = false
    private let rows: [(String, AudioTags.Key)] = [("Title", .title), ("Artist", .artist), ("Album", .album), ("Album artist", .albumArtist), ("Composer", .composer), ("Genre", .genre), ("Date", .date)]
    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Group { if let cover, let i = UIImage(data: cover) { Image(uiImage: i).resizable().scaledToFill() } else { Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.tertiarySystemFill)) } }
                        .frame(width: 96, height: 96).clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 8) {
                        Button(cover == nil ? "Choose Cover…" : "Change Cover…") { picking = true }
                        if cover != nil { Button("Remove Cover", role: .destructive) { cover = nil; coverTouched = true } }
                        Text(format).font(.caption).foregroundStyle(.secondary)
                    }.buttonStyle(.borderless)
                }
            }
            Section { ForEach(rows, id: \.1) { r in FieldRow(title: r.0, set: $f, key: r.1.rawValue) } }
            Section {
                if !number { pair("Track", .track, .trackTotal) }
                pair("Disc", .disc, .discTotal)
                if urls.count > 1 { Toggle("Number tracks in this order", isOn: $number) }
            }
            Section { FieldRow(title: "Comment", set: $f, key: "comment", long: true); FieldRow(title: "Lyrics", set: $f, key: "lyrics", long: true) }
            Section {} footer: { Text("Only the tags change. The sound itself is copied as it is.") }
        }
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(f.touched.isEmpty && !coverTouched && !number) } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.image]) { r in
            guard case .success(let u) = r else { return }
            let ok = u.startAccessingSecurityScopedResource(); defer { if ok { u.stopAccessingSecurityScopedResource() } }
            guard let d = try? Data(contentsOf: u), let i = UIImage(data: d) else { return ws.fail("That picture can't be used.") }
            // Players only expect JPEG and PNG.
            let plain = d.starts(with: [0xff, 0xd8]) || d.starts(with: [0x89, 0x50])
            cover = plain && d.count < 5_000_000 ? d : i.preparingThumbnail(of: { let z = min(1, 1400 / max(i.size.width, i.size.height)); return CGSize(width: i.size.width * z, height: i.size.height * z) }())?.jpegData(compressionQuality: 0.9)
            coverTouched = true
        }
        .task {
            let t = await Task.detached { [urls] in urls.map(AudioTags.read) }.value
            f = FieldSet(t.map { x in Dictionary(uniqueKeysWithValues: x.values.map { ($0.key.rawValue, $0.value) }) }, keys: AudioTags.Key.allCases.map(\.rawValue))
            if Set(t.map(\.picture)).count == 1 { cover = t[0].picture }
            if urls.count == 1 { format = (try? AudioConvert.details(urls[0]).text) ?? "" }
        }
    }
    private func pair(_ t: String, _ a: AudioTags.Key, _ b: AudioTags.Key) -> some View {
        LabeledContent(t) { HStack { TextField("–", text: Binding(get: { f[a.rawValue] }, set: { f[a.rawValue] = $0 })).frame(width: 50); Text("of").foregroundStyle(.secondary); TextField("–", text: Binding(get: { f[b.rawValue] }, set: { f[b.rawValue] = $0 })).frame(width: 50) }.multilineTextAlignment(.center).keyboardType(.numberPad) }
    }
    private func save() {
        let f = f, cover = cover, ct = coverTouched, urls = urls, number = number
        ws.jobs.run("Saving tags", { c in
            c.total = Int64(urls.count)
            for (i, u) in urls.enumerated() {
                var t = AudioTags.read(u)
                for k in f.touched { if let key = AudioTags.Key(rawValue: k) { t[key] = f[k].trimmingCharacters(in: .whitespacesAndNewlines) } }
                if number { t[.track] = String(i + 1); t[.trackTotal] = String(urls.count) }
                if ct { t.picture = cover }
                guard try t.write(to: u) else { throw TandemError("“\(u.lastPathComponent)” can't hold tags.") }
                try c.advance(1)
            }
            return .init(message: "Saved tags of \(urls.count == 1 ? "1 song" : "\(urls.count) songs")")
        })
        dismiss()
    }
}

struct PhotoDetails: View {
    let urls: [URL]
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var f = FieldSet()
    @State private var first = ImageWork.Info()
    @State private var date: Date?
    @State private var dateTouched = false
    @State private var shift = 0.0
    @State private var place: CLLocationCoordinate2D?
    @State private var placeTouched = false
    @State private var strip = false
    @State private var camera = MapCameraPosition.automatic
    @State private var query = ""
    @State private var problem: String?
    private static let keys = ["title", "caption", "keywords", "artist", "copyright", "make", "model"]
    var body: some View {
        Form {
            if let problem { Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
            Section("Date taken") {
                if date != nil { DatePicker("Date", selection: Binding(get: { date ?? Date() }, set: { date = $0; dateTouched = true }), displayedComponents: [.date, .hourAndMinute]); Button("Remove Date", role: .destructive) { date = nil; dateTouched = true } }
                else { Button("Set Date…") { date = Date(); dateTouched = true } }
                if urls.count > 1, !dateTouched { Stepper("Shift all by \(shift.formatted()) h", value: $shift, in: -999...999, step: 0.5) }
            }
            Section {
                MapReader { r in
                    Map(position: $camera) { if let place { Marker("Photo", coordinate: place) } }.frame(height: 200).listRowInsets(EdgeInsets())
                        .onTapGesture { p in if let c = r.convert(p, from: .local) { place = c; placeTouched = true } }
                }
                HStack { TextField("Find a place", text: $query).onSubmit(find); Button("Find", action: find).disabled(query.isEmpty).buttonStyle(.borderless) }
                if let place { LabeledContent("Position", value: "\(place.latitude.formatted(.number.precision(.fractionLength(5)))), \(place.longitude.formatted(.number.precision(.fractionLength(5))))"); Button("Remove Location", role: .destructive) { self.place = nil; placeTouched = true } }
            } header: { Text("Location") } footer: { Text(urls.count > 1 && !placeTouched ? "Tap the map to give all photos this place. Otherwise each keeps its own." : "Tap the map to set the place.") }
            Section { FieldRow(title: "Title", set: $f, key: "title"); FieldRow(title: "Caption", set: $f, key: "caption", long: true); FieldRow(title: "Keywords", set: $f, key: "keywords"); FieldRow(title: "Artist", set: $f, key: "artist"); FieldRow(title: "Copyright", set: $f, key: "copyright") }
            Section("Camera") {
                FieldRow(title: "Make", set: $f, key: "make"); FieldRow(title: "Model", set: $f, key: "model")
                if urls.count == 1 { if !first.exposure.isEmpty { LabeledContent("Exposure", value: first.exposure) }; LabeledContent("Size", value: first.size) }
            }
            Section { Button("Remove All Metadata", role: .destructive) { strip = true } } footer: { Text("Changes are written without compressing the photo again.") }
        }
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Save") { save(false) }.disabled(f.touched.isEmpty && !dateTouched && !placeTouched && shift == 0) } }
        .confirmationDialog("Remove date, place, camera and everything else from \(urls.count == 1 ? "this photo" : "\(urls.count) photos")?", isPresented: $strip, titleVisibility: .visible) { Button("Remove All", role: .destructive) { save(true) } }
        .task {
            do {
                let all = try await Task.detached { [urls] in try urls.map(ImageWork.info) }.value
                first = all[0]
                f = FieldSet(all.map { ["title": $0.title, "caption": $0.caption, "keywords": $0.keywords, "artist": $0.artist, "copyright": $0.copyright, "make": $0.make, "model": $0.model] }, keys: Self.keys)
                if Set(all.map(\.date)).count == 1 { date = first.date }
                if Set(all.map { "\($0.latitude ?? 999),\($0.longitude ?? 999)" }).count == 1, let a = first.latitude, let b = first.longitude { place = .init(latitude: a, longitude: b); camera = .region(.init(center: place!, latitudinalMeters: 3000, longitudinalMeters: 3000)) }
            } catch { problem = error.localizedDescription }
        }
    }
    private func find() {
        let r = MKLocalSearch.Request(); r.naturalLanguageQuery = query
        Task {
            guard let i = try? await MKLocalSearch(request: r).start().mapItems.first else { problem = "No place called “\(query)” was found."; return }
            problem = nil; place = i.placemark.coordinate; placeTouched = true; camera = .region(.init(center: i.placemark.coordinate, latitudinalMeters: 3000, longitudinalMeters: 3000))
        }
    }
    private func save(_ all: Bool) {
        let f = f, date = date, dt = dateTouched, place = place, pt = placeTouched, shift = shift, urls = urls
        ws.jobs.run(all ? "Removing metadata" : "Saving photo details", { c in
            c.total = Int64(urls.count)
            for u in urls {
                var i = try ImageWork.info(u); let t = f.touched
                if t.contains("title") { i.title = f["title"] }; if t.contains("caption") { i.caption = f["caption"] }; if t.contains("keywords") { i.keywords = f["keywords"] }
                if t.contains("artist") { i.artist = f["artist"] }; if t.contains("copyright") { i.copyright = f["copyright"] }; if t.contains("make") { i.make = f["make"] }; if t.contains("model") { i.model = f["model"] }
                if dt { i.date = date } else if shift != 0 { i.date = i.date?.addingTimeInterval(shift * 3600) }
                if pt { i.latitude = place?.latitude; i.longitude = place?.longitude }
                try ImageWork.write(i, to: u, removeAll: all); try c.advance(1)
            }
            return .init(message: all ? "Removed metadata from \(urls.count == 1 ? "1 photo" : "\(urls.count) photos")" : "Saved details of \(urls.count == 1 ? "1 photo" : "\(urls.count) photos")")
        })
        dismiss()
    }
}

struct VideoDetails: View {
    let urls: [URL]
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var f = FieldSet()
    var body: some View {
        Form {
            Section { ForEach(VideoWork.keys, id: \.name) { k in FieldRow(title: k.name, set: $f, key: k.name, long: k.name == "Description") } } footer: { Text("Dates look like 2026-12-25T18:30:00Z and places like +48.8584+002.2945/. Picture and sound are copied as they are.") }
            Section { Button("Remove Personal Metadata", role: .destructive) { save(true) } } footer: { Text("Removes the place, titles and similar details.") }
        }
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Save") { save(false) }.disabled(f.touched.isEmpty) } }
        .task { var all: [[String: String]] = []; for u in urls { all.append((try? await VideoWork.info(u)) ?? [:]) }; f = FieldSet(all, keys: VideoWork.keys.map(\.name)) }
    }
    private func save(_ all: Bool) {
        let f = f, urls = urls
        ws.jobs.run("Saving video details", { c in
            for u in urls { var v = try await VideoWork.info(u); for k in f.touched { v[k] = f[k] }; try await VideoWork.write(v, removeAll: all, to: u, control: c) }
            return .init(message: "Saved details of \(urls.count == 1 ? "1 video" : "\(urls.count) videos")")
        })
        dismiss()
    }
}

struct PDFDetails: View {
    let urls: [URL]
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var f = FieldSet()
    @State private var problem: String?
    var body: some View {
        Form {
            if let problem { Section { Label(problem, systemImage: "lock").foregroundStyle(.orange) } }
            Section { ForEach(["Title", "Author", "Subject", "Keywords", "Creator", "Producer"], id: \.self) { FieldRow(title: $0, set: $f, key: $0) } }
        }
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(f.touched.isEmpty || problem != nil) } }
        .task {
            do { f = FieldSet(try urls.map { u in let p = try PDFFile(url: u); if p.isEncrypted { throw TandemError("“\(u.lastPathComponent)” is protected. Open it to change its details.") }; return Dictionary(PDFTools.info(p).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a }) }, keys: ["Title", "Author", "Subject", "Keywords", "Creator", "Producer"]) }
            catch { problem = error.localizedDescription }
        }
    }
    private func save() {
        let f = f, urls = urls
        ws.jobs.run("Saving PDF details", { c in
            for u in urls { try PDFTools.update(PDFFile(url: u), info: Dictionary(uniqueKeysWithValues: f.touched.map { ($0, f[$0]) }), control: c).write(to: u, options: .atomic) }
            return .init(message: "Saved details of \(urls.count == 1 ? "1 PDF" : "\(urls.count) PDFs")")
        })
        dismiss()
    }
}

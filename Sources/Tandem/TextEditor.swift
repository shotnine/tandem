import CoreText
import PDFKit
import SwiftUI
import TandemCore

/// Fonts for changed text: the iPhone's own, and two that fit documents made in Word.
final class FontLibrary: @unchecked Sendable {
    static let shared = FontLibrary()
    struct Family: Identifiable, Hashable, Sendable { let name: String, note: String; var id: String { name } }
    static let families: [Family] = {
        let bundled = [Family(name: "Carlito", note: "like Calibri"), Family(name: "Caladea", note: "like Cambria")]
        let notes = ["Arial": "like Helvetica, Liberation Sans"]
        let system = ["Arial", "Helvetica Neue", "Times New Roman", "Courier New", "Georgia", "Verdana", "Trebuchet MS", "Palatino", "Gill Sans", "Avenir", "Avenir Next", "Optima", "Baskerville", "Charter", "Cochin", "Didot", "Futura", "Hoefler Text", "Rockwell", "American Typewriter", "Menlo", "Arial Rounded MT Bold"]
        return bundled + system.filter { !UIFont.fontNames(forFamilyName: $0).isEmpty }.map { Family(name: $0, note: notes[$0] ?? "") }
    }()
    private let lock = NSLock()
    private var cache: [String: PDFFontFile?] = [:]

    func file(_ family: String, bold: Bool, italic: Bool) -> PDFFontFile? {
        let key = "\(family)|\(bold)|\(italic)"
        lock.lock(); defer { lock.unlock() }
        if let f = cache[key] { return f }
        let f = load(family, bold, italic); cache[key] = .some(f); return f
    }
    private func load(_ family: String, _ bold: Bool, _ italic: Bool) -> PDFFontFile? {
        let style = bold && italic ? "BoldItalic" : bold ? "Bold" : italic ? "Italic" : "Regular"
        if ["Carlito", "Caladea"].contains(family) {
            return Bundle.module.url(forResource: "\(family)-\(style)", withExtension: "ttf", subdirectory: "Fonts").flatMap { try? Data(contentsOf: $0) }.flatMap { PDFFontFile(name: "\(family)-\(style)", bold: bold, italic: italic, data: $0) }
        }
        var want: UIFontDescriptor.SymbolicTraits = []; if bold { want.insert(.traitBold) }; if italic { want.insert(.traitItalic) }
        let plain = UIFontDescriptor(fontAttributes: [.family: family]), font = UIFont(descriptor: plain.withSymbolicTraits(want) ?? plain, size: 12)
        guard font.familyName == family else { return nil }
        let has = font.fontDescriptor.symbolicTraits, ct = font as CTFont
        var tables: [String: Data] = [:]
        for t in PDFFontFile.tables { if let d = CTFontCopyTable(ct, t.utf8.reduce(0) { $0 << 8 | UInt32($1) }, []) { tables[t] = d as Data } }
        return PDFFontFile(name: font.fontName, bold: has.contains(.traitBold), italic: has.contains(.traitItalic), tables: tables)
    }
    /// The families that exist as embeddable fonts and have these letters, most similar first.
    func ranked(for s: PDFTextStyle, text: String) -> [Family] {
        Self.families.compactMap { f in file(f.name, bold: s.bold, italic: s.italic).flatMap { $0.has(text) ? (f, $0.distance(to: s)) : nil } }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

/// Changes one line, and shows it in place before it is done.
struct LineEditor: View {
    let line: PDFTextLine, page: Int, state: PDFStudio.State
    let done: (PDFTextChange) -> Void
    private struct Options: Hashable, Sendable { var text: String, anchor: PDFTextChange.Anchor, right, up: Double, whole: Bool, family: String?, bold, italic: Bool }
    @State private var o: Options
    @State private var families: [FontLibrary.Family] = []
    @State private var image: UIImage?
    @State private var problem: String?
    @State private var working = false
    @Environment(\.dismiss) private var dismiss
    init(line: PDFTextLine, page: Int, state: PDFStudio.State, done: @escaping (PDFTextChange) -> Void) {
        self.line = line; self.page = page; self.state = state; self.done = done
        _o = State(initialValue: Options(text: line.text, anchor: .start, right: 0, up: 0, whole: true, family: nil, bold: line.style.bold, italic: line.style.italic))
    }
    private var changed: Bool { o.text != line.text || o.right != 0 || o.up != 0 || o.family != nil }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color(.secondarySystemBackground)
                    if let image { Image(uiImage: image).resizable().scaledToFit().padding(8).opacity(working ? 0.6 : 1) }
                    if image == nil { ProgressView() }
                }.frame(height: 170).accessibilityLabel("Preview")
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red).padding(8) }
                Form {
                    Section { TextField("Text", text: $o.text, axis: .vertical).lineLimit(1...4).autocorrectionDisabled() } footer: { Text("Leave it empty to remove the line.") }
                    Section {
                        Picker("Line up with old text", selection: $o.anchor) { Text("Start").tag(PDFTextChange.Anchor.start); Text("Center").tag(PDFTextChange.Anchor.center); Text("End").tag(PDFTextChange.Anchor.end) }.pickerStyle(.segmented)
                        shift("Left or right", $o.right, "arrow.left", "arrow.right", o.right < 0 ? "left" : "right")
                        shift("Up or down", $o.up, "arrow.down", "arrow.up", o.up < 0 ? "down" : "up")
                        Picker("Move", selection: $o.whole) { Text("Whole line").tag(true); Text("Changed words only").tag(false) }
                    } header: { Text("Position") } footer: { Text("Shifts are in characters of the original size (\(line.style.size.formatted(.number.precision(.fractionLength(0...1)))) pt).") }
                    Section {
                        Picker("Font", selection: $o.family) {
                            Text("Original").tag(String?.none)
                            ForEach(Array(families.enumerated()), id: \.element) { i, f in Text(f.name + (i == 0 ? " (closest)" : f.note.isEmpty ? "" : " (\(f.note))")).tag(String?.some(f.name)) }
                        }.pickerStyle(.navigationLink)
                        if o.family != nil { Toggle("Bold", isOn: $o.bold); Toggle("Italic", isOn: $o.italic) }
                    } footer: { Text("Original: \(line.style.family.isEmpty ? "unknown" : line.style.family). Letters that it doesn't have use the closest font. Another font is used for the \(o.whole ? "whole line" : "changed words").") }
                }
            }
            .navigationTitle("Change Text").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Change") { let o = o, l = line; Task { let c = await Task.detached { Self.change(o, l) }.value; dismiss(); done(c) } }.disabled(!changed || problem != nil || working) }
            }
        }
        .presentationDetents([.large])
        .task(id: o) { await update() }
        .task(id: o.text) { let s = line.style, t = o.text; let f = await Task.detached { FontLibrary.shared.ranked(for: s, text: t) }.value; if !Task.isCancelled { families = f.contains { $0.name == o.family } || o.family == nil ? f : f + FontLibrary.families.filter { $0.name == o.family } } }
    }
    private func shift(_ title: String, _ v: Binding<Double>, _ less: String, _ more: String, _ way: String) -> some View {
        LabeledContent {
            HStack(spacing: 4) {
                Button { v.wrappedValue -= 0.5 } label: { Image(systemName: less).frame(width: 40, height: 32) }.accessibilityLabel(title + ", less")
                Button { v.wrappedValue += 0.5 } label: { Image(systemName: more).frame(width: 40, height: 32) }.accessibilityLabel(title + ", more")
            }.buttonStyle(.bordered).buttonRepeatBehavior(.enabled)
        } label: {
            Text(title)
            Text(v.wrappedValue == 0 ? "Not shifted" : "\(abs(v.wrappedValue).formatted()) \(abs(v.wrappedValue) == 1 ? "character" : "characters") \(way)")
        }
    }
    private nonisolated static func change(_ o: Options, _ l: PDFTextLine) -> PDFTextChange {
        let lib = FontLibrary.shared
        return PDFTextChange(o.text, anchor: o.anchor, right: o.right, up: o.up, wholeLine: o.whole, font: o.family.flatMap { lib.file($0, bold: o.bold, italic: o.italic) },
                             spare: lib.ranked(for: l.style, text: o.text).first.flatMap { lib.file($0.name, bold: l.style.bold, italic: l.style.italic) })
    }
    private func update() async {
        working = true
        if image != nil { try? await Task.sleep(for: .milliseconds(250)); if Task.isCancelled { return } }
        let o = o, l = line, n = page, s = state
        let r = await Task.detached(priority: .userInitiated) { Result { try Self.picture(o, l, n, s) } }.value
        if Task.isCancelled { return }
        switch r { case .success(let i): image = i; problem = nil; case .failure(let e): problem = e.localizedDescription }
        working = false
    }
    /// The surroundings of the line, with the change made.
    private nonisolated static func picture(_ o: Options, _ l: PDFTextLine, _ page: Int, _ s: PDFStudio.State) throws -> UIImage {
        // Only this page, so long documents stay quick.
        let one = try PDFFile(data: PDFTools.arrange(s.sources.map(\.file), [PDFStudio.pages(s)[page]]))
        let data = try PDFTools.changeText(one, page: 0, [l.id: change(o, l)])
        guard let doc = PDFDocument(data: data), let p = doc.page(at: 0) else { throw TandemError("The preview couldn't be made.") }
        let b = p.bounds(for: .cropBox), size = p.rotation % 180 == 0 ? b.size : CGSize(width: b.height, height: b.width)
        let side = min(4000, max(size.width, size.height) * 3.5), z = side / max(size.width, size.height)
        guard let all = p.thumbnail(of: CGSize(width: size.width * z, height: size.height * z), for: .cropBox).cgImage else { throw TandemError("The preview couldn't be made.") }
        let k = CGFloat(all.width) / size.width, h = max(70, l.height * 4.5), w = min(size.width, max(h * 2.2, l.width + 80))
        let x = max(0, min(size.width - w, l.x + l.width / 2 - w / 2)), y = max(0, min(size.height - h, l.y + l.height / 2 - h / 2))
        guard let part = all.cropping(to: CGRect(x: x * k, y: y * k, width: w * k, height: h * k)) else { throw TandemError("The preview couldn't be made.") }
        return UIImage(cgImage: part)
    }
}

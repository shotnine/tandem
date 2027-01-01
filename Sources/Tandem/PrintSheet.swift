import PDFKit
import SwiftUI
import TandemCore

/// Print preview, and several pages per sheet. Both show exactly what comes out.
struct SheetsTool: View {
    @ObservedObject var pdf: PDFStudio
    let printing: Bool
    private enum Which: Hashable { case all, selected, ranges }
    private struct Options: Hashable, Sendable { var layout: PDFSheetLayout?, pages: [PDFPageRef]?, problem: String? }

    @AppStorage("paper") private var paper = PDFSheetLayout.Paper.usual
    @State private var count: Int
    @State private var fit = true
    @State private var orientation = PDFSheetLayout.Orientation.automatic
    @State private var down = false
    @State private var border = false
    @State private var which = Which.all
    @State private var ranges = ""
    @State private var doc: PDFDocument?
    @State private var data: Data?
    @State private var problem: String?
    @State private var working = true
    @Environment(\.dismiss) private var dismiss
    init(pdf: PDFStudio, printing: Bool) {
        self.pdf = pdf; self.printing = printing
        _count = State(initialValue: printing ? 1 : 2); _which = State(initialValue: printing && !pdf.selection.isEmpty ? .selected : .all)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                preview
                Divider()
                options.frame(maxHeight: 330)
            }
            .navigationTitle(printing ? "Print" : "Pages per Sheet").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(printing ? "Print…" : "Apply", action: go).disabled(working || data == nil) }
            }
        }
        .presentationDetents([.large])
        .task(id: chosen) { await update(chosen) }
    }
    private var preview: some View {
        ZStack {
            Color(.secondarySystemBackground)
            if let problem { ContentUnavailableView("No Preview", systemImage: "doc.questionmark", description: Text(problem)) }
            else if let doc { PDFKitView(doc: doc).opacity(working ? 0.5 : 1) }
            if working, problem == nil { ProgressView() }
        }
        .overlay(alignment: .bottom) {
            if problem == nil, let n = doc?.pageCount { Text("\(n) \(n == 1 ? "sheet" : "sheets")").font(.caption.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 5).background(.regularMaterial, in: Capsule()).padding(8) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var options: some View {
        Form {
            if printing {
                Section {
                    Picker("Pages", selection: $which) { Text("All").tag(Which.all); if !pdf.selection.isEmpty { Text("\(pdf.selection.count) selected").tag(Which.selected) }; Text("Range").tag(Which.ranges) }
                    if which == .ranges { TextField("1-5 8 end", text: $ranges).font(.body.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never) }
                }
            }
            Section {
                Picker("Pages per sheet", selection: $count) { ForEach(PDFSheetLayout.counts.filter { printing || $0 > 1 }, id: \.self) { Text("\($0)").tag($0) } }
                if count == 1 { Toggle("Fit to paper", isOn: $fit) }
                if count > 1 || fit {
                    Picker("Paper", selection: $paper) { ForEach(PDFSheetLayout.Paper.allCases, id: \.self) { Text($0.name).tag($0) } }
                    Picker("Direction", selection: $orientation) { Text("Automatic").tag(PDFSheetLayout.Orientation.automatic); Text("Portrait").tag(PDFSheetLayout.Orientation.portrait); Text("Landscape").tag(PDFSheetLayout.Orientation.landscape) }
                }
                if count > 1 {
                    Picker("Order", selection: $down) { Text("Across, then down").tag(false); Text("Down, then across").tag(true) }
                    Toggle("Line around each page", isOn: $border)
                }
            } footer: { Text(printing ? "Printer, copies and two-sided printing come next." : "All pages are used. Text stays sharp, and form fields become part of the page. Undo brings the old pages back.") }
        }
    }

    private var chosen: Options {
        let layout = count == 1 && !fit ? nil : PDFSheetLayout(perSheet: count, paper: paper, orientation: orientation, down: down, border: border && count > 1, margin: count == 1 ? 0 : 18)
        var o = Options(layout: layout)
        switch which {
        case .all: break
        case .selected: o.pages = pdf.chosenPages?.sorted().map { PDFPageRef(page: $0) }
        case .ranges:
            if ranges.trimmingCharacters(in: .whitespaces).isEmpty { break }
            do { o.pages = try PageRanges.parse(ranges, counts: [pdf.state.slots.count]).flatMap { $0 } } catch { o.problem = error.localizedDescription }
        }
        return o
    }
    private func update(_ o: Options) async {
        working = true; data = nil
        if let p = o.problem { problem = p; working = false; return }
        try? await Task.sleep(for: .milliseconds(200))   // while typing or trying options
        if Task.isCancelled { return }
        let s = pdf.state, printing = printing, control = JobControl()
        do {
            let d = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    let f = try PDFStudio.current(s)
                    return printing ? try PDFTools.printable(f, o.layout, pages: o.pages, control: control) : try PDFTools.sheets(f, o.layout ?? PDFSheetLayout(), control: control)
                }.value
            } onCancel: { control.cancel() }
            if Task.isCancelled { return }
            guard let new = PDFDocument(data: d) else { throw TandemError("The preview couldn't be made.") }
            doc = new; data = d; problem = nil
        } catch { if Task.isCancelled { return }; problem = error.localizedDescription }
        working = false
    }
    private func go() {
        guard let data else { return }
        if printing { Printer.shared.print(data, name: pdf.url.lastPathComponent, size: doc?.page(at: 0)?.bounds(for: .cropBox).size ?? .zero, done: { dismiss() }, failed: { pdf.error = $0 }) }
        else { pdf.selection = []; pdf.take(data); dismiss() }
    }
}

extension PDFSheetLayout.Paper { static var usual: Self { Locale.current.measurementSystem == .us ? .letter : .a4 } }

/// Hands a finished PDF to the system's print panel.
@MainActor final class Printer: NSObject, @preconcurrency UIPrintInteractionControllerDelegate {
    static let shared = Printer()
    private var size = CGSize.zero

    func print(_ data: Data, name: String, size: CGSize, done: @escaping () -> Void, failed: @escaping (String) -> Void) {
        guard UIPrintInteractionController.isPrintingAvailable, UIPrintInteractionController.canPrint(data) else { return failed("This PDF can't be printed on this device.") }
        self.size = size
        let c = UIPrintInteractionController.shared, info = UIPrintInfo.printInfo()
        info.jobName = name; info.outputType = .general; info.orientation = size.width > size.height ? .landscape : .portrait
        c.printInfo = info; c.delegate = self; c.printingItem = data
        let end: UIPrintInteractionController.CompletionHandler = { c, ok, error in
            c.printingItem = nil
            if let error { failed(error.localizedDescription) } else if ok { done() }
        }
        if UIDevice.current.userInterfaceIdiom == .pad, let v = top?.view { c.present(from: CGRect(x: v.bounds.maxX - 60, y: v.safeAreaInsets.top + 40, width: 1, height: 1), in: v, animated: true, completionHandler: end) }
        else { c.present(animated: true, completionHandler: end) }
    }
    private var top: UIViewController? {
        var v = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        while let p = v?.presentedViewController { v = p }
        return v
    }
    func printInteractionController(_ c: UIPrintInteractionController, choosePaper list: [UIPrintPaper]) -> UIPrintPaper {
        // Printers list paper upright.
        UIPrintPaper.bestPaper(forPageSize: CGSize(width: min(size.width, size.height), height: max(size.width, size.height)), withPapersFrom: list)
    }
}

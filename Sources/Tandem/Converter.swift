import PDFKit
import SwiftUI
import TandemCore
import WebKit

/// Everything files can be turned into.
enum Target: Hashable, Identifiable {
    case audio(AudioFormat), image(ImageWork.Format), video(VideoWork.Format)
    case pdf, pdfPages(ImageWork.Format), pdfText, html, text, json, csv, plist
    var id: Self { self }
    var title: String {
        switch self {
        case .audio(let f): f.title; case .image(let f): f.rawValue; case .video(let f): f.rawValue; case .pdf: "PDF"; case .pdfPages(let f): "Pages as \(f.rawValue)"; case .pdfText: "Text"
        case .html: "Web page (HTML)"; case .text: "Plain text"; case .json: "JSON"; case .csv: "CSV table"; case .plist: "Property list"
        }
    }
    var ext: String {
        switch self {
        case .audio(let f): f.fileExtension; case .image(let f), .pdfPages(let f): f.ext; case .video(let f): f.ext; case .pdf: "pdf"; case .pdfText, .text: "txt"; case .html: "html"; case .json: "json"; case .csv: "csv"; case .plist: "plist"
        }
    }
}
struct ConvertOptions: Sendable { var bitrate = 256_000, quality = 0.9, maxSide = 0, keepInfo = true, dpi = 200.0 }

enum Converter {
    static func targets(_ u: URL) -> [Target] {
        let e = u.pathExtension.lowercased()
        switch Item.kind(u.lastPathComponent, folder: false) {
        case .audio: return AudioFormat.allCases.map(Target.audio)
        case .image: return ImageWork.Format.allCases.map(Target.image) + [.pdf]
        case .video: return VideoWork.Format.allCases.map(Target.video)
        case .pdf: return [.pdfPages(.png), .pdfPages(.jpeg), .pdfPages(.heic), .pdfText]
        case .text:
            switch e {
            case "csv", "tsv": return [.json, .pdf]
            case "json": return [.csv, .plist, .pdf]
            case "plist": return [.json]
            case "md", "markdown": return [.html, .pdf]
            case "html", "htm": return [.pdf, .text]
            default: return [.pdf]
            }
        case .document: return e == "rtf" ? [.pdf, .text, .html] : ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtfd"].contains(e) ? [.pdf] : []
        default: return []
        }
    }
    /// What all of the files can become.
    static func targets(_ u: [URL]) -> [Target] {
        guard let f = u.first else { return [] }
        return u.dropFirst().reduce(targets(f)) { have, x in let t = Set(targets(x)); return have.filter(t.contains) }
    }

    /// Returns the files made.
    static func run(_ src: URL, _ t: Target, into dir: URL, _ o: ConvertOptions, control: JobControl) async throws -> [URL] {
        let base = FileNames.withoutExtension(src.lastPathComponent)
        control.detail = src.lastPathComponent
        let dst = FileNames.free(dir.appendingPathComponent(base + "." + t.ext))
        func save(_ d: Data) throws -> [URL] { try d.write(to: dst, options: .atomic); return [dst] }
        func built(_ body: (URL) async throws -> Void) async throws -> [URL] {
            let tmp = dir.appendingPathComponent(".tandem-\(UUID().uuidString).\(t.ext)")
            do { try await body(tmp); try FileManager.default.moveItem(at: tmp, to: dst); return [dst] } catch { try? FileManager.default.removeItem(at: tmp); throw error }
        }
        let e = src.pathExtension.lowercased()
        switch t {
        case .audio(let f): try AudioConvert.convert(src, to: dst, format: f, bitrate: o.bitrate, control: control); return [dst]
        case .image(let f): return try await built { try ImageWork.convert(src, to: $0, format: f, quality: o.quality, maxSide: o.maxSide, keepInfo: o.keepInfo) }
        case .video(let f): return try await built { try await VideoWork.convert(src, to: $0, format: f, control: control) }
        case .pdfPages(let f): return try pages(src, f, dir, base, o, control)
        case .pdfText:
            let d = try open(src); control.total = Int64(d.pageCount); var s = ""
            for i in 0..<d.pageCount { s += (d.page(at: i)?.string ?? "") + "\n\n"; try control.advance(1) }
            guard s.contains(where: { !$0.isWhitespace }) else { throw TandemError("“\(src.lastPathComponent)” has no text in it, only pictures.") }
            return try save(Data(s.utf8))
        case .json: return try save(e == "plist" ? DataConvert.plistToJSON(Data(contentsOf: src)) : DataConvert.csvToJSON(Data(contentsOf: src)))
        case .csv: return try save(DataConvert.jsonToCSV(Data(contentsOf: src)))
        case .plist: return try save(DataConvert.jsonToPlist(Data(contentsOf: src)))
        case .html:
            if e == "rtf" { let a = try rich(src); return try save(a.data(from: NSRange(location: 0, length: a.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.html])) }
            return try save(Data(DataConvert.markdownToHTML(DataConvert.text(Data(contentsOf: src)), title: base).utf8))
        case .text:
            if e == "rtf" { return try save(Data(rich(src).string.utf8)) }
            return try save(Data(await PagePrinter.text(src).utf8))
        case .pdf:
            if Item.kind(src.lastPathComponent, folder: false) == .image { return try save(PDFImages.make([src])) }
            return try save(await PagePrinter.pdf(src))
        }
    }
    static func open(_ u: URL) throws -> PDFDocument {
        guard let d = PDFDocument(url: u) else { throw TandemError("“\(u.lastPathComponent)” can't be read.") }
        if d.isLocked { throw TandemError("“\(u.lastPathComponent)” is protected. Open it and save it without its password first.") }
        return d
    }
    private static func rich(_ u: URL) throws -> NSAttributedString { try NSAttributedString(url: u, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil) }
    private static func pages(_ src: URL, _ f: ImageWork.Format, _ dir: URL, _ base: String, _ o: ConvertOptions, _ c: JobControl) throws -> [URL] {
        let d = try open(src); c.total = Int64(d.pageCount)
        let folder = d.pageCount > 1 ? FileNames.free(dir.appendingPathComponent(base + " pages")) : dir
        if d.pageCount > 1 { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var out: [URL] = []
        for i in 0..<d.pageCount {
            try autoreleasepool {
                guard let p = d.page(at: i) else { return }
                let b = p.bounds(for: .cropBox), side = p.rotation % 180 != 0, z = min(o.dpi / 72, 12000 / max(b.width, b.height))
                let size = CGSize(width: (side ? b.height : b.width) * z, height: (side ? b.width : b.height) * z)
                let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = true
                let img = UIGraphicsImageRenderer(size: size, format: fmt).image { x in
                    UIColor.white.setFill(); x.fill(CGRect(origin: .zero, size: size))
                    x.cgContext.translateBy(x: 0, y: size.height); x.cgContext.scaleBy(x: z, y: -z); p.draw(with: .cropBox, to: x.cgContext)
                }
                let u = FileNames.free(folder.appendingPathComponent(d.pageCount > 1 ? "\(base) \(String(format: "%0\(String(d.pageCount).count)d", i + 1)).\(f.ext)" : "\(base).\(f.ext)"))
                guard let cg = img.cgImage, let w = CGImageDestinationCreateWithURL(u as CFURL, f.type.identifier as CFString, 1, nil) else { throw TandemError("This device can't write \(f.rawValue).") }
                CGImageDestinationAddImage(w, cg, [kCGImageDestinationLossyCompressionQuality: o.quality, kCGImagePropertyDPIWidth: o.dpi, kCGImagePropertyDPIHeight: o.dpi] as CFDictionary)
                guard CGImageDestinationFinalize(w) else { throw TandemError("Page \(i + 1) couldn't be saved.") }
                out.append(u)
            }
            try c.advance(1)
        }
        return d.pageCount > 1 ? [folder] : out
    }
}

/// Pictures as PDF pages. JPEGs go in as they are, without being compressed again.
enum PDFImages {
    static func make(_ urls: [URL]) throws -> Data {
        let out = NSMutableData()
        guard let consumer = CGDataConsumer(data: out), let c = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw TandemError("The PDF couldn't be created.") }
        for u in urls {
            try autoreleasepool {
                let s = try ImageWork.source(u)
                for i in 0..<(["gif", "heic", "heif", "webp"].contains(u.pathExtension.lowercased()) ? 1 : CGImageSourceGetCount(s)) {
                    guard let img = CGImageSourceCreateImageAtIndex(s, i, nil) else { throw TandemError("“\(u.lastPathComponent)” is damaged.") }
                    let o = (CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? Int ?? 1
                    let side = o >= 5, w = CGFloat(side ? img.height : img.width), h = CGFloat(side ? img.width : img.height)
                    let z = min(1, 842 / max(w, h) * 1.0), size = CGSize(width: w * z, height: h * z)
                    var box = CGRect(origin: .zero, size: size)
                    c.beginPage(mediaBox: &box)
                    let iw = CGFloat(img.width) * z, ih = CGFloat(img.height) * z
                    // The stored turn of the photo, as a transform of the page.
                    switch o {
                    case 2: c.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: iw, ty: 0))
                    case 3: c.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: iw, ty: ih))
                    case 4: c.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: ih))
                    case 5: c.concatenate(CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: ih, ty: iw))
                    case 6: c.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: iw))
                    case 7: c.concatenate(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
                    case 8: c.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: ih, ty: 0))
                    default: break
                    }
                    c.draw(img, in: CGRect(x: 0, y: 0, width: iw, height: ih)); c.endPage()
                }
            }
        }
        c.closePDF()
        return out as Data
    }
}

/// Lays documents out like a printer would, using the system's own viewer for them.
@MainActor final class PagePrinter: NSObject, WKNavigationDelegate {
    private var done: CheckedContinuation<Void, Error>?
    private let web: WKWebView = {
        let c = WKWebViewConfiguration(); c.defaultWebpagePreferences.allowsContentJavaScript = false; c.websiteDataStore = .nonPersistent()
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 595, height: 842), configuration: c)
    }()
    private func load(_ u: URL) async throws {
        web.navigationDelegate = self
        // Documents are untrusted, and converting one shouldn't tell anybody: no pictures or styles from the internet.
        guard let store = WKContentRuleListStore.default(), let block = try await store.compileContentRuleList(forIdentifier: "offline", encodedContentRuleList: #"[{"trigger":{"url-filter":"^(https?|wss?|ftp):"},"action":{"type":"block"}}]"#) else { throw TandemError("The converter couldn't start.") }
        web.configuration.userContentController.add(block)
        let e = u.pathExtension.lowercased(), kind = Item.kind(u.lastPathComponent, folder: false)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            done = k
            do {
                if e == "md" || e == "markdown" { web.loadHTMLString(DataConvert.markdownToHTML(try DataConvert.text(Data(contentsOf: u)), title: ""), baseURL: nil) }
                else if kind == .text, e != "html", e != "htm" {
                    let t = try DataConvert.text(Data(contentsOf: u)).replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                    web.loadHTMLString("<meta charset=utf-8><pre style='font:11px ui-monospace,monospace;white-space:pre-wrap;overflow-wrap:anywhere'>\(t)</pre>", baseURL: nil)
                } else { web.loadFileURL(u, allowingReadAccessTo: u) }
            } catch { done = nil; k.resume(throwing: error) }
            Task { try? await Task.sleep(for: .seconds(60)); self.finish(TandemError("“\(u.lastPathComponent)” took too long to open.")) }
        }
        try await Task.sleep(for: .milliseconds(400))   // pictures and fonts settle
    }
    private func finish(_ e: Error?) { let k = done; done = nil; if let e { k?.resume(throwing: e) } else { k?.resume() } }
    nonisolated func webView(_ w: WKWebView, didFinish n: WKNavigation!) { Task { @MainActor in finish(nil) } }
    nonisolated func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { Task { @MainActor in finish(e) } }
    nonisolated func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { Task { @MainActor in finish(e) } }
    nonisolated func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        MainActor.assumeIsolated { let s = a.request.url?.scheme ?? ""; decisionHandler(["file", "about", "data", "x-apple-ql-id", "x-apple-ql-id2", "blob"].contains(s) ? .allow : .cancel) }
    }

    static func pdf(_ u: URL) async throws -> Data {
        let p = PagePrinter(); try await p.load(u)
        let r = UIPrintPageRenderer(); r.addPrintFormatter(p.web.viewPrintFormatter(), startingAtPageAt: 0)
        let us = Locale.current.measurementSystem == .us, paper = CGRect(x: 0, y: 0, width: us ? 612 : 595.2, height: us ? 792 : 841.8)
        r.setValue(paper, forKey: "paperRect"); r.setValue(paper.insetBy(dx: 40, dy: 44), forKey: "printableRect")
        let d = NSMutableData(); UIGraphicsBeginPDFContextToData(d, paper, nil)
        let n = r.numberOfPages
        r.prepare(forDrawingPages: NSRange(location: 0, length: n))
        for i in 0..<n { UIGraphicsBeginPDFPage(); r.drawPage(at: i, in: UIGraphicsGetPDFContextBounds()) }
        UIGraphicsEndPDFContext()
        guard n > 0 else { throw TandemError("“\(u.lastPathComponent)” is empty.") }
        return d as Data
    }
    static func text(_ u: URL) async throws -> String {
        let p = PagePrinter(); try await p.load(u)
        return try await p.web.evaluateJavaScript("document.body ? document.body.innerText : ''") as? String ?? ""
    }
}

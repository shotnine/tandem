import AVFoundation
import ImageIO
import TandemCore
import UniformTypeIdentifiers

/// Pictures: conversion, and changing what they say about themselves without touching the picture.
enum ImageWork {
    enum Format: String, CaseIterable, Identifiable {
        case jpeg = "JPEG", png = "PNG", heic = "HEIC", tiff = "TIFF"
        var id: String { rawValue }
        var type: UTType { switch self { case .jpeg: .jpeg; case .png: .png; case .heic: .heic; case .tiff: .tiff } }
        var ext: String { switch self { case .jpeg: "jpg"; case .png: "png"; case .heic: "heic"; case .tiff: "tiff" } }
        var isLossy: Bool { self == .jpeg || self == .heic }
    }
    static func source(_ u: URL) throws -> CGImageSource {
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil), CGImageSourceGetCount(s) > 0 else { throw TandemError("“\(u.lastPathComponent)” isn't a picture that this device can read.") }
        return s
    }
    /// `maxSide` 0 keeps the size.
    static func convert(_ src: URL, to dst: URL, format: Format, quality: Double, maxSide: Int, keepInfo: Bool) throws {
        let s = try source(src)
        let type = format.type.identifier as CFString
        guard let d = CGImageDestinationCreateWithURL(dst as CFURL, type, 1, nil) else { throw TandemError("This device can't write \(format.rawValue).") }
        let i = CGImageSourceGetPrimaryImageIndex(s)
        var props = keepInfo ? CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any] ?? [:] : [:]
        if !keepInfo, let o = (CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] { props[kCGImagePropertyOrientation] = o }
        props[kCGImageDestinationLossyCompressionQuality] = quality
        if maxSide > 0 {
            guard let t = CGImageSourceCreateThumbnailAtIndex(s, i, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxSide] as CFDictionary) else { throw TandemError("“\(src.lastPathComponent)” is damaged.") }
            props[kCGImagePropertyOrientation] = 1   // already turned upright
            for k in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight] { props[k] = nil }
            if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { tiff[kCGImagePropertyTIFFOrientation] = 1; props[kCGImagePropertyTIFFDictionary] = tiff }
            CGImageDestinationAddImage(d, t, props as CFDictionary)
        } else {
            guard let img = CGImageSourceCreateImageAtIndex(s, i, nil) else { throw TandemError("“\(src.lastPathComponent)” is damaged.") }
            CGImageDestinationAddImage(d, img, props as CFDictionary)
        }
        guard CGImageDestinationFinalize(d) else { throw TandemError("“\(src.lastPathComponent)” couldn't be converted.") }
    }

    struct Info: Equatable {
        var date: Date?, latitude: Double?, longitude: Double?
        var title = "", caption = "", artist = "", copyright = "", make = "", model = "", keywords = ""
        var size = "", exposure = ""   // shown only
        var isClean: Bool { date == nil && latitude == nil && longitude == nil && [title, caption, artist, copyright, make, model, keywords, exposure].allSatisfy(\.isEmpty) }
    }
    private static let stamp: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy:MM:dd HH:mm:ss"; return f }()

    static func info(_ u: URL) throws -> Info {
        let s = try source(u), p = CGImageSourceCopyPropertiesAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil) as? [CFString: Any] ?? [:]
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:], tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = p[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:], iptc = p[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        func t(_ d: [CFString: Any], _ k: CFString) -> String { d[k] as? String ?? (d[k] as? [String])?.joined(separator: ", ") ?? "" }
        var i = Info()
        i.date = (exif[kCGImagePropertyExifDateTimeOriginal] as? String ?? tiff[kCGImagePropertyTIFFDateTime] as? String).flatMap(stamp.date)
        if let a = gps[kCGImagePropertyGPSLatitude] as? Double, let b = gps[kCGImagePropertyGPSLongitude] as? Double {
            i.latitude = t(gps, kCGImagePropertyGPSLatitudeRef) == "S" ? -a : a; i.longitude = t(gps, kCGImagePropertyGPSLongitudeRef) == "W" ? -b : b
        }
        let png = p[kCGImagePropertyPNGDictionary] as? [CFString: Any] ?? [:]
        // PNG and some others keep these only as XMP.
        let xmp = CGImageSourceCopyMetadataAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil)
        func x(_ path: String) -> String {
            guard let xmp, let tag = CGImageMetadataCopyTagWithPath(xmp, nil, path as CFString), let v = CGImageMetadataTagCopyValue(tag) else { return "" }
            func text(_ v: Any) -> String? { if let s = v as? String { return s }; if CFGetTypeID(v as CFTypeRef) == CGImageMetadataTagGetTypeID() { return CGImageMetadataTagCopyValue(v as! CGImageMetadataTag) as? String }; return nil }
            if let a = v as? [Any] { return a.compactMap(text).joined(separator: ", ") }
            if let d = v as? [String: Any] { return (d["x-default"] ?? d.values.first).flatMap(text) ?? "" }
            return text(v) ?? ""
        }
        i.title = t(iptc, kCGImagePropertyIPTCObjectName); i.caption = t(iptc, kCGImagePropertyIPTCCaptionAbstract)
        if i.caption.isEmpty { i.caption = t(tiff, kCGImagePropertyTIFFImageDescription) }
        i.artist = t(tiff, kCGImagePropertyTIFFArtist); if i.artist.isEmpty { i.artist = t(iptc, kCGImagePropertyIPTCByline) }
        i.copyright = t(tiff, kCGImagePropertyTIFFCopyright); if i.copyright.isEmpty { i.copyright = t(iptc, kCGImagePropertyIPTCCopyrightNotice) }
        i.make = t(tiff, kCGImagePropertyTIFFMake); i.model = t(tiff, kCGImagePropertyTIFFModel); i.keywords = t(iptc, kCGImagePropertyIPTCKeywords)
        // PNG's own text fields can't hold all letters; its XMP can.
        if CGImageSourceGetType(s) as String? == UTType.png.identifier { let c = x("dc:description"); if !c.isEmpty { i.caption = c } }
        if i.title.isEmpty { i.title = x("dc:title") }; if i.title.isEmpty { i.title = t(png, kCGImagePropertyPNGTitle) }; if i.caption.isEmpty { i.caption = x("dc:description") }; if i.artist.isEmpty { i.artist = x("dc:creator") }; if i.artist.isEmpty { i.artist = t(png, kCGImagePropertyPNGAuthor) }
        if i.copyright.isEmpty { i.copyright = x("dc:rights") }; if i.keywords.isEmpty { i.keywords = x("dc:subject") }
        if let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int { i.size = "\(w) × \(h)" }
        var e: [String] = []
        if let x = exif[kCGImagePropertyExifExposureTime] as? Double, x > 0 { e.append(x < 1 ? "1/\(Int((1 / x).rounded())) s" : "\(x) s") }
        if let x = exif[kCGImagePropertyExifFNumber] as? Double { e.append("f/\(x.formatted())") }
        if let x = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first { e.append("ISO \(x)") }
        if let x = exif[kCGImagePropertyExifFocalLength] as? Double { e.append("\(x.formatted(.number.precision(.fractionLength(0...1)))) mm") }
        i.exposure = e.joined(separator: " · ")
        return i
    }

    /// Changes the given details. The compressed picture data is copied, not encoded again.
    static func write(_ new: Info, to u: URL, removeAll: Bool = false) throws {
        let s = try source(u), old = try info(u)
        let i = CGImageSourceGetPrimaryImageIndex(s)
        guard let type = CGImageSourceGetType(s) else { throw TandemError("This picture format can't be changed.") }
        let have = CGImageSourceCopyMetadataAtIndex(s, i, nil)
        let m = removeAll ? CGImageMetadataCreateMutable() : have.flatMap(CGImageMetadataCreateMutableCopy) ?? CGImageMetadataCreateMutable()
        func set(_ dict: CFString, _ key: CFString, _ v: CFTypeRef) { CGImageMetadataSetValueMatchingImageProperty(m, dict, key, v) }
        func drop(_ prefix: String) {
            var paths: [String] = []
            CGImageMetadataEnumerateTagsUsingBlock(m, nil, nil) { path, _ in if (path as String).hasPrefix(prefix) { paths.append(path as String) }; return true }
            for x in paths { CGImageMetadataRemoveTagWithPath(m, nil, x as CFString) }
        }
        if removeAll {
            // An empty list would leave some formats as they were.
            CGImageMetadataSetValueWithPath(m, nil, "xmp:CreatorTool" as CFString, "Tandem" as CFString)
            // The turn of the picture isn't private and must survive.
            if let h = have, let t = CGImageMetadataCopyTagMatchingImageProperty(h, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation) { CGImageMetadataSetTagWithPath(m, nil, "tiff:Orientation" as CFString, t) }
        } else {
            if new.date != old.date {
                for p in ["exif:DateTimeOriginal", "exif:DateTimeDigitized", "xmp:CreateDate", "xmp:ModifyDate", "photoshop:DateCreated", "exifEX:OffsetTime", "exif:OffsetTime", "exif:SubsecTime"] { drop(p) }
                if let d = new.date { let t = stamp.string(from: d) as CFString; set(kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeOriginal, t); set(kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeDigitized, t); set(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFDateTime, t) }
            }
            if new.latitude != old.latitude || new.longitude != old.longitude {
                drop("exif:GPS")
                if let a = new.latitude, let b = new.longitude {
                    guard abs(a) <= 90, abs(b) <= 180 else { throw TandemError("That location isn't on Earth: latitude goes to 90, longitude to 180.") }
                    set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLatitude, abs(a) as CFNumber); set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLatitudeRef, (a < 0 ? "S" : "N") as CFString)
                    set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLongitude, abs(b) as CFNumber); set(kCGImagePropertyGPSDictionary, kCGImagePropertyGPSLongitudeRef, (b < 0 ? "W" : "E") as CFString)
                }
            }
            func text(_ a: String, _ b: String, _ path: String, _ targets: [(CFString, CFString)]) {
                guard a != b else { return }
                drop(path); if !a.isEmpty { for t in targets { set(t.0, t.1, a as CFString) } }
            }
            text(new.title, old.title, "dc:title", [(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCObjectName)])
            text(new.caption, old.caption, "dc:description", [(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription), (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract)])
            text(new.artist, old.artist, "dc:creator", [(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist)])
            text(new.copyright, old.copyright, "dc:rights", [(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFCopyright)])
            text(new.make, old.make, "tiff:Make", [(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFMake)])
            text(new.model, old.model, "tiff:Model", [(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFModel)])
            if new.keywords != old.keywords {
                drop("dc:subject")
                let k = new.keywords.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !k.isEmpty { set(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCKeywords, k as CFArray) }
            }
        }
        try Archives.building(u, replacing: true) { tmp in
            guard let d = CGImageDestinationCreateWithURL(tmp as CFURL, type, CGImageSourceGetCount(s), nil) else { throw TandemError("Details can't be changed in this picture format. Convert it to JPEG or HEIC first.") }
            var e: Unmanaged<CFError>?
            guard CGImageDestinationCopyImageSource(d, s, [kCGImageDestinationMetadata: m, kCGImageDestinationMergeMetadata: false] as CFDictionary, &e) else {
                e?.release(); throw TandemError("Details can't be changed in this picture format. Convert it to JPEG or HEIC first.")
            }
            // ImageIO loses some text details of a PNG, and brings removed ones back from its EXIF block.
            if type as String == UTType.png.identifier, !removeAll, let x = CGImageMetadataCreateXMPData(m, nil) as Data? {
                let gone = Set([(0x010e, new.caption), (0x010f, new.make), (0x0110, new.model), (0x013b, new.artist), (0x8298, new.copyright)].filter(\.1.isEmpty).map(\.0))
                if let f = PNGText.setXMP(x, in: try Data(contentsOf: tmp), dropping: gone) { try f.write(to: tmp) }
            }
            // Formats differ in what they keep, so the result is read back.
            let got = try info(tmp)
            if removeAll {
                if !got.isClean {
                    // HEIC can hold on to details this way: encode the picture anew, without them.
                    let format: Format = type as String == UTType.heic.identifier ? .heic : type as String == UTType.png.identifier ? .png : type as String == UTType.tiff.identifier ? .tiff : .jpeg
                    try FileManager.default.removeItem(at: tmp)
                    try convert(u, to: tmp, format: format, quality: 0.95, maxSide: 0, keepInfo: false)
                    guard try info(tmp).isClean else { throw TandemError("Some details of “\(u.lastPathComponent)” couldn't be removed. Nothing was changed.") }
                }
                return
            }
            var lost: [String] = []
            func near(_ a: Double?, _ b: Double?) -> Bool { a == nil && b == nil || abs((a ?? 999) - (b ?? 999)) < 0.0001 }
            if (new.latitude != old.latitude || new.longitude != old.longitude) && !(near(got.latitude, new.latitude) && near(got.longitude, new.longitude)) { lost.append("location") }
            if new.date != old.date, abs((got.date?.timeIntervalSince1970 ?? 0) - (new.date?.timeIntervalSince1970 ?? 0)) >= 1 { lost.append("date") }
            for (n, a, b, c) in [("title", new.title, old.title, got.title), ("caption", new.caption, old.caption, got.caption), ("artist", new.artist, old.artist, got.artist), ("copyright", new.copyright, old.copyright, got.copyright), ("make", new.make, old.make, got.make), ("model", new.model, old.model, got.model)] where a != b && c != a { lost.append(n) }
            if new.keywords != old.keywords, got.keywords.filter({ $0 != " " }) != new.keywords.filter({ $0 != " " }) { lost.append("keywords") }
            if !lost.isEmpty { throw TandemError("This picture format can't store the \(lost.formatted(.list(type: .and))). Nothing was changed.") }
        }
    }
}

/// Videos: repackaging, sound extraction and titles.
enum VideoWork {
    enum Format: String, CaseIterable, Identifiable {
        case mp4 = "MP4", mov = "MOV", smaller = "MP4, 720p", hevc = "MP4, HEVC", sound = "Sound only (M4A)"
        var id: String { rawValue }
        var ext: String { switch self { case .mov: "mov"; case .sound: "m4a"; default: "mp4" } }
        var note: String {
            switch self {
            case .mp4, .mov: "Repackaged without quality loss when the video allows it."
            case .smaller: "Encoded again at up to 1280 × 720."
            case .hevc: "Encoded again with HEVC, for smaller files."
            case .sound: "The sound track, copied without quality loss when it is AAC."
            }
        }
    }
    static let keys: [(id: AVMetadataIdentifier, name: String)] = [(.commonIdentifierTitle, "Title"), (.commonIdentifierArtist, "Artist"), (.commonIdentifierDescription, "Description"), (.commonIdentifierCreationDate, "Creation date"), (.commonIdentifierLocation, "Location")]

    static func info(_ u: URL) async throws -> [String: String] {
        var out: [String: String] = [:]
        for i in try await AVURLAsset(url: u).load(.metadata) {
            guard let k = keys.first(where: { $0.id.rawValue == i.commonKey.map { "common/" + $0.rawValue } }), out[k.name] == nil, let v = try? await i.load(.stringValue) else { continue }
            out[k.name] = v
        }
        return out
    }
    private static func session(_ a: AVAsset, _ presets: [String], _ type: AVFileType) async -> AVAssetExportSession? {
        for p in presets where await AVAssetExportSession.compatibility(ofExportPreset: p, with: a, outputFileType: type) { if let s = AVAssetExportSession(asset: a, presetName: p) { return s } }
        return nil
    }
    private static func export(_ s: AVAssetExportSession, _ dst: URL, _ type: AVFileType, _ control: JobControl) async throws {
        s.outputURL = dst; s.outputFileType = type
        let watch = Task { while !Task.isCancelled { control.setFraction(Double(s.progress)); if control.isCancelled { s.cancelExport() }; try? await Task.sleep(for: .milliseconds(200)) } }
        await s.export(); watch.cancel()
        if control.isCancelled { try? FileManager.default.removeItem(at: dst); throw CancellationError() }
        if s.status != .completed { try? FileManager.default.removeItem(at: dst); throw TandemError("The video couldn't be written: \(s.error?.localizedDescription ?? "unknown problem").") }
    }
    static func convert(_ src: URL, to dst: URL, format: Format, control: JobControl) async throws {
        let a = AVURLAsset(url: src), type: AVFileType = format == .mov ? .mov : format == .sound ? .m4a : .mp4
        let presets: [String]
        switch format {
        case .mp4, .mov: presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
        case .smaller: presets = [AVAssetExportPreset1280x720]
        case .hevc: presets = [AVAssetExportPresetHEVCHighestQuality]
        case .sound: presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetAppleM4A]
        }
        if format == .sound {
            guard let t = try await a.loadTracks(withMediaType: .audio).first else { throw TandemError("“\(src.lastPathComponent)” has no sound.") }
            let c = AVMutableComposition(), range = try await t.load(.timeRange)
            guard let ct = c.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw TandemError("The sound couldn't be read.") }
            try ct.insertTimeRange(range, of: t, at: .zero)
            guard let s = await session(c, presets, type) else { throw TandemError("This sound can't be saved as M4A.") }
            try await export(s, dst, type, control)
            withExtendedLifetime(a) {}
            return
        }
        guard let s = await session(a, presets, type) else { throw TandemError("“\(src.lastPathComponent)” can't be converted to \(format.rawValue) on this device.") }
        s.shouldOptimizeForNetworkUse = true
        try await export(s, dst, type, control)
    }
    /// Saves new titles; picture and sound are copied as they are. Empty values are removed.
    static func write(_ values: [String: String], removeAll: Bool = false, to u: URL, control: JobControl) async throws {
        let a = AVURLAsset(url: u), type: AVFileType = u.pathExtension.lowercased() == "mov" ? .mov : u.pathExtension.lowercased() == "m4v" ? .m4v : .mp4
        guard let s = await session(a, [AVAssetExportPresetPassthrough], type) else { throw TandemError("Details can't be changed in this kind of video. Convert it to MP4 first.") }
        let old = try await a.load(.metadata)
        let inMP4: [String: AVMetadataIdentifier] = ["Title": .iTunesMetadataSongName, "Artist": .iTunesMetadataArtist, "Description": .iTunesMetadataDescription, "Creation date": .iTunesMetadataReleaseDate]
        let named = Set(keys.map(\.id.rawValue))
        var items: [AVMetadataItem] = removeAll ? [] : old.filter { i in !(i.commonKey.map { named.contains("common/" + $0.rawValue) } ?? false) }
        if !removeAll {
            for (id, name) in keys { if let v = values[name], !v.isEmpty { let m = AVMutableMetadataItem(); m.identifier = type == .mov ? id : inMP4[name] ?? id; m.value = v as NSString; m.extendedLanguageTag = "und"; items.append(m) } }
        } else { s.metadataItemFilter = .forSharing() }
        // Without this an empty list would mean "keep everything".
        if items.isEmpty { let m = AVMutableMetadataItem(); m.identifier = .commonIdentifierSoftware; m.value = "Tandem" as NSString; items = [m] }
        s.metadata = items
        let tmp = u.deletingLastPathComponent().appendingPathComponent(".tandem-\(UUID().uuidString).\(u.pathExtension)")
        try await export(s, tmp, type, control)
        if type != .mov, !removeAll {   // AVFoundation leaves the artist out of MP4
            var t = AudioTags.read(tmp); t[.artist] = values["Artist"] ?? ""; try t.write(to: tmp)
        }
        // What the container couldn't take is reported instead of lost quietly.
        let got = try await info(tmp), before = try await info(u)
        let lost = keys.map(\.name).filter { k in removeAll ? got[k] != nil : (values[k] ?? "") != (got[k] ?? "") && (values[k] ?? "") != (before[k] ?? "") }
        if !lost.isEmpty {
            try? FileManager.default.removeItem(at: tmp)
            throw TandemError(removeAll ? "Some details of “\(u.lastPathComponent)” couldn't be removed. Nothing was changed." : "This kind of video can't store: \(lost.joined(separator: ", ")). Converting it to MOV may help. Nothing was changed.")
        }
        _ = try FileManager.default.replaceItemAt(u, withItemAt: tmp)
    }
}

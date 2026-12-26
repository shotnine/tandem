import AudioToolbox
import Foundation
import TandemCore

/// Music conversion. "Lossless" is checked: afterwards both files are decoded and every sample compared.
public enum AudioFormat: String, CaseIterable, Identifiable, Sendable {
    case flac, alac, wav, aiff, caf, aac
    public var id: String { rawValue }
    public var title: String { switch self { case .flac: "FLAC"; case .alac: "Apple Lossless (M4A)"; case .wav: "WAV"; case .aiff: "AIFF"; case .caf: "CAF"; case .aac: "AAC (M4A)" } }
    public var fileExtension: String { switch self { case .flac: "flac"; case .alac, .aac: "m4a"; case .wav: "wav"; case .aiff: "aiff"; case .caf: "caf" } }
    public var isLossless: Bool { self != .aac }
}

public struct AudioDetails: Sendable {
    public var codec: String, sampleRate: Double, channels: Int, bits: Int, isFloat: Bool, isLossy: Bool, frames: Int64
    public var duration: Double { sampleRate > 0 ? Double(frames) / sampleRate : 0 }
    public var text: String {
        let k = (sampleRate / 1000).formatted(.number.precision(.fractionLength(0...1)))
        return "\(codec) · \(k) kHz" + (isLossy ? "" : " · \(bits)-bit\(isFloat ? " float" : "")") + (channels == 1 ? " · mono" : channels == 2 ? " · stereo" : " · \(channels) channels")
    }
}

public enum AudioConvert {
    static func check(_ s: OSStatus, _ what: String) throws { if s != noErr { throw TandemError("\(what) (error \(s)).") } }

    final class Reader {
        var file: ExtAudioFileRef!, format = AudioStreamBasicDescription()
        init(_ url: URL) throws {
            guard ExtAudioFileOpenURL(url as CFURL, &file) == noErr, file != nil else { throw TandemError("“\(url.lastPathComponent)” isn't a music file that this device can read.") }
            var n = UInt32(MemoryLayout.size(ofValue: format))
            try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &n, &format), "The sound format couldn't be read")
        }
        deinit { if let file { ExtAudioFileDispose(file) } }
        var details: AudioDetails {
            var frames: Int64 = 0, n = UInt32(8)
            ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &n, &frames)
            let f = format, pcm = f.mFormatID == kAudioFormatLinearPCM
            var bits = Int(f.mBitsPerChannel)
            if !pcm {
                var af: AudioFileID?; n = UInt32(MemoryLayout<AudioFileID?>.size)
                var depth: Int32 = 0
                if ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioFile, &n, &af) == noErr, let af { n = 4; AudioFileGetProperty(af, kAudioFilePropertySourceBitDepth, &n, &depth) }
                bits = depth > 0 ? Int(depth) : [1: 16, 2: 20, 3: 24, 4: 32][f.mFormatFlags] ?? 0
            }
            let names: [UInt32: String] = [kAudioFormatLinearPCM: "PCM", kAudioFormatFLAC: "FLAC", kAudioFormatAppleLossless: "Apple Lossless", kAudioFormatMPEG4AAC: "AAC", kAudioFormatMPEGLayer3: "MP3", kAudioFormatMPEG4AAC_HE: "HE-AAC", kAudioFormatOpus: "Opus"]
            let lossless = pcm || f.mFormatID == kAudioFormatFLAC || f.mFormatID == kAudioFormatAppleLossless
            return AudioDetails(codec: names[f.mFormatID] ?? "Compressed", sampleRate: f.mSampleRate, channels: Int(f.mChannelsPerFrame), bits: bits,
                                isFloat: pcm && f.mFormatFlags & kAudioFormatFlagIsFloat != 0, isLossy: !lossless, frames: frames)
        }
        func use(_ client: AudioStreamBasicDescription) throws {
            var c = client
            try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout.size(ofValue: c)), &c), "The sound couldn't be decoded")
        }
        /// The speaker each channel belongs to, when the file says so.
        var speakers: [AudioChannelLabel]? {
            var size: UInt32 = 0
            guard ExtAudioFileGetPropertyInfo(file, kExtAudioFileProperty_FileChannelLayout, &size, nil) == noErr, size >= 12 else { return nil }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8); defer { raw.deallocate() }
            guard ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileChannelLayout, &size, raw) == noErr else { return nil }
            return Speakers.labels(raw, Int(size))
        }
        /// Applied to everything read: puts channels in another order, turns float into 24-bit whole numbers.
        var order: [Int]?, quantize = false

        func read(_ b: UnsafeMutableRawBufferPointer, _ frameBytes: Int) throws -> Int {
            let n = try fill(b, frameBytes)
            if quantize {
                let f = b.bindMemory(to: Float32.self), i = UnsafeMutableRawPointer(b.baseAddress!)
                for k in 0..<(n * frameBytes / 4) {
                    let v = max(-8_388_608, min(8_388_607, (f[k].isFinite ? f[k] : 0) * 8_388_608)).rounded()
                    i.storeBytes(of: Int32(v) << 8, toByteOffset: k * 4, as: Int32.self)
                }
            }
            if let order {
                let w = frameBytes / order.count; var tmp = [UInt8](repeating: 0, count: frameBytes)
                for f in 0..<n {
                    let p = b.baseAddress! + f * frameBytes
                    for (to, from) in order.enumerated() { for k in 0..<w { tmp[to * w + k] = p.load(fromByteOffset: from * w + k, as: UInt8.self) } }
                    tmp.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: frameBytes) }
                }
            }
            return n
        }
        /// Fills the buffer unless the end is reached; returns frames.
        private func fill(_ b: UnsafeMutableRawBufferPointer, _ frameBytes: Int) throws -> Int {
            var got = 0
            let want = b.count / frameBytes
            while got < want {
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: format.mChannelsPerFrame, mDataByteSize: UInt32((want - got) * frameBytes), mData: b.baseAddress! + got * frameBytes))
                var n = UInt32(want - got)
                try check(ExtAudioFileRead(file, &n, &list), "The sound data is damaged")
                if n == 0 { break }
                got += Int(n)
            }
            return got
        }
    }

    /// Which speaker belongs to which channel. Formats store surround sound in different orders.
    enum Speakers {
        static func labels(_ raw: UnsafeRawPointer, _ size: Int) -> [AudioChannelLabel]? {
            let l = raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee
            if l.mNumberChannelDescriptions > 0 { return list(raw, size) }
            if l.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap { return expand(kAudioFormatProperty_ChannelLayoutForBitmap, l.mChannelBitmap.rawValue) }
            return l.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions ? nil : of(l.mChannelLayoutTag)
        }
        private static func list(_ raw: UnsafeRawPointer, _ size: Int) -> [AudioChannelLabel]? {
            let n = Int(raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee.mNumberChannelDescriptions), step = MemoryLayout<AudioChannelDescription>.stride
            guard n > 0, 12 + n * step <= size else { return nil }
            return (0..<n).map { raw.loadUnaligned(fromByteOffset: 12 + $0 * step, as: AudioChannelLabel.self) }
        }
        static func of(_ tag: AudioChannelLayoutTag) -> [AudioChannelLabel]? { expand(kAudioFormatProperty_ChannelLayoutForTag, tag) }
        private static func expand(_ property: AudioFormatPropertyID, _ value: UInt32) -> [AudioChannelLabel]? {
            var v = value, size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(property, 4, &v, &size) == noErr, size >= 12 else { return nil }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8); defer { raw.deallocate() }
            guard AudioFormatGetProperty(property, 4, &v, &size, raw) == noErr else { return nil }
            return list(raw, Int(size))
        }
        static func tag(_ channels: Int, m4a: Bool) -> AudioChannelLayoutTag? {
            let t: [Int: AudioChannelLayoutTag] = m4a
                ? [3: kAudioChannelLayoutTag_MPEG_3_0_B, 4: kAudioChannelLayoutTag_MPEG_4_0_B, 5: kAudioChannelLayoutTag_MPEG_5_0_D, 6: kAudioChannelLayoutTag_MPEG_5_1_D, 7: kAudioChannelLayoutTag_AAC_6_1, 8: kAudioChannelLayoutTag_MPEG_7_1_B]
                : [3: kAudioChannelLayoutTag_MPEG_3_0_A, 4: kAudioChannelLayoutTag_Quadraphonic, 5: kAudioChannelLayoutTag_MPEG_5_0_A, 6: kAudioChannelLayoutTag_MPEG_5_1_A, 7: kAudioChannelLayoutTag_MPEG_6_1_A, 8: kAudioChannelLayoutTag_MPEG_7_1_C]
            return t[channels]
        }
        /// "Side" and "back" speakers are the same pair when there is only one.
        static func plain(_ l: [AudioChannelLabel]) -> [AudioChannelLabel] {
            for (a, b) in [(kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect), (kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight)] where l.contains(a) && !l.contains(kAudioChannelLabel_LeftSurround) {
                return l.map { $0 == a ? kAudioChannelLabel_LeftSurround : $0 == b ? kAudioChannelLabel_RightSurround : $0 }
            }
            return l
        }
    }

    /// Whole-number samples for whole-number sources, so nothing is rounded on the way.
    static func client(_ d: AudioDetails) -> AudioStreamBasicDescription {
        let float = d.isFloat || d.isLossy, bytes = float ? (d.bits == 64 ? 8 : 4) : d.bits <= 16 && d.bits > 0 ? 2 : 4
        let frame = UInt32(bytes * d.channels)
        return AudioStreamBasicDescription(mSampleRate: d.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                           mFormatFlags: kAudioFormatFlagIsPacked | (float ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger),
                                           mBytesPerPacket: frame, mFramesPerPacket: 1, mBytesPerFrame: frame, mChannelsPerFrame: UInt32(d.channels), mBitsPerChannel: UInt32(bytes * 8), mReserved: 0)
    }
    public static func details(_ url: URL) throws -> AudioDetails { try Reader(url).details }

    /// Why a lossless copy in this format isn't possible, or nil when it is.
    public static func obstacle(_ d: AudioDetails, to f: AudioFormat) -> String? {
        if d.isLossy { return nil }
        if d.isFloat, f == .flac || f == .alac { return "This recording has \(d.bits)-bit float samples, which \(f.title) can't hold exactly. WAV, AIFF or CAF can." }
        if f == .flac, d.bits > 24 { return "This recording has \(d.bits)-bit samples and FLAC holds up to 24. Apple Lossless, WAV or CAF can keep it exact." }
        if f == .flac || f == .alac, d.channels > 8 { return "\(f.title) holds up to 8 channels." }
        return nil
    }

    /// Converts and returns true when the copy was proven identical, sample for sample.
    /// `bitrate` only matters for AAC.
    @discardableResult
    public static func convert(_ src: URL, to dst: URL, format: AudioFormat, bitrate: Int = 256_000, control: JobControl = JobControl()) throws -> Bool {
        let r = try Reader(src), d = r.details
        if let o = obstacle(d, to: format) { throw TandemError(o) }
        guard d.frames > 0, d.channels > 0 else { throw TandemError("“\(src.lastPathComponent)” has no sound in it.") }
        control.total = d.frames * (format.isLossless ? 3 : 1)
        var c = client(d)
        try r.use(c)
        // Lossy sources become 24 bit for formats without float samples. Done here, because
        // the system's own rounding differs from run to run.
        let quantize = d.isLossy && (format == .flac || format == .alac)
        if quantize { r.quantize = true; var x = d; x.isLossy = false; x.bits = 24; c = client(x) }
        // Surround sound: every channel must stay with its speaker.
        var layoutTag: AudioChannelLayoutTag?
        if d.channels > 2 {
            let m4aIn = r.format.mFormatID == kAudioFormatAppleLossless || r.format.mFormatID == kAudioFormatMPEG4AAC, m4aOut = format == .alac || format == .aac
            guard let have = r.speakers ?? Speakers.tag(d.channels, m4a: m4aIn).flatMap(Speakers.of), let tag = Speakers.tag(d.channels, m4a: m4aOut), let want = Speakers.of(tag),
                  case let a = Speakers.plain(have), case let b = Speakers.plain(want), a.count == b.count, Set(a) == Set(b), Set(a).count == a.count else {
                throw TandemError("\(format.title) can't store this arrangement of \(d.channels) speakers.")
            }
            layoutTag = tag
            let order = b.map { a.firstIndex(of: $0)! }
            if order != Array(0..<d.channels) { r.order = order }
        }

        let depth = d.isLossy ? (format == .flac || format == .alac ? 24 : 32) : max(d.bits, 8)
        let float = d.isFloat || (d.isLossy && format != .flac && format != .alac)
        var out = AudioStreamBasicDescription(); out.mSampleRate = d.sampleRate; out.mChannelsPerFrame = UInt32(d.channels)
        let kind: AudioFileTypeID
        switch format {
        case .flac, .alac:
            out.mFormatID = format == .flac ? kAudioFormatFLAC : kAudioFormatAppleLossless
            out.mFormatFlags = depth <= 16 ? 1 : depth <= 20 ? 2 : depth <= 24 ? 3 : 4   // the source depth codes both encoders use
            kind = format == .flac ? kAudioFileFLACType : kAudioFileM4AType
        case .aac: out.mFormatID = kAudioFormatMPEG4AAC; out.mSampleRate = min(48000, d.sampleRate); kind = kAudioFileM4AType
        case .wav, .aiff, .caf:
            let big = format == .aiff, bytes = (depth + 7) / 8
            out.mFormatID = kAudioFormatLinearPCM
            out.mFormatFlags = kAudioFormatFlagIsPacked | (float ? kAudioFormatFlagIsFloat : format == .wav && bytes == 1 ? 0 : kAudioFormatFlagIsSignedInteger) | (big ? kAudioFormatFlagIsBigEndian : 0)
            out.mBitsPerChannel = UInt32(bytes * 8); out.mFramesPerPacket = 1; out.mBytesPerFrame = UInt32(bytes * d.channels); out.mBytesPerPacket = out.mBytesPerFrame
            kind = format == .wav ? (d.frames * Int64(out.mBytesPerFrame) > 0xfff0_0000 ? kAudioFileRF64Type : kAudioFileWAVEType) : format == .caf ? kAudioFileCAFType : float ? kAudioFileAIFCType : kAudioFileAIFFType
        }
        if out.mFormatID != kAudioFormatLinearPCM { var n = UInt32(MemoryLayout.size(ofValue: out)); try check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &n, &out), "This device can't write \(format.title)") }

        let part = dst.deletingLastPathComponent().appendingPathComponent(".tandem-\(UUID().uuidString).\(dst.pathExtension)")
        defer { try? FileManager.default.removeItem(at: part) }
        var layout = AudioChannelLayout(); if let layoutTag { layout.mChannelLayoutTag = layoutTag }
        var w: ExtAudioFileRef?
        try check(withUnsafePointer(to: &layout) { ExtAudioFileCreateWithURL(part as CFURL, kind, &out, layoutTag == nil ? nil : $0, AudioFileFlags.eraseFile.rawValue, &w) }, "The new file couldn't be created")
        guard let w else { throw TandemError("The new file couldn't be created.") }
        var open = true
        defer { if open { ExtAudioFileDispose(w) } }
        if format == .aac {   // 'appl', the software encoder: it works while other apps play
            var m: UInt32 = 0x6170_706C; ExtAudioFileSetProperty(w, kExtAudioFileProperty_CodecManufacturer, 4, &m)
        }
        try check(ExtAudioFileSetProperty(w, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout.size(ofValue: c)), &c), "This sound can't be stored as \(format.title)")
        if format == .aac {
            var conv: AudioConverterRef?, n = UInt32(MemoryLayout<AudioConverterRef?>.size)
            if ExtAudioFileGetProperty(w, kExtAudioFileProperty_AudioConverter, &n, &conv) == noErr, let conv {
                // Low sample rates allow only low bit rates: take the nearest one offered.
                let wish = Double(bitrate * max(1, d.channels) / 2); var size: UInt32 = 0, b = UInt32(wish)
                if AudioConverterGetPropertyInfo(conv, kAudioConverterApplicableEncodeBitRates, &size, nil) == noErr, size >= 16 {
                    var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.stride)
                    if AudioConverterGetProperty(conv, kAudioConverterApplicableEncodeBitRates, &size, &ranges) == noErr, let best = ranges.map({ min(max(wish, $0.mMinimum), $0.mMaximum) }).min(by: { abs($0 - wish) < abs($1 - wish) }), best > 0 { b = UInt32(best) }
                }
                if AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, 4, &b) == noErr { var none: CFArray?; ExtAudioFileSetProperty(w, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout<CFArray?>.size), &none) }
            }
        }
        let fb = Int(c.mBytesPerFrame), size = 32768 * fb
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16); defer { buf.deallocate() }
        while true {
            let n = try r.read(buf, fb)
            if n == 0 { break }
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: c.mChannelsPerFrame, mDataByteSize: UInt32(n * fb), mData: buf.baseAddress))
            try check(ExtAudioFileWrite(w, UInt32(n), &list), "The new file couldn't be written")
            try control.advance(n)
        }
        open = false
        try check(ExtAudioFileDispose(w), "The new file couldn't be finished")
        let same = format.isLossless ? try identical(src, part, c, r, control) : false
        if format.isLossless, !same { throw TandemError("The copy of “\(src.lastPathComponent)” wasn't identical, so it was thrown away.") }
        let tags = AudioTags.read(src)
        if !tags.isEmpty { _ = try? tags.write(to: part) }
        try FileManager.default.moveItem(at: part, to: dst)
        return same
    }

    /// Decodes both files the same way and compares every sample.
    static func identical(_ a: URL, _ b: URL, _ c: AudioStreamBasicDescription, _ how: Reader, _ control: JobControl) throws -> Bool {
        let x = try Reader(a), y = try Reader(b)
        x.order = how.order; x.quantize = how.quantize
        try x.use(how.quantize ? client(x.details) : c); try y.use(c)
        let fb = Int(c.mBytesPerFrame), size = 32768 * fb
        let p = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16), q = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16)
        defer { p.deallocate(); q.deallocate() }
        while true {
            let n = try x.read(p, fb), m = try y.read(q, fb)
            if n != m || memcmp(p.baseAddress!, q.baseAddress!, n * fb) != 0 { return false }
            if n == 0 { return true }
            try control.advance(2 * n)
        }
    }
}

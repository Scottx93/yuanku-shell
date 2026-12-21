import Foundation
import CryptoKit
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswresample
import AMSMB2
import Darwin

/// Independent FFmpeg audio pipeline (v2.0, ddPlayer-style
/// structure, own implementation): VLC renders picture + audible
/// sound only; this pipeline opens the same media a second time,
/// demuxes + decodes ONLY the audio stream, resamples to 16kHz
/// mono s16le and feeds the recognizer with each buffer's real
/// PTS. It seeks and cancels independently of VLC, so picture
/// buffering can never contaminate the subtitle timeline (the
/// v1.0.4-1.0.7 sout duplicate branch had no PTS and raced 4-5x
/// ahead of the picture after a seek).
///
/// I/O is a custom AVIOContext over a byte-range source, exactly
/// like dd's cache layer: HTTP(S) reads go through a bounded
/// on-disk chunk cache (dd-style cache management in Settings),
/// local files read directly, SMB reads by range over AMSMB2.
/// The 源库 media protocol is honoured by construction: media
/// URLs + login cookies come from the protocol session, Range
/// requests are single-segment (protocol 0.1 §6.3), and a server
/// that ignores Range (200 whole file) is never cached whole.
///
/// Decoding runs ahead of the picture clock by a bounded lead
/// (~12s) so recognition/translation finish before the speech is
/// heard; TapBox pacing + the future-subtitle hold still gate
/// release/display against the VLC clock. If FFmpeg cannot open
/// the media, the caller falls back to the sout FIFO tap.

// MARK: - Byte-range sources

protocol MediaByteSource: AnyObject {
    /// Total length, -1 when unknown.
    var length: Int64 { get }
    /// Synchronous read; nil/empty at EOF or on failure.
    func readAt(offset: Int64, count: Int) -> Data?
    func cancel()
}

final class FileByteSource: MediaByteSource {
    private let handle: FileHandle?
    let length: Int64
    init(url: URL) {
        handle = try? FileHandle(forReadingFrom: url)
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
        length = size
    }
    func readAt(offset: Int64, count: Int) -> Data? {
        guard let handle, offset >= 0 else { return nil }
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: count)
            return (data?.isEmpty == false) ? data : nil
        } catch { return nil }
    }
    func cancel() { try? handle?.close() }
}

/// Bounded on-disk chunk cache for HTTP range reads (dd-style):
/// 2MB chunks keyed by media URL hash, LRU-evicted to the
/// user-set Wi-Fi/cellular limit from Settings 缓存管理.
enum RangeChunkCache {
    static let chunkSize: Int64 = 2 * 1024 * 1024
    static var dir: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first!
        let d = base.appendingPathComponent("YuanKuRangeCache",
                                            isDirectory: true)
        try? FileManager.default.createDirectory(
            at: d, withIntermediateDirectories: true)
        return d
    }
    static func key(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
            .prefix(24) + ""
    }
    static func chunkURL(key: String, index: Int64) -> URL {
        dir.appendingPathComponent("\(key)-\(index).bin")
    }
    static func usageBytes() -> Int64 {
        var total: Int64 = 0
        if let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
            for f in files {
                total += Int64((try? f.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }
    static func clearAll() {
        try? FileManager.default.removeItem(at: dir)
    }
    /// LRU-evict oldest chunks past the current limit. Called
    /// after writes, throttled by the caller.
    static func enforceLimit(limitBytes: Int64) {
        guard let files = try? FileManager.default
            .contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey,
                                             .contentModificationDateKey])
        else { return }
        var entries: [(URL, Int64, Date)] = files.map {
            let v = try? $0.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ($0, Int64(v?.fileSize ?? 0),
                    v?.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        entries.sort { $0.2 < $1.2 }
        for e in entries where total > limitBytes {
            try? FileManager.default.removeItem(at: e.0)
            total -= e.1
        }
    }
}

final class HTTPByteSource: MediaByteSource {
    private let url: URL
    private let headers: [String: String]
    private let cacheKey: String
    private var cachedLength: Int64 = -2 // -2 = not probed
    private var cancelled = false
    private let lock = NSLock()
    private var writesSinceEnforce = 0
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
        self.cacheKey = RangeChunkCache.key(for: url)
    }

    var length: Int64 {
        lock.lock()
        if cachedLength != -2 { let v = cachedLength; lock.unlock(); return v }
        lock.unlock()
        // Probe with a 1-byte Range (protocol §6.3): 206 carries
        // Content-Range with the total; HEAD is not guaranteed.
        var total: Int64 = -1
        if let (_, response) = fetchRange(start: 0, end: 0),
           let http = response as? HTTPURLResponse {
            if let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = cr.lastIndex(of: "/"),
               let n = Int64(cr[cr.index(after: slash)...]) {
                total = n
            } else if http.statusCode == 200,
                      http.expectedContentLength > 0 {
                total = http.expectedContentLength
            }
        }
        lock.lock(); cachedLength = total; lock.unlock()
        return total
    }

    private func fetchRange(start: Int64, end: Int64)
        -> (Data, URLResponse)? {
        var req = URLRequest(url: url)
        req.setValue("bytes=\(start)-\(end)",
                     forHTTPHeaderField: "Range")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let sem = DispatchSemaphore(value: 0)
        var result: (Data, URLResponse)?
        let task = session.dataTask(with: req) { data, response, _ in
            if let data, let response { result = (data, response) }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 35) == .timedOut {
            task.cancel()
            return nil
        }
        return result
    }

    /// One cache chunk, from disk or network. A 200 response
    /// (Range ignored) is only accepted when it is exactly the
    /// requested span from offset 0; whole files are never kept.
    private func chunk(_ index: Int64) -> Data? {
        let file = RangeChunkCache.chunkURL(key: cacheKey, index: index)
        if let data = try? Data(contentsOf: file), !data.isEmpty {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: file.path)
            return data
        }
        let start = index * RangeChunkCache.chunkSize
        let end = start + RangeChunkCache.chunkSize - 1
        guard let (data, response) = fetchRange(start: start, end: end),
              let http = response as? HTTPURLResponse,
              !data.isEmpty else { return nil }
        if http.statusCode == 200 {
            // Range ignored: usable only as a head chunk, and
            // only the first chunkSize bytes are kept.
            guard index == 0 else { return nil }
            let head = data.prefix(Int(RangeChunkCache.chunkSize))
            store(Data(head), at: file)
            return Data(head)
        }
        guard http.statusCode == 206 else { return nil }
        store(data, at: file)
        return data
    }

    private func store(_ data: Data, at file: URL) {
        try? data.write(to: file, options: .atomic)
        lock.lock()
        writesSinceEnforce += 1
        let due = writesSinceEnforce >= 16
        if due { writesSinceEnforce = 0 }
        lock.unlock()
        if due {
            RangeChunkCache.enforceLimit(
                limitBytes: PlayerPrecacheManager.cacheLimitBytes())
        }
    }

    func readAt(offset: Int64, count: Int) -> Data? {
        guard offset >= 0, count > 0, !cancelled else { return nil }
        var out = Data()
        var pos = offset
        let target = offset + Int64(count)
        while pos < target {
            let index = pos / RangeChunkCache.chunkSize
            guard let chunk = chunk(index) else { break }
            let within = Int(pos - index * RangeChunkCache.chunkSize)
            guard within < chunk.count else { break }
            let take = min(chunk.count - within, Int(target - pos))
            out.append(chunk.subdata(in: within..<(within + take)))
            pos += Int64(take)
            if take == 0 { break }
        }
        return out.isEmpty ? nil : out
    }

    func cancel() {
        cancelled = true
        session.invalidateAndCancel()
    }
}

/// SMB range source over AMSMB2 (one manager, serialized reads,
/// synchronous bridge for the AVIO callbacks).
final class SMBByteSource: MediaByteSource {
    private let share: String
    private let path: String
    private let config: SMBServerConfig
    private let password: String
    private var manager: SMB2Manager?
    private var connected = false
    private var cachedLength: Int64 = -2
    private var cancelled = false

    init(descriptor: SMBMediaDescriptor) {
        share = descriptor.share
        path = "/" + descriptor.path
        config = descriptor.config
        password = descriptor.password
        cachedLength = descriptor.size > 0 ? descriptor.size : -2
    }

    init?(url: URL) {
        guard let host = url.host,
              let comps = URLComponents(url: url,
                                        resolvingAgainstBaseURL: false)
        else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        share = parts[0]
        path = "/" + parts.dropFirst().joined(separator: "/")
        var cfg = SMBServerConfig()
        cfg.address = host
        cfg.port = url.port ?? 445
        let user = comps.user ?? ""
        if let slash = user.firstIndex(of: "\\") {
            cfg.domain = String(user[..<slash])
            cfg.username = String(user[user.index(after: slash)...])
        } else {
            cfg.username = user == "guest" ? "" : user
        }
        config = cfg
        password = comps.password ?? ""
    }

    private func bridge<T>(_ op: @escaping () async throws -> T) -> T? {
        let sem = DispatchSemaphore(value: 0)
        var result: T?
        Task.detached(priority: .userInitiated) {
            result = try? await op()
            sem.signal()
        }
        if sem.wait(timeout: .now() + 35) == .timedOut { return nil }
        return result
    }

    private func ensureConnected() -> SMB2Manager? {
        if let manager, connected { return manager }
        guard let mgr = try? SMBClient.manager(config: config,
                                               password: password)
        else { return nil }
        let share = self.share
        let ok: Bool? = bridge {
            try await SMBClient.withTimeout(20) {
                try await mgr.connectShare(name: share)
            }
            return true
        }
        guard ok == true else { return nil }
        manager = mgr
        connected = true
        return mgr
    }

    var length: Int64 {
        if cachedLength != -2 { return cachedLength }
        var total: Int64 = -1
        if let mgr = ensureConnected() {
            let parent = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            let entries: [[URLResourceKey: Any]]? = bridge {
                try await mgr.contentsOfDirectory(
                    atPath: SMBClient.normalized(parent),
                    recursive: false)
            }
            if let entry = entries?.first(where: {
                ($0[.nameKey] as? String) == name
            }) {
                total = (entry[.fileSizeKey] as? NSNumber)?.int64Value ?? -1
            }
        }
        cachedLength = total
        return total
    }

    func readAt(offset: Int64, count: Int) -> Data? {
        guard !cancelled, offset >= 0, count > 0,
              let mgr = ensureConnected() else { return nil }
        let path = self.path
        let data: Data? = bridge {
            try await SMBClient.withTimeout(30) {
                try await mgr.contents(
                    atPath: SMBClient.normalized(path),
                    range: offset..<(offset + Int64(count)))
            }
        }
        if data == nil { connected = false; manager = nil }
        return (data?.isEmpty == false) ? data : nil
    }

    func cancel() {
        cancelled = true
        connected = false
        manager = nil
    }
}

// MARK: - FFmpeg audio pipeline

final class FFmpegAudioPipeline {
    /// Picture clock (VLC seconds) + playing intent, wired by
    /// the engine; decoding stays within `aheadLeadSec` of it.
    var clockProvider: (() -> Double?)?
    var playingProvider: (() -> Bool)?
    /// PCM sink: 16kHz mono s16le + real PTS seconds.
    var onPCM: ((Data, Double) -> Void)?
    /// Open failed (no audio stream / demux error): caller
    /// falls back to the sout FIFO tap.
    var onFailure: ((String) -> Void)?

    private let queue = DispatchQueue(
        label: "yuanku.ffmpeg.audio", qos: .userInitiated)
    private let stateLock = NSLock()
    private var generation = 0
    private var pendingSeek: Double?
    private var stopped = true
    private let aheadLeadSec = 12.0

    private func currentGeneration() -> Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return generation
    }
    private func isStopped(gen: Int) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return stopped || gen != generation
    }

    /// Open + decode on the pipeline queue. `ready` fires once
    /// with true when the audio stream is decoding, false when
    /// the caller should use the sout fallback instead.
    func start(url: URL, headers: [String: String],
               startTime: Double, smb: SMBMediaDescriptor? = nil,
               ready: @escaping (Bool) -> Void) {
        stateLock.lock()
        generation += 1
        let gen = generation
        stopped = false
        pendingSeek = startTime > 1 ? startTime : nil
        stateLock.unlock()
        queue.async { [weak self] in
            self?.run(url: url, headers: headers, gen: gen,
                      smb: smb, ready: ready)
        }
    }

    func seek(to seconds: Double) {
        stateLock.lock()
        pendingSeek = max(seconds, 0)
        stateLock.unlock()
    }

    func stop() {
        stateLock.lock()
        stopped = true
        generation += 1
        pendingSeek = nil
        stateLock.unlock()
    }

    private func takePendingSeek() -> Double? {
        stateLock.lock(); defer { stateLock.unlock() }
        let s = pendingSeek
        pendingSeek = nil
        return s
    }

    private func makeSource(url: URL,
                            headers: [String: String],
                            smb: SMBMediaDescriptor? = nil)
        -> MediaByteSource? {
        // SMB: descriptor handed over directly (config/share/
        // path/size from the playlist item), never re-parsed
        // from the smb:// URL VLC received.
        if let smb { return SMBByteSource(descriptor: smb) }
        switch url.scheme?.lowercased() {
        case "http", "https":
            return HTTPByteSource(url: url, headers: headers)
        case "file":
            return FileByteSource(url: url)
        case "smb":
            return SMBByteSource(url: url)
        default:
            return nil
        }
    }

    private func run(url: URL, headers: [String: String], gen: Int,
                     smb: SMBMediaDescriptor? = nil,
                     ready: @escaping (Bool) -> Void) {
        guard let source = makeSource(url: url, headers: headers, smb: smb) else {
            AppLog.write("player", "ffmpeg audio open failed no-source scheme=\(url.scheme ?? "?") file=\(url.lastPathComponent)")
            ready(false)
            return
        }
        let io = AVIOBridge(source: source, pipeline: self, gen: gen)
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>? =
            avformat_alloc_context()
        guard let ctx = fmtCtx else { ready(false); return }
        let bufferSize: Int32 = 256 * 1024
        guard let ioBuffer = av_malloc(Int(bufferSize))?
            .assumingMemoryBound(to: UInt8.self) else {
            avformat_free_context(ctx)
            ready(false)
            return
        }
        let opaque = Unmanaged.passRetained(io).toOpaque()
        guard let avio = avio_alloc_context(
            ioBuffer, bufferSize, 0, opaque,
            { opaque, buf, size in
                guard let opaque, let buf, size > 0 else { return -1 }
                let bridge = Unmanaged<AVIOBridge>
                    .fromOpaque(opaque).takeUnretainedValue()
                return bridge.read(into: buf, count: Int(size))
            },
            nil,
            { opaque, offset, whence in
                guard let opaque else { return -1 }
                let bridge = Unmanaged<AVIOBridge>
                    .fromOpaque(opaque).takeUnretainedValue()
                return bridge.seek(offset: offset, whence: whence)
            }) else {
            av_free(ioBuffer)
            avformat_free_context(ctx)
            Unmanaged<AVIOBridge>.fromOpaque(opaque).release()
            ready(false)
            return
        }
        ctx.pointee.pb = avio
        ctx.pointee.flags |= 0x0080 // AVFMT_FLAG_CUSTOM_IO
        ctx.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { opaque in
                guard let opaque else { return 0 }
                let bridge = Unmanaged<AVIOBridge>
                    .fromOpaque(opaque).takeUnretainedValue()
                return bridge.shouldInterrupt() ? 1 : 0
            },
            opaque: opaque)

        func fail(_ why: String) {
            AppLog.write("player",
                "ffmpeg audio open failed \(why) file=\(url.lastPathComponent)")
            ready(false)
            onFailure?(why)
        }

        var openResult = avformat_open_input(&fmtCtx, nil, nil, nil)
        guard openResult >= 0, let ctx2 = fmtCtx else {
            fail("open_input=\(openResult)")
            cleanup(ctx: nil, avio: avio, opaque: opaque, source: source)
            return
        }
        openResult = avformat_find_stream_info(ctx2, nil)
        guard openResult >= 0 else {
            fail("find_stream_info=\(openResult)")
            cleanup(ctx: ctx2, avio: avio, opaque: opaque, source: source)
            return
        }
        let streamIndex = av_find_best_stream(
            ctx2, AVMediaType(rawValue: 1), -1, -1, nil, 0)
        guard streamIndex >= 0,
              let streams = ctx2.pointee.streams,
              let stream = streams[Int(streamIndex)] else {
            fail("no audio stream")
            cleanup(ctx: ctx2, avio: avio, opaque: opaque, source: source)
            return
        }
        guard let codecpar = stream.pointee.codecpar else {
            fail("no codec parameters")
            cleanup(ctx: ctx2, avio: avio, opaque: opaque, source: source)
            return
        }
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id),
              var codecCtx = avcodec_alloc_context3(codec) else {
            fail("no decoder codec=\(codecpar.pointee.codec_id.rawValue)")
            cleanup(ctx: ctx2, avio: avio, opaque: opaque, source: source)
            return
        }
        guard avcodec_parameters_to_context(codecCtx, codecpar) >= 0,
              avcodec_open2(codecCtx, codec, nil) >= 0 else {
            fail("codec open")
            var codecCtxOpt: UnsafeMutablePointer<AVCodecContext>? = codecCtx
            avcodec_free_context(&codecCtxOpt)
            cleanup(ctx: ctx2, avio: avio, opaque: opaque, source: source)
            return
        }
        let timeBase = stream.pointee.time_base
        let tb = timeBase.den != 0
            ? Double(timeBase.num) / Double(timeBase.den) : 0
        let startOffset = stream.pointee.start_time != Int64.min
            ? Double(stream.pointee.start_time) * tb : 0
        AppLog.write("player",
            "ffmpeg audio open ok codec=\(codecpar.pointee.codec_id.rawValue) rate=\(codecCtx.pointee.sample_rate) channels=\(codecCtx.pointee.ch_layout.nb_channels) file=\(url.lastPathComponent)")
        ready(true)

        var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        var swr: OpaquePointer?
        var outLayout = AVChannelLayout()
        av_channel_layout_default(&outLayout, 1)
        defer {
            av_packet_free(&packet)
            av_frame_free(&frame)
            if swr != nil { swr_free(&swr) }
            av_channel_layout_uninit(&outLayout)
            var codecCtxOpt: UnsafeMutablePointer<AVCodecContext>? = codecCtx
            avcodec_free_context(&codecCtxOpt)
            cleanup(ctx: ctx2, avio: avio, opaque: opaque, source: source)
            AppLog.write("player", "ffmpeg audio pipeline closed gen=\(gen)")
        }
        guard packet != nil, frame != nil else { return }

        var pcmAccum = Data()
        var pcmStartPTS: Double?
        func flushPCM(force: Bool) {
            // Emit ~0.2s units (6400 bytes) like the sout tap.
            while pcmAccum.count >= 6400 || (force && pcmAccum.count >= 2) {
                let take = min(6400, pcmAccum.count - pcmAccum.count % 2)
                guard take > 0, let start = pcmStartPTS else { break }
                let unit = pcmAccum.prefix(take)
                pcmAccum.removeFirst(take)
                pcmStartPTS = start + Double(take / 2) / 16000.0
                if pcmAccum.isEmpty && !force { pcmStartPTS = nil }
                onPCM?(Data(unit), start)
                if force && pcmAccum.count < 2 { break }
            }
            if pcmAccum.isEmpty { pcmStartPTS = nil }
        }

        var eof = false
        var discardBefore: Double?
        while !isStopped(gen: gen) {
            if let target = takePendingSeek() {
                let ts = tb > 0 ? Int64((target + startOffset) / tb) : 0
                let r = av_seek_frame(ctx2, streamIndex, ts, 1)
                avcodec_flush_buffers(codecCtx)
                // Backward seek lands on a keyframe before the
                // target; drop decoded audio before it instead of
                // feeding pre-seek speech to the recognizer.
                discardBefore = target
                pcmAccum.removeAll()
                pcmStartPTS = nil
                eof = false
                AppLog.write("player",
                    "ffmpeg audio seek target=\(String(format: "%.1f", target)) result=\(r)")
            }
            if eof {
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            // Ahead-limit: do not decode far past the picture;
            // subtitles are generated ~aheadLeadSec early and
            // gated on display, never minutes early.
            if let clock = clockProvider?(),
               let next = pcmStartPTS,
               next > clock + aheadLeadSec {
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }
            let readResult = av_read_frame(ctx2, packet)
            if readResult < 0 {
                // EOF (or interrupt): drain the decoder once.
                if !eof {
                    eof = true
                    _ = avcodec_send_packet(codecCtx, nil)
                    var noDiscard: Double? = nil
                    drain(codecCtx: codecCtx, frame: frame!, tb: tb,
                          startOffset: startOffset, swr: &swr,
                          outLayout: &outLayout,
                          accum: &pcmAccum, startPTS: &pcmStartPTS,
                          discardBefore: &noDiscard)
                    flushPCM(force: true)
                }
                continue
            }
            guard packet!.pointee.stream_index == streamIndex else {
                av_packet_unref(packet)
                continue
            }
            let sendResult = avcodec_send_packet(codecCtx, packet)
            av_packet_unref(packet)
            if sendResult < 0 && sendResult != -35 && sendResult != -11 {
                continue
            }
            drain(codecCtx: codecCtx, frame: frame!, tb: tb,
                  startOffset: startOffset, swr: &swr,
                  outLayout: &outLayout,
                  accum: &pcmAccum, startPTS: &pcmStartPTS,
                  discardBefore: &discardBefore)
            flushPCM(force: false)
        }
    }

    /// Receive decoded frames, resample to 16kHz mono s16le and
    /// append to the PCM accumulator stamped by frame PTS.
    private func drain(codecCtx: UnsafeMutablePointer<AVCodecContext>,
                       frame: UnsafeMutablePointer<AVFrame>,
                       tb: Double, startOffset: Double,
                       swr: inout OpaquePointer?,
                       outLayout: inout AVChannelLayout,
                       accum: inout Data, startPTS: inout Double?,
                  discardBefore: inout Double?) {
        while true {
            let r = avcodec_receive_frame(codecCtx, frame)
            if r == -35 || r == -11 || r < 0 { break }
            let ptsRaw = frame.pointee.best_effort_timestamp != Int64.min
                ? frame.pointee.best_effort_timestamp
                : frame.pointee.pts
            let framePTS = ptsRaw != Int64.min && tb > 0
                ? Double(ptsRaw) * tb - startOffset : nil
            if swr == nil {
                var inLayout = frame.pointee.ch_layout
                var newSwr: OpaquePointer?
                let sr = swr_alloc_set_opts2(
                    &newSwr, &outLayout, AVSampleFormat(rawValue: 1),
                    16000, &inLayout, AVSampleFormat(rawValue: frame.pointee.format),
                    frame.pointee.sample_rate, 0, nil)
                if sr >= 0, let newSwr, swr_init(newSwr) >= 0 {
                    swr = newSwr
                } else {
                    if newSwr != nil { var s = newSwr; swr_free(&s) }
                    av_frame_unref(frame)
                    continue
                }
            }
            guard let swrCtx = swr else { av_frame_unref(frame); continue }
            let inSamples = frame.pointee.nb_samples
            let outCapacity = Int32(
                Double(inSamples) * 16000.0
                    / Double(max(frame.pointee.sample_rate, 1))) + 1024
            var outBuffer = [UInt8](
                repeating: 0, count: Int(outCapacity) * 2)
            var converted: Int32 = 0
            outBuffer.withUnsafeMutableBufferPointer { outPtr in
                var outPlanes: [UnsafeMutablePointer<UInt8>?] =
                    [outPtr.baseAddress]
                outPlanes.withUnsafeMutableBufferPointer { planes in
                    converted = frame.pointee.extended_data
                        .withMemoryRebound(
                            to: UnsafePointer<UInt8>?.self,
                            capacity: max(Int(frame.pointee
                                .ch_layout.nb_channels), 1)
                        ) { inData in
                            swr_convert(
                                swrCtx, planes.baseAddress,
                                outCapacity, inData, inSamples)
                        }
                }
            }
            if let discardBefore, let framePTS,
               framePTS + Double(inSamples) / Double(max(frame.pointee.sample_rate, 1)) < discardBefore - 0.05 {
                av_frame_unref(frame)
                continue
            }
            if discardBefore != nil, let framePTS, framePTS >= (discardBefore ?? 0) - 0.05 {
                discardBefore = nil
            }
            if converted > 0 {
                if accum.isEmpty, let framePTS {
                    startPTS = max(framePTS, 0)
                }
                accum.append(contentsOf: outBuffer.prefix(Int(converted) * 2))
            }
            av_frame_unref(frame)
        }
    }

    private func cleanup(ctx: UnsafeMutablePointer<AVFormatContext>?,
                         avio: UnsafeMutablePointer<AVIOContext>,
                         opaque: UnsafeMutableRawPointer,
                         source: MediaByteSource) {
        var c = ctx
        if c != nil {
            // Custom IO: avformat_close_input does not free pb.
            avformat_close_input(&c)
        }
        var pb: UnsafeMutablePointer<AVIOContext>? = avio
        if let buffer = avio.pointee.buffer {
            av_free(buffer)
            avio.pointee.buffer = nil
        }
        avio_context_free(&pb)
        Unmanaged<AVIOBridge>.fromOpaque(opaque).release()
        source.cancel()
    }
}

/// AVIO callbacks bridge: position-tracked reads over a
/// byte-range source, interrupt on pipeline stop/generation.
final class AVIOBridge {
    private let source: MediaByteSource
    private weak var pipeline: FFmpegAudioPipeline?
    private let gen: Int
    private var position: Int64 = 0
    private let lock = NSLock()

    init(source: MediaByteSource, pipeline: FFmpegAudioPipeline,
         gen: Int) {
        self.source = source
        self.pipeline = pipeline
        self.gen = gen
    }

    func shouldInterrupt() -> Bool {
        pipeline?.isStoppedPublic(gen: gen) ?? true
    }

    func read(into buf: UnsafeMutablePointer<UInt8>,
              count: Int) -> Int32 {
        lock.lock()
        let pos = position
        lock.unlock()
        guard let data = source.readAt(offset: pos, count: count),
              !data.isEmpty else {
            return -541478725 // AVERROR_EOF
        }
        let n = min(data.count, count)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(buf, base, n)
            }
        }
        lock.lock()
        position = pos + Int64(n)
        lock.unlock()
        return Int32(n)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        let sizeFlag: Int32 = 0x10000 // AVSEEK_SIZE
        if whence & sizeFlag != 0 {
            return source.length
        }
        let base: Int64
        switch whence & ~sizeFlag {
        case 0: base = 0 // SEEK_SET
        case 1: // SEEK_CUR
            lock.lock(); base = position; lock.unlock()
        case 2: // SEEK_END
            guard source.length >= 0 else { return -1 }
            base = source.length
        default:
            return -1
        }
        let target = base + offset
        guard target >= 0 else { return -1 }
        lock.lock()
        position = target
        lock.unlock()
        return target
    }
}

extension FFmpegAudioPipeline {
    func isStoppedPublic(gen: Int) -> Bool { isStopped(gen: gen) }
}

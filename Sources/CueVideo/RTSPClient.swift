import Foundation
import Network
import CoreGraphics
import CoreMedia
import VideoToolbox

/// Watches one H.264 stream from a camera over RTSP and hands back each frame, decoded by the
/// Mac's video hardware. The video comes inside the RTSP connection itself (RTP over TCP), so
/// it's one connection on port 554 and nothing for a firewall to block.
///
/// PTZOptics cameras send a small second stream (640x360 at 30 fps on /2) next to the full
/// one (/1): smooth, and light on the network. The paths are tried in order and the first
/// that is H.264 is used. A stream wider than `maxWidth` is scaled down by the decoder.
/// Everything runs on `queue`.
final class RTSPClient {
    let host: String
    let port: UInt16
    let paths: [String]
    var maxWidth = 960
    /// Each new frame, on `queue`.
    var onImage: ((CGImage) -> Void)?
    /// The stream couldn't be opened, or it ended. Called once, on `queue`.
    var onFail: ((String) -> Void)?

    private let queue: DispatchQueue
    private var conn: NWConnection?
    private var buf: [UInt8] = []
    private var pos = 0
    private var cseq = 0
    private enum Stage { case describe, setup, play, playing }
    private var stage = Stage.describe
    private var pathIndex = 0
    private var url = ""
    private var base = ""
    private var session: String?
    private var keepalive: DispatchSourceTimer?
    private var done = false

    // RTP: the NAL units of the frame being put together.
    private var nals: [[UInt8]] = []
    private var fu: [UInt8]?
    private var lastTimestamp: UInt32?

    // Decoding.
    private var sps: [UInt8]?, pps: [UInt8]?
    private var format: CMVideoFormatDescription?
    private var formatFor: [UInt8] = []
    private var decoder: VTDecompressionSession?
    private var sawKeyframe = false

    init(host: String, port: UInt16 = 554, paths: [String], queue: DispatchQueue) {
        self.host = host
        self.port = port
        self.paths = paths
        self.queue = queue
    }

    func start() {
        guard let p = NWEndpoint.Port(rawValue: port) else { fail("bad port"); return }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 4
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: NWParameters(tls: nil, tcp: tcp))
        conn = c
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c, c === self.conn else { return }
            switch st {
            case .ready: self.describe()
            case .failed(let e), .waiting(let e): self.fail("couldn't connect to RTSP (\(e))")
            default: break
            }
        }
        c.start(queue: queue)
        receive(c)
    }

    /// Closes the stream. No callbacks after this.
    func stop() {
        guard !done else { return }
        done = true
        if stage == .playing, session != nil { request("TEARDOWN", base) }
        close()
    }

    private func close() {
        keepalive?.cancel(); keepalive = nil
        let c = conn
        conn = nil
        // Give a TEARDOWN a moment to go before the connection closes.
        queue.asyncAfter(deadline: .now() + 0.2) { c?.cancel() }
        if let d = decoder { VTDecompressionSessionInvalidate(d) }
        decoder = nil
    }

    private func fail(_ why: String) {
        guard !done else { return }
        done = true
        close()
        onFail?(why)
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 256 << 10) { [weak self] data, _, end, err in
            guard let self, c === self.conn else { return }
            if let data, !data.isEmpty { self.buf.append(contentsOf: data); self.parse() }
            if err != nil || end { self.fail("the camera closed the stream"); return }
            if self.conn === c { self.receive(c) }
        }
    }

    // MARK: RTSP

    private func request(_ method: String, _ target: String, _ extra: [String] = []) {
        cseq += 1
        var lines = ["\(method) \(target) RTSP/1.0", "CSeq: \(cseq)", "User-Agent: Churchfront Video"]
        if let session { lines.append("Session: \(session)") }
        lines += extra
        let text = lines.joined(separator: "\r\n") + "\r\n\r\n"
        conn?.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
    }

    private func describe() {
        guard pathIndex < paths.count else { fail("no H.264 stream on the camera"); return }
        url = "rtsp://\(host):\(port)\(paths[pathIndex])"
        stage = .describe
        request("DESCRIBE", url, ["Accept: application/sdp"])
    }

    private func response(_ status: Int, _ headers: [String: String], _ body: String) {
        switch stage {
        case .describe:
            if status == 401 { fail("the camera wants a login for RTSP"); return }
            guard status == 200, let video = Self.videoTrack(body) else {
                pathIndex += 1; describe(); return   // not H.264, or no such stream: try the next
            }
            base = headers["content-base"].map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 } ?? url
            if let s = video.sps { sps = s }
            if let p = video.pps { pps = p }
            let control = video.control
            let track: String
            if control.isEmpty || control == "*" { track = base }
            else if control.lowercased().hasPrefix("rtsp://") { track = control }
            else { track = base + "/" + control }
            stage = .setup
            request("SETUP", track, ["Transport: RTP/AVP/TCP;unicast;interleaved=0-1"])
        case .setup:
            guard status == 200 else { fail("the camera turned down SETUP (\(status))"); return }
            session = headers["session"]?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) }
            stage = .play
            request("PLAY", base, ["Range: npt=0.000-"])
        case .play:
            guard status == 200 else { fail("the camera turned down PLAY (\(status))"); return }
            stage = .playing
            // Cameras drop a session they don't hear from for a minute.
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 20, repeating: 20)
            t.setEventHandler { [weak self] in guard let self else { return }; self.request("OPTIONS", self.base) }
            t.resume()
            keepalive = t
        case .playing:
            break
        }
    }

    /// The first H.264 video track in an SDP: its control URL and, when given, SPS and PPS.
    static func videoTrack(_ sdp: String) -> (control: String, sps: [UInt8]?, pps: [UInt8]?)? {
        var inVideo = false, h264 = false
        var control = "", sprop: String?
        func result() -> (String, [UInt8]?, [UInt8]?)? {
            guard inVideo, h264 else { return nil }
            let sets = (sprop ?? "").split(separator: ",").map { s -> [UInt8]? in
                var b = String(s)
                while b.count % 4 != 0 { b += "=" }
                return Data(base64Encoded: b).map { [UInt8]($0) }
            }
            return (control, sets.first ?? nil, sets.count > 1 ? sets[1] : nil)
        }
        for raw in sdp.split(whereSeparator: \.isNewline) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("m=") {
                if let r = result() { return r }
                inVideo = l.hasPrefix("m=video"); h264 = false; control = ""; sprop = nil
                continue
            }
            guard inVideo else { continue }
            if l.hasPrefix("a=rtpmap:"), l.uppercased().contains("H264/") { h264 = true }
            if l.hasPrefix("a=control:") { control = String(l.dropFirst(10)) }
            if l.hasPrefix("a=fmtp:"), let r = l.range(of: "sprop-parameter-sets=") {
                sprop = String(l[r.upperBound...].prefix { $0 != ";" && $0 != " " })
            }
        }
        return result()
    }

    /// Splits the connection into RTSP replies and interleaved RTP packets ("$", channel, length).
    private func parse() {
        let tag = Array("RTSP/1.0".utf8)
        while pos < buf.count, conn != nil {
            if buf[pos] == 0x24 {
                guard buf.count - pos >= 4 else { break }
                let channel = buf[pos + 1]
                let len = Int(buf[pos + 2]) << 8 | Int(buf[pos + 3])
                guard buf.count - pos >= 4 + len else { break }
                if channel == 0 { rtp(buf[(pos + 4)..<(pos + 4 + len)]) }
                pos += 4 + len
            } else if buf[pos] == tag[0] {
                guard buf.count - pos >= tag.count else { break }
                guard buf[pos..<(pos + tag.count)].elementsEqual(tag) else { pos += 1; continue }
                guard let end = headerEnd(from: pos) else { break }
                let head = String(decoding: buf[pos..<end], as: UTF8.self)
                var headers: [String: String] = [:]
                let lines = head.components(separatedBy: "\r\n")
                for line in lines.dropFirst() {
                    guard let c = line.firstIndex(of: ":") else { continue }
                    headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
                }
                let status = lines.first?.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
                let length = Int(headers["content-length"] ?? "") ?? 0
                guard buf.count >= end + 4 + length else { break }
                let body = String(decoding: buf[(end + 4)..<(end + 4 + length)], as: UTF8.self)
                pos = end + 4 + length
                response(status, headers, body)
            } else {
                pos += 1  // out of step: look for the next packet or reply
            }
        }
        if pos >= buf.count { buf.removeAll(keepingCapacity: true); pos = 0 }
        else if pos > 1 << 16 { buf.removeFirst(pos); pos = 0 }
    }

    private func headerEnd(from start: Int) -> Int? {
        var i = start
        while i + 3 < buf.count {
            if buf[i] == 13, buf[i + 1] == 10, buf[i + 2] == 13, buf[i + 3] == 10 { return i }
            i += 1
        }
        return nil
    }

    // MARK: RTP to frames (RFC 6184)

    private func rtp(_ p: ArraySlice<UInt8>) {
        let b = p.startIndex
        guard p.count >= 12, p[b] >> 6 == 2 else { return }
        var head = 12 + Int(p[b] & 0x0F) * 4
        if p[b] & 0x10 != 0 {
            guard p.count >= head + 4 else { return }
            head += 4 + (Int(p[b + head + 2]) << 8 | Int(p[b + head + 3])) * 4
        }
        var end = p.count
        if p[b] & 0x20 != 0, let pad = p.last { end -= Int(pad) }
        guard end > head else { return }
        let marker = p[b + 1] & 0x80 != 0
        let ts = p[(b + 4)..<(b + 8)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        // A new timestamp is a new frame, even if the last one's marker went missing.
        if let last = lastTimestamp, last != ts, !nals.isEmpty { flush() }
        lastTimestamp = ts
        let payload = Array(p[(b + head)..<(b + end)])
        switch payload[0] & 0x1F {
        case 1...23:
            nal(payload)
        case 24:  // STAP-A: several small NAL units
            var i = 1
            while i + 2 <= payload.count {
                let n = Int(payload[i]) << 8 | Int(payload[i + 1])
                guard i + 2 + n <= payload.count else { break }
                nal(Array(payload[(i + 2)..<(i + 2 + n)]))
                i += 2 + n
            }
        case 28:  // FU-A: one NAL unit in pieces
            guard payload.count > 2 else { return }
            let h = payload[1]
            if h & 0x80 != 0 { fu = [(payload[0] & 0xE0) | (h & 0x1F)] + payload[2...] }
            else if fu != nil { fu! += payload[2...] }
            if h & 0x40 != 0, let whole = fu { nal(whole); fu = nil }
        default:
            break
        }
        if marker { flush() }
    }

    private func nal(_ n: [UInt8]) {
        guard let first = n.first else { return }
        switch first & 0x1F {
        case 7: sps = n
        case 8: pps = n
        case 1...5: nals.append(n)
        default: break   // SEI, access unit delimiters and the like
        }
    }

    private func flush() {
        let frame = nals
        nals = []
        guard !frame.isEmpty else { return }
        let key = frame.contains { $0[0] & 0x1F == 5 }
        if key { sawKeyframe = true }
        guard sawKeyframe, let d = decoderReady(), let f = format else { return }
        // AVCC: each NAL unit after its length in four bytes.
        var avcc: [UInt8] = []
        avcc.reserveCapacity(frame.reduce(0) { $0 + $1.count + 4 })
        for n in frame {
            let c = UInt32(n.count)
            avcc += [UInt8(c >> 24), UInt8((c >> 16) & 0xFF), UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
            avcc += n
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr, let block,
              avcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }) == noErr
        else { return }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: f, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return }
        let status = VTDecompressionSessionDecodeFrame(d, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] st, _, image, _, _ in
            guard st == noErr, let image else { return }
            var cg: CGImage?
            VTCreateCGImageFromCVPixelBuffer(image, options: nil, imageOut: &cg)
            if let cg, let self { self.queue.async { if !self.done { self.onImage?(cg) } } }
        }
        if status == kVTInvalidSessionErr {
            VTDecompressionSessionInvalidate(d); decoder = nil; sawKeyframe = false
        }
    }

    /// The decoder for the current SPS and PPS, made again when they change.
    private func decoderReady() -> VTDecompressionSession? {
        guard let sps, let pps else { return nil }
        let key = sps + [0] + pps
        if let d = decoder, key == formatFor { return d }
        if let d = decoder { VTDecompressionSessionInvalidate(d); decoder = nil }
        var fmt: CMVideoFormatDescription?
        let ok = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p in
                let ptrs = [s.baseAddress!, p.baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt) == noErr
            }
        }
        guard ok, let fmt else { return nil }
        let dims = CMVideoFormatDescriptionGetDimensions(fmt)
        var attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        if dims.width > Int32(maxWidth), dims.width > 0 {
            // Let the decoder scale a big stream down: far less to copy and draw.
            attrs[kCVPixelBufferWidthKey as String] = maxWidth
            attrs[kCVPixelBufferHeightKey as String] = Int(Double(maxWidth) * Double(dims.height) / Double(dims.width))
        }
        var d: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt, decoderSpecification: nil,
                                           imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &d) == noErr, let d else { return nil }
        format = fmt
        formatFor = key
        decoder = d
        return d
    }
}

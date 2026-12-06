import SwiftUI
import ImageIO
import CueATEM

/// Live picture from a camera's own web server. A Canon: the same motion-JPEG preview its web
/// page shows (/-wvhttp-01-/video.cgi, 1280x720 at about 15 fps on the CR-N series). A
/// PTZOptics: its small second stream over RTSP (640x360 at 30 fps, see RTSPClient), or its
/// full one scaled down; failing that, its still picture (/snapshot.jpg), fetched again as
/// soon as each one arrives, a few a second. (Their NDI|HX often can't be received on a Mac.)
/// None of it needs a login, claims a control session or changes anything on the camera, so
/// it is safe while live.
final class CanonFeed: NSObject, ObservableObject, URLSessionDataDelegate {
    @Published private(set) var image: CGImage?
    @Published private(set) var live = false

    let host: String
    let port: UInt16
    /// Fetch still pictures one after another instead of reading a motion-JPEG stream.
    let snapshots: Bool
    // Everything below is only touched on `work`.
    private let work = DispatchQueue(label: "cuevideo.canonfeed")
    private var session: URLSession?
    private var buffer = Data()
    private var running = false
    private var decoding = false
    private var lastFrame = Date.distantPast
    private var watchdog: DispatchSourceTimer?
    /// Whether the saved camera login has been tried on a snapshot that asked for one.
    private var triedLogin = false
    /// PTZOptics: the RTSP stream, whether it has shown a frame, and whether it failed
    /// before it ever did, so this camera gets still pictures instead.
    private var rtsp: RTSPClient?
    private var rtspWorked = false
    private var useSnapshots = false
    private var showing = false

    init(host: String, port: UInt16, snapshots: Bool = false) {
        self.host = host
        self.port = port
        self.snapshots = snapshots
    }

    private var url: URL? {
        snapshots ? URL(string: "http://\(host)/snapshot.jpg")
                  : URL(string: "http://\(host)\(port == 80 ? "" : ":\(port)")/-wvhttp-01-/video.cgi")
    }

    func start() {
        work.async {
            guard !self.running, !self.host.isEmpty else { return }
            self.running = true
            self.connect()
            // A stream can stall without closing; reopen it when frames stop.
            let t = DispatchSource.makeTimerSource(queue: self.work)
            t.schedule(deadline: .now() + 3, repeating: 2)
            t.setEventHandler { [weak self] in
                guard let self, self.running, Date().timeIntervalSince(self.lastFrame) > 5 else { return }
                self.setLive(false)
                if !self.snapshots { self.connect(); return }
                guard !self.useSnapshots else { return }  // still pictures keep asking on their own
                // An RTSP stream that stalled: open it again, or, if it never showed a
                // picture, go to still pictures.
                if !self.rtspWorked { self.useSnapshots = true }
                self.connect()
            }
            t.resume()
            self.watchdog = t
        }
    }

    func stop() {
        work.async {
            self.running = false
            self.watchdog?.cancel(); self.watchdog = nil
            self.session?.invalidateAndCancel(); self.session = nil
            self.rtsp?.stop(); self.rtsp = nil
            self.rtspWorked = false; self.useSnapshots = false  // the stream gets another go next time
            self.buffer.removeAll()
            self.triedLogin = false  // a login saved since gets its turn next time
            self.setLive(false)
        }
    }

    private func connect() {
        session?.invalidateAndCancel()
        rtsp?.stop(); rtsp = nil
        buffer.removeAll()
        lastFrame = Date()  // give the new stream time to start before the watchdog steps in
        if snapshots, !useSnapshots { openRTSP(); return }
        guard let url else { return }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        if snapshots {
            let s = URLSession(configuration: cfg)
            session = s
            snap(url, s)
            return
        }
        let q = OperationQueue()
        q.underlyingQueue = work
        q.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: q)
        session = s
        s.dataTask(with: url).resume()
    }

    /// The small stream (/2) where it's H.264, else the main one (/1), scaled down.
    private func openRTSP() {
        let r = RTSPClient(host: host, paths: ["/2", "/1"], queue: work)
        r.maxWidth = 960
        r.onImage = { [weak self, weak r] img in
            guard let self, self.running, let r, r === self.rtsp else { return }
            self.lastFrame = Date()
            self.rtspWorked = true
            self.show(img)
        }
        r.onFail = { [weak self, weak r] _ in
            guard let self, self.running, let r, r === self.rtsp else { return }
            self.rtsp = nil
            self.setLive(false)
            // Worked before: the camera rebooted or the network blipped, so try again.
            // Never worked: this camera gets still pictures.
            if !self.rtspWorked { self.useSnapshots = true; self.connect(); return }
            self.work.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.running, self.rtsp == nil, !self.useSnapshots else { return }
                self.connect()
            }
        }
        rtsp = r
        r.start()
    }

    /// A decoded frame to the screen, dropping it if the last one isn't drawn yet.
    private func show(_ img: CGImage) {
        guard !showing else { return }
        showing = true
        DispatchQueue.main.async {
            self.image = img
            if !self.live { self.live = true }
            self.work.async { self.showing = false }
        }
    }

    /// One still picture, then the next as soon as it's in (at most five a second), until
    /// stopped. A failed fetch waits a second before trying again.
    private func snap(_ url: URL, _ s: URLSession) {
        guard running, s === session else { return }
        let asked = Date()
        s.dataTask(with: url) { [weak self] data, resp, _ in
            guard let self else { return }
            self.work.async {
                guard self.running, s === self.session else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode
                // Newer PTZOptics firmware wants a login for snapshots: use the saved camera
                // login (Setup) once. Read from the Keychain only for a camera that asks.
                if code == 401, !self.triedLogin {
                    self.triedLogin = true
                    if let login = CameraLogin.load() {
                        let cfg = URLSessionConfiguration.ephemeral
                        cfg.timeoutIntervalForRequest = 5
                        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
                        let authed = URLSession(configuration: cfg, delegate: LoginDelegate(login), delegateQueue: nil)
                        self.session?.invalidateAndCancel()
                        self.session = authed
                        self.snap(url, authed)
                        return
                    }
                }
                let ok = code == 200
                if ok, let data, data.starts(with: [0xFF, 0xD8]) { self.frame(data) }
                let wait = ok ? max(0, 0.2 - Date().timeIntervalSince(asked)) : 1
                self.work.asyncAfter(deadline: .now() + wait) { [weak self] in self?.snap(url, s) }
            }
        }.resume()
    }

    private func setLive(_ v: Bool) {
        DispatchQueue.main.async { if self.live != v { self.live = v } }
    }

    // MARK: URLSessionDataDelegate (on `work`)

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let ok = (response as? HTTPURLResponse).map { $0.statusCode == 200 } ?? true
        // URLSession splits multipart/x-mixed-replace itself: every frame arrives as its own
        // image/jpeg response followed by the bare JPEG. A new part means the last one is done.
        if ok, s === session, response.mimeType?.hasPrefix("image/") == true { flushPart() }
        completionHandler(ok && s === session ? .allow : .cancel)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard s === session, running else { return }
        buffer.append(data)
        if buffer.starts(with: [0xFF, 0xD8]) {
            // A bare JPEG from a split part: show it as soon as its end marker arrives.
            if buffer.count > 4, buffer.suffix(2).elementsEqual([0xFF, 0xD9]) { flushPart() }
            if buffer.count > 8 << 20 { buffer.removeAll() }
        } else {
            parse()  // the raw multipart stream, headers and all
        }
    }

    private func flushPart() {
        if buffer.starts(with: [0xFF, 0xD8]) { frame(buffer) }
        buffer.removeAll(keepingCapacity: true)
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard s === session, running else { return }
        setLive(false)
        work.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.running, self.session === s else { return }
            self.connect()
        }
    }

    /// Each part is "--boundary", a Content-Type and a Content-Length header, a blank line, then the JPEG.
    private func parse() {
        let blank = Data("\r\n\r\n".utf8)
        while let headEnd = buffer.range(of: blank) {
            let head = String(decoding: buffer[buffer.startIndex..<headEnd.lowerBound], as: UTF8.self)
            guard let len = Self.contentLength(head) else {
                buffer.removeSubrange(buffer.startIndex..<headEnd.upperBound)
                continue
            }
            let start = headEnd.upperBound
            guard buffer.distance(from: start, to: buffer.endIndex) >= len else { return }
            let end = buffer.index(start, offsetBy: len)
            let jpeg = buffer.subdata(in: start..<end)
            buffer.removeSubrange(buffer.startIndex..<end)
            frame(jpeg)
        }
        // Junk with no header in sight: drop it rather than grow forever.
        if buffer.count > 4 << 20 { buffer.removeAll() }
    }

    static func contentLength(_ head: String) -> Int? {
        for line in head.split(whereSeparator: \.isNewline) {
            let l = line.lowercased()
            if l.hasPrefix("content-length:") { return Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) }
        }
        return nil
    }

    private func frame(_ jpeg: Data) {
        lastFrame = Date()
        guard !decoding else { return }  // still drawing the last one: skip this frame
        decoding = true
        DispatchQueue.global(qos: .userInteractive).async {
            let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            let img = CGImageSourceCreateWithData(jpeg as CFData, nil)
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, opts) }
            DispatchQueue.main.async {
                if let img { self.image = img; if !self.live { self.live = true } }
                self.work.async { self.decoding = false }
            }
        }
    }
}

/// One stream per camera, shared by everything showing it (its source tile, the Next or
/// Live monitor), started while something is on screen and stopped when nothing is.
final class CanonFeedHub {
    static let shared = CanonFeedHub()
    private var feeds: [String: CanonFeed] = [:]
    private var users: [String: Int] = [:]

    private func key(_ c: PTZCamera) -> String { "\(c.host):\(c.port)" }

    func feed(for c: PTZCamera) -> CanonFeed {
        let k = key(c)
        if let f = feeds[k] { return f }
        let f = CanonFeed(host: c.host, port: c.port, snapshots: c.proto != .canonXC)
        feeds[k] = f
        return f
    }

    func retain(_ c: PTZCamera) {
        let k = key(c)
        users[k, default: 0] += 1
        if users[k] == 1 { feed(for: c).start() }
    }

    func release(_ c: PTZCamera) {
        let k = key(c)
        guard let n = users[k] else { return }
        if n <= 1 { users[k] = nil; feeds[k]?.stop() } else { users[k] = n - 1 }
    }

    /// For the Status window: whether each camera's picture is coming in.
    func isLive(_ c: PTZCamera) -> Bool? { users[key(c)] == nil ? nil : feeds[key(c)]?.live }
}

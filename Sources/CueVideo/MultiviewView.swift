import SwiftUI
import AVFoundation

/// The switcher's multiview (or any HDMI picture) through a capture device plugged into this
/// Mac, filling its own window: View > Multiview, then full screen, on a second display if
/// there is one. The device is remembered on this Mac, not in the setup file, because each
/// Mac has its own.
struct MultiviewWindow: View {
    @AppStorage("multiviewDevice") private var deviceID = ""
    @StateObject private var devices = CaptureDevices()
    @State private var hover = false

    private var device: AVCaptureDevice? {
        devices.list.first { $0.uniqueID == deviceID } ?? devices.preferred
    }

    var body: some View {
        ZStack {
            Color.black
            switch devices.access {
            case .denied:
                note("Churchfront Video isn't allowed to use capture devices. Turn it on in System Settings > Privacy & Security > Camera, then open this window again.")
            case .unknown:
                ProgressView().controlSize(.small)
            case .granted:
                if let d = device {
                    CapturePreview(device: d).id(d.uniqueID)
                } else {
                    note("No capture device found. Plug in the HDMI capture device that the switcher's multiview goes into.")
                }
            }
        }
        .overlay(alignment: .top) {
            // The device menu, only while the pointer is over the window, so the picture stays clean.
            if hover || device == nil {
                HStack(spacing: T.s2) {
                    Menu {
                        ForEach(devices.list, id: \.uniqueID) { d in
                            Button(d.localizedName) { deviceID = d.uniqueID }
                        }
                    } label: { Text(device?.localizedName ?? "Choose a capture device").font(.sans(12, .semibold)) }
                    .menuStyle(.button).fixedSize()
                    .help("The capture device showing the multiview (the HDMI input)")
                    Text("Double-click for full screen").font(.sans(11)).foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, T.s3).padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.6)))
                .padding(T.s3)
            }
        }
        .onHover { hover = $0 }
        .onTapGesture(count: 2) { NSApp.keyWindow?.toggleFullScreen(nil) }
        .onAppear { devices.start() }
        .frame(minWidth: 480, minHeight: 270)
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.sans(14)).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center).frame(maxWidth: 460).padding()
    }
}

/// The video capture devices on this Mac, kept up to date as they're plugged in and out.
final class CaptureDevices: ObservableObject {
    enum Access { case unknown, granted, denied }
    @Published private(set) var list: [AVCaptureDevice] = []
    @Published private(set) var access = Access.unknown
    private var observers: [NSObjectProtocol] = []

    /// An HDMI capture dongle before the switcher's own USB output or a virtual camera.
    var preferred: AVCaptureDevice? {
        list.first { $0.localizedName.localizedCaseInsensitiveContains("USB Video") }
            ?? list.first { !$0.localizedName.localizedCaseInsensitiveContains("virtual") }
            ?? list.first
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: access = .granted
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { self.access = ok ? .granted : .denied; self.refresh() } }
        default: access = .denied
        }
        refresh()
        guard observers.isEmpty else { return }
        for n in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        }
    }

    private func refresh() {
        list = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices
    }
}

/// A capture device's live picture, fitted to the view with black around it.
struct CapturePreview: NSViewRepresentable {
    let device: AVCaptureDevice

    func makeNSView(context: Context) -> PreviewView { PreviewView(device: device) }
    func updateNSView(_ v: PreviewView, context: Context) {}
    static func dismantleNSView(_ v: PreviewView, coordinator: ()) { v.stop() }

    final class PreviewView: NSView {
        private let session = AVCaptureSession()
        private let layerView = AVCaptureVideoPreviewLayer()

        init(device: AVCaptureDevice) {
            super.init(frame: .zero)
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.black.cgColor
            layerView.session = session
            layerView.videoGravity = .resizeAspect
            layer?.addSublayer(layerView)
            session.beginConfiguration()
            // Full resolution: the multiview's small boxes need every pixel.
            if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
            if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) { session.addInput(input) }
            session.commitConfiguration()
            let s = session
            DispatchQueue.global(qos: .userInitiated).async { s.startRunning() }
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layerView.frame = bounds
            CATransaction.commit()
        }

        func stop() {
            let s = session
            DispatchQueue.global(qos: .userInitiated).async { s.stopRunning() }
        }
    }
}

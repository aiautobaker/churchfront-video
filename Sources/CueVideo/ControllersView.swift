import SwiftUI
import CueATEM

/// Setup > Controllers: each game controller, the camera it drives, its sticks and buttons.
struct ControllersSetup: View {
    @EnvironmentObject var store: ConfigStore
    @ObservedObject private var hub = PadHub.shared
    @State private var note: String?

    /// Connected controllers first, then ones set up before that aren't here now.
    private var ids: [String] {
        let on = hub.pads.map(\.id)
        return on + store.config.controllers.map(\.id).filter { !on.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: T.s4) {
            if hub.ptzPilotRunning {
                Card {
                    Label("PTZ Pilot is open. Quit it, or both apps will move the cameras from the same controllers.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.sans(13, .semibold)).foregroundStyle(T.warning)
                }
            }
            Card {
                HStack(spacing: T.s3) {
                    Button { note = hub.importPTZPilot() } label: { Label("Copy from PTZ Pilot", systemImage: "square.and.arrow.down") }
                        .buttonStyle(CueButton())
                        .help("Copies PTZ Pilot's controllers: which camera each drives, its sticks and its buttons. Replaces what's set up here.")
                    if let note { Text(note).font(.sans(12)).foregroundStyle(T.inkMuted).fixedSize(horizontal: false, vertical: true) }
                }
                if hub.pads.isEmpty {
                    Text("No controllers connected. Turn one on, or pair it in System Settings > Bluetooth (hold the pairing button until the light flashes).")
                        .font(.sans(13)).foregroundStyle(T.inkMuted)
                }
            }
            ForEach(ids, id: \.self) { PadCard(id: $0) }
        }
        .frame(maxWidth: 900, alignment: .leading)
    }
}

private struct PadCard: View {
    let id: String
    @EnvironmentObject var ptz: PTZController
    @EnvironmentObject var store: ConfigStore
    @ObservedObject private var hub = PadHub.shared

    private var cams: [PTZCamera] { ptz.cameras.filter { !$0.host.isEmpty } }
    @State private var nameDraft = ""

    var body: some View {
        let s = hub.setup(id)
        let pad = hub.pads.first { $0.id == id }
        Card(title: s.name + (id.hasSuffix("#0") ? "" : " (\(id.split(separator: "#").last ?? ""))")) {
            HStack(spacing: T.s2) {
                Text("Name").font(.sans(12, .semibold)).foregroundStyle(T.inkMuted)
                TextField(PadHub.shortName(s.name), text: $nameDraft)
                    .textFieldStyle(CueFieldStyle()).frame(width: 170)
                    .onSubmit { saveName() }
                    .help("What to call this controller on the camera badges. Press Return to save.")
                Text("Color").font(.sans(12, .semibold)).foregroundStyle(T.inkMuted)
                ColorPicker("", selection: Binding(get: { Color(hex: s.color) ?? T.accent }, set: { c in hub.edit(id) { $0.color = c.hex } }), supportsOpacity: false)
                    .labelsHidden().frame(width: 44)
                    .help("Its color on the camera badges, and on the controller's light bar (DualSense)")
                Spacer(minLength: 0)
            }
            .onAppear { nameDraft = s.label ?? "" }
            .onDisappear { saveName() }
            HStack(spacing: T.s2) {
                Circle().fill(pad != nil ? T.success : T.lineStrong).frame(width: 8, height: 8)
                Text(pad != nil ? "Connected" : "Not connected").font(.sans(12)).foregroundStyle(T.inkMuted).frame(width: 96, alignment: .leading)
                Text("Drives").font(.sans(12, .semibold)).foregroundStyle(T.inkMuted)
                MenuField(text: s.camerasOnly ? (hub.camera(for: id)?.name ?? "No camera") : (s.camera ?? (s.followLive ? "Camera on Live" : "Camera on Next")), width: 170) {
                    if !s.camerasOnly {
                        Button("Camera on Next") { hub.edit(id) { $0.camera = nil; $0.followLive = false } }
                        Button("Camera on Live") { hub.edit(id) { $0.camera = nil; $0.followLive = true } }
                        Divider()
                    }
                    ForEach(cams) { c in Button(c.name) { hub.edit(id) { $0.camera = c.name; $0.followLive = false } } }
                }
                .help("The camera this controller flies. Camera on Next: whatever is on Next (R1/L1 step through it). When you take that camera Live, the controller stays with it on Live until D-pad down or R1/L1 brings it back to Next. The controller's player lights show which camera (1 to 4).")
                Toggle(isOn: Binding(get: { s.camerasOnly }, set: { on in
                    // Two-person mode starts on the camera the controller is flying now.
                    let now = hub.camera(for: id)?.name
                    hub.edit(id) { $0.camerasOnly = on; $0.followLive = false; if on { $0.camera = now ?? $0.camera } else { $0.camera = nil } }
                })) { Text("Two-person mode").font(.sans(12, .semibold)) }
                    .toggleStyle(.switch).controlSize(.small)
                    .help("For a two-person setup: this controller only switches between the PTZ cameras and flies them. It never changes Next or Live, so the switcher stays with the other person. R1/L1 and D-pad left/right step through the cameras; Fade, Cut, Camera on Live and Back to Next buttons do nothing. Off: the controller follows and steps the switcher's Next.")
                Toggle(isOn: Binding(get: { s.multiviewMarker }, set: { on in hub.edit(id) { $0.multiviewMarker = on } })) {
                    Text("Show on multiview").font(.sans(12, .semibold))
                }
                .toggleStyle(.switch).controlSize(.small)
                .help("The camera this controller is flying gets \"(+)\" in front of its name on the switcher (\"\(PadHub.markedName("Camera 1"))\"), so its multiview shows which one it is. The real name comes back when the controller moves to another camera, disconnects, or Churchfront Video quits. It's the switcher's own input name, so ATEM Software Control and Companion show it too while it's there.")
                if let p = pad, !p.lastInput.isEmpty {
                    Text("Last: \(p.lastInput)").font(.sans(12)).foregroundStyle(T.inkSubtle).lineLimit(1)
                }
                Spacer(minLength: 0)
                if pad == nil { IconButton(icon: "trash", help: "Forget this controller's setup") { hub.forget(id) } }
            }

            HStack(spacing: T.s2) {
                Col("Stick", 190).help("Which stick or trigger")
                Col("Moves", 96).help("What it moves: pan (left and right), tilt (up and down), zoom, focus, or nothing")
                Col("Top speed", 170).help(Self.speedHelp)
                Col("Curve", 130).help(Self.curveHelp)
                Col("Dead zone", 130).help(Self.deadHelp)
                Col("Invert", 50).help("Turns the direction around")
                Image(systemName: "questionmark.circle").font(.system(size: 11)).foregroundStyle(T.inkSubtle)
                    .help("Hover over any heading or slider to see what it does.\n\nTop speed: \(Self.speedHelp)\n\nCurve: \(Self.curveHelp)\n\nDead zone: \(Self.deadHelp)")
            }
            ForEach(PadSetup.axisKeys, id: \.self) { k in axisRow(k, s.axes[k] ?? PadAxis()) }

            Rectangle().fill(T.line).frame(height: 1)
            HStack(spacing: T.s2) {
                Col("Buttons")
                Text("Presets: tap to go there, hold a second to save where the camera is now (the light bar flashes). They hold position only, so the camera's color stays as you set it.")
                    .font(.sans(11)).foregroundStyle(T.inkSubtle).fixedSize(horizontal: false, vertical: true)
            }
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: T.s2) {
                ForEach(PadSetup.buttonKeys, id: \.self) { k in buttonRow(k, s.buttons[k] ?? PadButton()) }
            }
        }
    }

    private func axisRow(_ k: String, _ a: PadAxis) -> some View {
        func set(_ f: @escaping (inout PadAxis) -> Void) { hub.edit(id) { s in var x = s.axes[k] ?? PadAxis(); f(&x); s.axes[k] = x } }
        let names: [PadAxis.Action: String] = [.none: "Nothing", .pan: "Pan", .tilt: "Tilt", .zoom: "Zoom", .focus: "Focus"]
        return HStack(spacing: T.s2) {
            Text(PadSetup.axisLabel(k)).font(.sans(12)).frame(width: 190, alignment: .leading)
            MenuField(text: names[a.action] ?? "", width: 96) {
                ForEach(PadAxis.Action.allCases, id: \.self) { act in Button(names[act] ?? act.rawValue) { set { $0.action = act } } }
            }
            slider(a.maxSpeed, 0.05...1, step: 0.05, width: 170, text: "\(Int((a.maxSpeed * 100).rounded()))%") { v in set { $0.maxSpeed = v } }
                .help(Self.speedHelp)
            slider(a.curve, 1...3, step: 0.25, width: 130, text: String(format: "%.2f", a.curve)) { v in set { $0.curve = v } }
                .help(Self.curveHelp)
            slider(a.deadzone, 0...0.3, step: 0.01, width: 130, text: String(format: "%.2f", a.deadzone)) { v in set { $0.deadzone = v } }
                .help(Self.deadHelp)
            Toggle("", isOn: Binding(get: { a.invert }, set: { v in set { $0.invert = v } }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden().frame(width: 50, alignment: .leading)
                .help("Turns the direction around")
        }
        .opacity(a.action == .none ? 0.6 : 1)
    }

    static let speedHelp = "How fast the camera goes with the stick pushed all the way, as a share of its fastest. 25% is good for slow, smooth moves on a live shot; raise it to get across the room quicker."
    static let curveHelp = "How the speed builds as you push. At 1 the speed grows evenly with the stick: halfway is half speed. At 2 halfway is only a quarter speed, so the first part of the push gives fine, slow adjustments and the speed comes on near the end. Higher is gentler near the middle."
    static let deadHelp = "How far the stick moves before the camera does. Raise it if a camera creeps when you let go of the stick; lower it if small pushes do nothing."

    private func saveName() {
        let v = nameDraft.trimmingCharacters(in: .whitespaces)
        if (hub.setup(id).label ?? "") != v { hub.edit(id) { $0.label = v.isEmpty ? nil : v } }
    }

    private func slider(_ v: Double, _ r: ClosedRange<Double>, step: Double, width: CGFloat, text: String, _ set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 4) {
            Slider(value: Binding(get: { v }, set: { set(($0 / step).rounded() * step) }), in: r).controlSize(.small)
            Text(text).font(.system(size: 11, design: .monospaced)).foregroundStyle(T.inkMuted).frame(width: 38, alignment: .trailing)
        }
        .frame(width: width)
    }

    private func buttonRow(_ k: String, _ b: PadButton) -> some View {
        func set(_ new: PadButton) { hub.edit(id) { $0.buttons[k] = new } }
        let shots = Array(Set(ptz.cameras.flatMap { $0.shots.filter { $0.kind == .position }.map(\.name) })).sorted()
        return HStack(spacing: T.s2) {
            Text(PadSetup.buttonLabel(k)).font(.sans(12)).frame(width: 150, alignment: .leading)
            MenuField(text: b.label, width: 200) {
                Button("Nothing") { set(PadButton()) }
                Menu("Preset (tap to go, hold to save)") {
                    ForEach(1...16, id: \.self) { n in Button("Preset \(n)") { set(PadButton(.slot, preset: n)) } }
                }
                Menu("Preset stored in the camera (also changes its color)") {
                    ForEach(1...16, id: \.self) { n in Button("Camera preset \(n)") { set(PadButton(.presetRecall, preset: n)) } }
                }
                if !shots.isEmpty {
                    Menu("Shot saved in Churchfront Video") {
                        ForEach(shots, id: \.self) { n in Button(n) { var x = PadButton(.shot); x.shot = n; set(x) } }
                    }
                }
                Menu("Switcher") {
                    Button("Next source onto Next") { set(PadButton(.nextToNext)) }
                    Button("Previous source onto Next") { set(PadButton(.previousToNext)) }
                    Divider()
                    Button("Fade (Next to Live)") { set(PadButton(.fade)) }
                    Button("Cut (Next to Live)") { set(PadButton(.cut)) }
                }
                Divider()
                Button("Home") { set(PadButton(.home)) }
                Button("Focus once") { set(PadButton(.onePushFocus)) }
                Button("Auto focus") { set(PadButton(.autoFocus)) }
                Divider()
                Button("Back to camera on Next") { set(PadButton(.toNext)) }
                Button("Camera on Live (press again for Next)") { set(PadButton(.liveCamera)) }
                Button("Previous camera") { set(PadButton(.previousCamera)) }
                Button("Next camera") { set(PadButton(.nextCamera)) }
                Menu("Drive a camera") {
                    ForEach(cams) { c in Button(c.name) { var x = PadButton(.camera); x.camera = c.name; set(x) } }
                }
            }
        }
    }
}

/// A small controller mark on a camera's picture or name: which game controller is flying
/// it, lit while the controller is moving it.
struct PadBadge: View {
    let camera: UUID?
    var named = true
    @ObservedObject private var hub = PadHub.shared

    var body: some View {
        if let camera, let tags = hub.driving[camera], !tags.isEmpty {
            let on = hub.active.contains(camera)
            let color = Color(hex: tags[0].color) ?? T.accent
            let names = tags.map(\.name)
            HStack(spacing: 4) {
                Image(systemName: "gamecontroller.fill").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(on ? .white : color)
                if named { Text(names.joined(separator: ", ")).font(.sans(11, .bold)).lineLimit(1).foregroundStyle(.white) }
            }
            .padding(.horizontal, named ? 7 : 5).frame(height: 20)
            .background(Capsule().fill(on ? color : Color.black.opacity(0.6)))
            .overlay(Capsule().stroke(color, lineWidth: 1.5))
            .help("\(names.joined(separator: " and ")) \(names.count == 1 ? "is" : "are") flying this camera")
        }
    }
}

extension Color {
    /// "#FF6A00" to a color; nil for anything else.
    init?(hex: String?) {
        guard let c = PadHub.rgb(hex) else { return nil }
        self.init(.sRGB, red: Double(c.0), green: Double(c.1), blue: Double(c.2))
    }

    /// As "#RRGGBB".
    var hex: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .white
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }
}

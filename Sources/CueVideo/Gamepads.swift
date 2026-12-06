import Foundation
import AppKit
import Combine
import GameController
import CueATEM

// Game controllers (Xbox, DualSense and anything else macOS's GameController framework
// knows) flying the PTZ cameras: proportional pan, tilt, zoom and focus, and buttons for
// presets, shots, home, focus and changing camera. After PTZ Pilot by Joseph Adams (MIT),
// whose settings can be copied in.
//
// Each controller drives its own camera: one picked in Setup, or whichever is on Next. Two
// controllers on one camera share it, the harder push winning on each axis. Moves go out
// only when they change; a held move is sent again every half second and every stop twice,
// so a lost packet can't leave a camera moving. Unplugging a controller, or it going out of
// range, stops what it was moving.

// MARK: - Setup (config.json, "controllers")

/// One stick axis (or the two triggers together): what it moves, and how it feels.
struct PadAxis: Codable, Equatable {
    enum Action: String, Codable, CaseIterable { case none, pan, tilt, zoom, focus }
    var action: Action = .none
    var invert = false
    /// How far the stick goes before anything moves, 0 to 0.5.
    var deadzone = 0.08
    /// The last bit of travel that already counts as all the way.
    var saturation = 0.03
    /// 1 is straight; higher is gentler near the middle, for fine moves on a live shot.
    var curve = 2.0
    /// Top speed with the stick all the way over, as a share of the camera's fastest (0 to 1).
    var maxSpeed = 1.0

    init(_ action: Action = .none, curve: Double = 2, maxSpeed: Double = 1) {
        self.action = action; self.curve = curve; self.maxSpeed = maxSpeed
    }

    private enum Keys: String, CodingKey { case action, invert, deadzone, saturation, curve, maxSpeed }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        action = (try? c.decodeIfPresent(Action.self, forKey: .action)) ?? .none
        invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
        deadzone = min(0.5, max(0, try c.decodeIfPresent(Double.self, forKey: .deadzone) ?? 0.08))
        saturation = min(0.3, max(0, try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0.03))
        curve = min(4, max(0.5, try c.decodeIfPresent(Double.self, forKey: .curve) ?? 2))
        maxSpeed = min(1, max(0, try c.decodeIfPresent(Double.self, forKey: .maxSpeed) ?? 1))
    }

    /// Stick position (-1 to 1) to speed (-maxSpeed to maxSpeed).
    func value(_ x: Double) -> Double {
        let a = abs(x)
        guard a > deadzone else { return 0 }
        let t = min(1, (a - deadzone) / max(0.01, 1 - deadzone - saturation))
        let v = pow(t, curve) * maxSpeed
        return (x < 0 ? -v : v) * (invert ? -1 : 1)
    }
}

/// What a button does when pressed.
struct PadButton: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case none, presetRecall, shot, home, onePushFocus, autoFocus, previousCamera, nextCamera, camera
        /// The switcher: the next or previous camera onto Next (the controller following Next
        /// flies it), and Fade or Cut to take Next to Live.
        case nextToNext, previousToNext, fade, cut
        /// Fly the camera on Live; pressed again, back to the camera on Next.
        case liveCamera
        /// Back to flying the camera on Next.
        case toNext
        /// A numbered preset saved in Churchfront Video, position only: tap to go there, hold
        /// a second to save where the camera is now.
        case slot
    }
    var type: Kind = .none
    /// presetRecall: the camera's own preset; slot: Churchfront Video's. Counted from 1.
    var preset: Int?
    /// camera: which camera this controller switches to, by name.
    var camera: String?
    /// shot: a shot saved in CueVideo, by name, on the controller's camera.
    var shot: String?

    init(_ type: Kind = .none, preset: Int? = nil) { self.type = type; self.preset = preset }

    private enum Keys: String, CodingKey { case type, preset, camera, shot }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        type = (try? c.decodeIfPresent(Kind.self, forKey: .type)) ?? .none
        preset = try c.decodeIfPresent(Int.self, forKey: .preset)
        camera = try c.decodeIfPresent(String.self, forKey: .camera)
        shot = try c.decodeIfPresent(String.self, forKey: .shot)
    }

    var label: String {
        switch type {
        case .none: return "Nothing"
        case .presetRecall: return "Preset \(preset ?? 1)"
        case .shot: return "Shot: \(shot ?? "?")"
        case .home: return "Home"
        case .onePushFocus: return "Focus once"
        case .autoFocus: return "Auto focus"
        case .previousCamera: return "Previous camera"
        case .nextCamera: return "Next camera"
        case .camera: return "Drive \(camera ?? "?")"
        case .nextToNext: return "Next camera onto Next"
        case .previousToNext: return "Previous camera onto Next"
        case .fade: return "Fade (Next to Live)"
        case .cut: return "Cut (Next to Live)"
        case .liveCamera: return "Camera on Live / Next"
        case .toNext: return "Back to camera on Next"
        case .slot: return "Preset \(preset ?? 1) (hold to save)"
        }
    }
}

/// One controller's setup, kept by its name ("DualSense Wireless Controller#0": the #0 is
/// which of several of the same kind).
struct PadSetup: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// The camera it drives, by name. Nil: whichever camera is on Next, or on Live with followLive.
    var camera: String?
    var followLive = false
    /// Two-person mode: this controller only flies cameras, switching between them itself,
    /// and never changes Next or Live (someone else runs the switcher).
    var camerasOnly = false
    /// Adds this controller's name to the label of the camera it flies, on the switcher's
    /// multiview ("Camera 1 [DualSense]").
    var multiviewMarker = false
    /// What to call it ("Austin's"), and its color ("#FF6A00") for its badge and light bar.
    var label: String?
    var color: String?
    var axes: [String: PadAxis] = [:]
    var buttons: [String: PadButton] = [:]

    init(id: String, name: String) { self.id = id; self.name = name }

    private enum Keys: String, CodingKey { case id, name, camera, followLive, camerasOnly, multiviewMarker, label, color, axes, buttons }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Controller"
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? "\(name)#0"
        camera = try c.decodeIfPresent(String.self, forKey: .camera)
        followLive = try c.decodeIfPresent(Bool.self, forKey: .followLive) ?? false
        camerasOnly = try c.decodeIfPresent(Bool.self, forKey: .camerasOnly) ?? false
        multiviewMarker = try c.decodeIfPresent(Bool.self, forKey: .multiviewMarker) ?? false
        label = try c.decodeIfPresent(String.self, forKey: .label)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        axes = try c.decodeIfPresent([String: PadAxis].self, forKey: .axes) ?? [:]
        buttons = try c.decodeIfPresent([String: PadButton].self, forKey: .buttons) ?? [:]
    }

    static let axisKeys = ["leftX", "leftY", "rightX", "rightY", "triggers"]
    static let buttonKeys = ["south", "east", "west", "north", "lb", "rb", "up", "down", "left", "right", "start", "select", "ls", "rs"]

    static func axisLabel(_ k: String) -> String {
        ["leftX": "Left stick, left and right", "leftY": "Left stick, up and down", "rightX": "Right stick, left and right",
         "rightY": "Right stick, up and down", "triggers": "Triggers (right in, left out)"][k] ?? k
    }
    static func buttonLabel(_ k: String) -> String {
        ["south": "A / Cross", "east": "B / Circle", "west": "X / Square", "north": "Y / Triangle",
         "lb": "Left bumper / L1", "rb": "Right bumper / R1", "up": "D-pad up", "down": "D-pad down",
         "left": "D-pad left", "right": "D-pad right", "start": "Menu / Options", "select": "View / Create",
         "ls": "Left stick press", "rs": "Right stick press"][k] ?? k
    }

    /// For a controller with nothing saved: like PTZ Pilot's starting layout, a little gentle
    /// for live shots. Left stick pans and tilts, triggers zoom, the bumpers put the next or
    /// previous source on Next, D-pad down comes back to Next, the face buttons are presets 1
    /// to 4 (tap to go, hold to save), Menu is home, View focuses once.
    static func standard(id: String, name: String) -> PadSetup {
        var s = PadSetup(id: id, name: name)
        s.axes = ["leftX": PadAxis(.pan, curve: 2, maxSpeed: 0.5), "leftY": PadAxis(.tilt, curve: 2, maxSpeed: 0.4),
                  "rightX": PadAxis(), "rightY": PadAxis(), "triggers": PadAxis(.zoom, curve: 1.5, maxSpeed: 0.6)]
        s.buttons = ["lb": PadButton(.previousToNext), "rb": PadButton(.nextToNext),
                     "left": PadButton(.previousToNext), "right": PadButton(.nextToNext), "down": PadButton(.toNext),
                     "south": PadButton(.slot, preset: 1), "east": PadButton(.slot, preset: 2),
                     "west": PadButton(.slot, preset: 3), "north": PadButton(.slot, preset: 4),
                     "start": PadButton(.home), "select": PadButton(.onePushFocus)]
        return s
    }

    /// Its own name if it has one, else the short form of the model ("DualSense").
    var displayName: String {
        if let l = label?.trimmingCharacters(in: .whitespaces), !l.isEmpty { return l }
        return PadHub.shortName(name)
    }

    /// The first word of the name, lowercased ("xbox", "dualsense"): a saved setup for one
    /// Xbox pad fits another.
    var family: String { name.split(separator: " ").first.map { $0.lowercased() } ?? "" }
}

// MARK: - Running

final class PadHub: ObservableObject {
    static let shared = PadHub()

    struct Pad: Identifiable, Equatable {
        let id: String
        let name: String
        /// The last thing pressed or pushed, for finding which is which in Setup.
        var lastInput = ""
    }
    /// The controllers connected now, in the order they arrived.
    @Published private(set) var pads: [Pad] = []
    /// Whether PTZ Pilot is open too: both would fly the cameras from the same sticks.
    @Published private(set) var ptzPilotRunning = false
    /// Which connected controllers fly each camera now, by name and color, for the badge on
    /// that camera's picture.
    struct Tag: Equatable { let name: String; let color: String? }
    @Published private(set) var driving: [UUID: [Tag]] = [:]
    /// Cameras a controller is moving right now, so the badge can light up.
    @Published private(set) var active: Set<UUID> = []

    private struct Motion: Equatable {
        var pan = 0.0, tilt = 0.0, zoom = 0.0, focus = 0.0
        var moving: Bool { pan != 0 || tilt != 0 || zoom != 0 || focus != 0 }
    }
    private var controllers: [String: GCController] = [:]
    /// What each controller's sticks ask of its camera now.
    private var wants: [String: Motion] = [:]
    private var held: [String: Set<String>] = [:]
    /// Preset buttons being held, for hold-to-save: when each went down, and whether the
    /// hold already saved (so letting go doesn't also recall).
    private var holding: [String: (since: Date, saved: Bool)] = [:]
    /// Next and Live as last seen, to notice a take.
    private var lastNext: Int?, lastLive: Int?
    /// What each camera was last sent.
    private var sent: [UUID: Motion] = [:]
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()
    private var started = false

    private var booth: Booth { Booth.shared }
    private var ptz: PTZController { booth.ptz }
    private var store: ConfigStore { booth.store }

    func start() {
        guard !started else { return }
        started = true
        // Controllers keep working while ProPresenter or another app is in front.
        GCController.shouldMonitorBackgroundEvents = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.add(c) }
        }
        nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.remove(c) }
        }
        GCController.controllers().forEach(add)
        GCController.startWirelessControllerDiscovery {}
        // A controller following Next moves to the new camera when Next changes; the old one stops.
        ptz.$selected.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.apply(); self?.refreshLights() }.store(in: &bag)
        // Next or Live changing moves a controller that follows them to the new camera.
        // (The input count too: when the switcher connects, marked names are checked and put right.)
        booth.atem.$state.map { [weak self] s -> [Int?] in let me = self?.booth.me ?? 0; return [s.preview[me], s.program[me], s.inputs.count] }
            .removeDuplicates()
            .receive(on: RunLoop.main).sink { [weak self] v in self?.switcherChanged(next: v[0], live: v[1]) }.store(in: &bag)
        store.$config.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshLights() }.store(in: &bag)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.checkPTZPilot() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.checkPTZPilot() }
        checkPTZPilot()
        if store.config.controllers.isEmpty, !store.readOnly, FileManager.default.fileExists(atPath: Self.ptzPilotFile.path) {
            _ = importPTZPilot()
        }
    }

    /// When what was on Next is taken to Live, a controller that was flying it stays with it
    /// on Live (rather than jumping to the new Next) until it's sent back to Next.
    private func switcherChanged(next: Int?, live: Int?) {
        defer { lastNext = next; lastLive = live; apply(); refreshLights() }
        guard let was = lastNext, live == was, live != lastLive else { return }
        for pad in pads {
            let s = setup(pad.id)
            guard s.camera == nil, !s.followLive, !s.camerasOnly else { continue }
            edit(pad.id) { $0.followLive = true }
        }
    }

    private func checkPTZPilot() {
        let on = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "dev.josephadams.ptz-pilot" }
        if on != ptzPilotRunning { ptzPilotRunning = on }
    }

    // MARK: Controllers coming and going

    private func add(_ c: GCController) {
        guard let gp = c.extendedGamepad, !controllers.values.contains(where: { $0 === c }) else { return }
        let name = c.vendorName ?? c.productCategory
        var n = 0
        while controllers["\(name)#\(n)"] != nil { n += 1 }
        let id = "\(name)#\(n)"
        controllers[id] = c
        pads.append(Pad(id: id, name: name))
        c.handlerQueue = .main
        gp.valueChangedHandler = { [weak self] gp, element in self?.input(id, gp, element) }
        refreshLights()
    }

    private func remove(_ c: GCController) {
        guard let id = controllers.first(where: { $0.value === c })?.key else { return }
        controllers[id] = nil
        pads.removeAll { $0.id == id }
        held[id] = nil
        wants[id] = nil
        apply()  // stops whatever it was moving
        refreshLights()
    }

    // MARK: Setup

    /// This controller's setup: its own, else one saved for the same kind of controller that
    /// isn't in use, else the standard one.
    func setup(_ id: String) -> PadSetup {
        let saved = store.config.controllers
        if let s = saved.first(where: { $0.id == id }) { return s }
        let name = pads.first { $0.id == id }?.name ?? String(id.split(separator: "#").first ?? "")
        let taken = Set(pads.map(\.id))
        let family = PadSetup(id: id, name: name).family
        if let s = saved.first(where: { $0.name == name && !taken.contains($0.id) }) ?? saved.first(where: { $0.family == family && !taken.contains($0.id) }) {
            var s = s; s.id = id; s.name = name
            return s
        }
        return .standard(id: id, name: name)
    }

    /// Change a controller's setup (saving it under this controller's name).
    func edit(_ id: String, _ change: (inout PadSetup) -> Void) {
        var s = setup(id)
        change(&s)
        store.update { c in
            if let i = c.controllers.firstIndex(where: { $0.id == id }) { c.controllers[i] = s } else { c.controllers.append(s) }
        }
    }

    func forget(_ id: String) { store.update { $0.controllers.removeAll { $0.id == id } } }

    /// The camera a controller drives now: its own, or the one on Live or on Next.
    func camera(for id: String) -> PTZCamera? {
        let s = setup(id)
        if let name = s.camera {
            return ptz.cameras.first { $0.name.caseInsensitiveCompare(name) == .orderedSame && !$0.host.isEmpty }
        }
        // Two-person mode never follows the switcher: with no camera picked, the first one.
        if s.camerasOnly { return ptz.cameras.first { !$0.host.isEmpty } }
        if s.followLive {
            let live = booth.atem.state.program[booth.me]
            return ptz.cameras.first { $0.atemInput == live && $0.atemInput != nil && !$0.host.isEmpty }
        }
        // Next isn't a PTZ camera (Floor Camera, graphics): nothing to fly. Only without a
        // switcher at all does it fall back to the camera picked in the app.
        if booth.atem.state.preview[booth.me] != nil { return booth.cameraOnNext }
        return ptz.current
    }

    /// "Camera 2", "Camera on Live" or "Camera on Next", for Setup and Claude.
    func follows(_ id: String) -> String {
        let s = setup(id)
        if s.camerasOnly { return camera(for: id)?.name ?? "none" }
        return s.camera ?? (s.followLive ? "live" : "next")
    }

    /// The camera's number lights up on the controller (player 1 to 4) and its own color on
    /// its light bar, where it has them.
    private func refreshLights() {
        let cams = ptz.cameras.filter { !$0.host.isEmpty }
        var map: [UUID: [Tag]] = [:]
        for pad in pads {
            guard let c = controllers[pad.id] else { continue }
            let s = setup(pad.id)
            let cam = camera(for: pad.id)
            let i = cam.flatMap { cam in cams.firstIndex { $0.id == cam.id } } ?? -1
            c.playerIndex = (0...3).contains(i) ? GCControllerPlayerIndex(rawValue: i) ?? .indexUnset : .indexUnset
            if let rgb = Self.rgb(s.color), let light = c.light {
                light.color = GCColor(red: rgb.0, green: rgb.1, blue: rgb.2)
            }
            if let cam { map[cam.id, default: []].append(Tag(name: s.displayName, color: s.color)) }
        }
        if map != driving { driving = map }
        refreshMarkers()
    }

    // MARK: Multiview marker

    /// The switcher's own names for inputs CueVideo has marked, kept on this Mac so they can
    /// be put back even after a crash.
    private static let originalsKey = "multiviewOriginalNames"
    private var originals: [Int: String] {
        get { (UserDefaults.standard.dictionary(forKey: Self.originalsKey) as? [String: String] ?? [:])
                .reduce(into: [:]) { d, kv in if let i = Int(kv.key) { d[i] = kv.value } } }
        set { UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: newValue.map { ("\($0.key)", $0.value) }), forKey: Self.originalsKey) }
    }

    /// The camera each marking controller flies gets its name in the switcher's label for that
    /// input, which the multiview shows; every other input marked before gets its own name back.
    private func refreshMarkers() {
        let s = booth.atem.state
        guard !s.inputs.isEmpty, !store.readOnly else { return }  // not connected yet
        var who: [Int: [String]] = [:]
        for pad in pads {
            let p = setup(pad.id)
            guard p.multiviewMarker, let input = camera(for: pad.id)?.atemInput else { continue }
            who[input, default: []].append(p.displayName)
        }
        var orig = originals
        for (input, name) in orig where who[input] == nil {
            if s.inputs[input]?.long != name { booth.atem.setInputName(input, long: name) }
            orig[input] = nil
        }
        for (input, names) in who {
            guard let current = s.inputs[input]?.long else { continue }
            let base = orig[input] ?? current
            orig[input] = base
            let label = Self.markedName(base, names.joined(separator: "+"))
            if current != label { booth.atem.setInputName(input, long: label) }
        }
        if orig != originals { originals = orig }
    }

    /// "Camera 1" and "DualSense" make "Camera 1 [DualSense]", within the switcher's 20 characters.
    static func markedName(_ base: String, _ who: String) -> String {
        let tag = " [" + String(who.prefix(14)) + "]"
        return String((String(base.prefix(max(0, 20 - tag.count))) + tag).prefix(20))
    }

    /// Puts back every name CueVideo changed (CueVideo quitting).
    func restoreMarkers() {
        for (input, name) in originals { booth.atem.setInputName(input, long: name) }
        originals = [:]
    }

    /// "#FF6A00" as red, green and blue from 0 to 1.
    static func rgb(_ hex: String?) -> (Float, Float, Float)? {
        guard var h = hex?.trimmingCharacters(in: .whitespaces), !h.isEmpty else { return nil }
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return (Float((v >> 16) & 0xFF) / 255, Float((v >> 8) & 0xFF) / 255, Float(v & 0xFF) / 255)
    }

    /// A quick white flash on the light bar, then back to the controller's color: a preset was saved.
    private func flash(_ id: String) {
        guard let light = controllers[id]?.light else { return }
        light.color = GCColor(red: 1, green: 1, blue: 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            light.color = GCColor(red: 0, green: 0, blue: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                light.color = GCColor(red: 1, green: 1, blue: 1)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self?.refreshLights() }
            }
            _ = self
        }
    }

    /// "DualSense Wireless Controller" is "DualSense"; "Xbox Wireless Controller" is "Xbox".
    static func shortName(_ name: String) -> String { name.split(separator: " ").first.map(String.init) ?? name }

    // MARK: Input

    private func input(_ id: String, _ gp: GCExtendedGamepad, _ element: GCControllerElement) {
        let s = setup(id)
        // Buttons: act on the press, not the release.
        let buttons: [(String, GCControllerButtonInput?)] = [
            ("south", gp.buttonA), ("east", gp.buttonB), ("west", gp.buttonX), ("north", gp.buttonY),
            ("lb", gp.leftShoulder), ("rb", gp.rightShoulder), ("start", gp.buttonMenu), ("select", gp.buttonOptions),
            ("ls", gp.leftThumbstickButton), ("rs", gp.rightThumbstickButton),
            ("up", gp.dpad.up), ("down", gp.dpad.down), ("left", gp.dpad.left), ("right", gp.dpad.right),
        ]
        var now = Set<String>()
        for (k, b) in buttons where b?.isPressed == true { now.insert(k) }
        let was = held[id] ?? []
        held[id] = now
        for k in now.subtracting(was) {
            note(id, PadSetup.buttonLabel(k))
            let b = s.buttons[k] ?? PadButton()
            if b.type == .slot { holdStart(id, k, b) } else { press(id, b) }
        }
        for k in was.subtracting(now) {
            let b = s.buttons[k] ?? PadButton()
            if b.type == .slot { holdEnd(id, k, b) }
        }

        // Sticks and triggers.
        let raw: [String: Double] = [
            "leftX": Double(gp.leftThumbstick.xAxis.value), "leftY": Double(gp.leftThumbstick.yAxis.value),
            "rightX": Double(gp.rightThumbstick.xAxis.value), "rightY": Double(gp.rightThumbstick.yAxis.value),
            "triggers": Double(gp.rightTrigger.value - gp.leftTrigger.value),
        ]
        var m = Motion()
        for (k, x) in raw {
            let axis = s.axes[k] ?? PadAxis()
            if abs(x) > 0.5 { note(id, PadSetup.axisLabel(k)) }
            let v = axis.value(x)
            switch axis.action {
            case .pan: if abs(v) > abs(m.pan) { m.pan = v }
            case .tilt: if abs(v) > abs(m.tilt) { m.tilt = v }
            case .zoom: if abs(v) > abs(m.zoom) { m.zoom = v }
            case .focus: if abs(v) > abs(m.focus) { m.focus = v }
            case .none: break
            }
        }
        if wants[id] != m { wants[id] = m; apply() }
    }

    // A preset button: tap to go, hold a second to save.
    private func holdStart(_ id: String, _ key: String, _ b: PadButton) {
        let k = id + "|" + key
        let at = Date()
        holding[k] = (at, false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, let h = self.holding[k], h.since == at, !h.saved, self.held[id]?.contains(key) == true,
                  let cam = self.camera(for: id) else { return }
            self.holding[k] = (at, true)
            let n = max(1, b.preset ?? 1)
            self.ptz.saveSlot(n, camera: cam.id) { ok in
                if ok { self.flash(id); self.note(id, "Saved preset \(n) on \(cam.name)") }
                else { self.note(id, "Couldn't save preset \(n): \(cam.name) didn't say where it is") }
            }
        }
    }

    private func holdEnd(_ id: String, _ key: String, _ b: PadButton) {
        let k = id + "|" + key
        guard let h = holding.removeValue(forKey: k), !h.saved, let cam = camera(for: id) else { return }
        let n = max(1, b.preset ?? 1)
        if let shot = ptz.slotShot(n, camera: cam.id) { ptz.go(to: shot, camera: cam.id) }
        else { note(id, "Preset \(n) isn't saved on \(cam.name) yet: hold the button to save it") }
    }

    private func note(_ id: String, _ what: String) {
        guard let i = pads.firstIndex(where: { $0.id == id }), pads[i].lastInput != what else { return }
        pads[i].lastInput = what
    }

    private func press(_ id: String, _ b: PadButton) {
        var b = b
        if setup(id).camerasOnly {
            // Two-person mode: the other person runs the switcher. Stepping Next steps this
            // controller's own camera instead; taking, Live and Next buttons do nothing.
            switch b.type {
            case .nextToNext: b = PadButton(.nextCamera)
            case .previousToNext: b = PadButton(.previousCamera)
            case .fade, .cut, .toNext, .liveCamera:
                note(id, "Two-person mode: \(b.label) is off (the switcher is the other person's)")
                return
            default: break
            }
        }
        // The switcher. Fade and Cut take what's on Next to Live, as the Fade and Cut buttons do.
        switch b.type {
        case .fade: booth.atem.auto(me: booth.me); return
        case .cut: booth.atem.cut(me: booth.me); return
        case .nextToNext, .previousToNext: stepNext(id, by: b.type == .nextToNext ? 1 : -1); return
        case .toNext:
            edit(id) { $0.camera = nil; $0.followLive = false }
            apply(); refreshLights()
            return
        case .liveCamera:
            // To the camera on Live, or, if already there, back to Next.
            let toLive = !(setup(id).followLive && setup(id).camera == nil)
            edit(id) { $0.camera = nil; $0.followLive = toLive }
            apply(); refreshLights()
            return
        default: break
        }
        guard let cam = camera(for: id) else { return }
        switch b.type {
        case .none, .fade, .cut, .nextToNext, .previousToNext, .liveCamera, .toNext, .slot: break
        case .presetRecall: ptz.recall(max(1, b.preset ?? 1), camera: cam.id)
        case .shot:
            if let name = b.shot, let shot = cam.shots.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                ptz.go(to: shot, camera: cam.id)
            }
        case .home: ptz.home(camera: cam.id)
        case .onePushFocus:
            // Focus once, then hold there: manual focus, then the one-push trigger.
            ptz.autoFocus(false, camera: cam.id)
            ptz.focusOnce(camera: cam.id)
        case .autoFocus: ptz.autoFocus(true, camera: cam.id)
        case .previousCamera, .nextCamera:
            let cams = ptz.cameras.filter { !$0.host.isEmpty }
            guard !cams.isEmpty else { return }
            let i = cams.firstIndex { $0.id == cam.id } ?? 0
            let j = (i + (b.type == .nextCamera ? 1 : -1) + cams.count) % cams.count
            let to = cams[j].name
            edit(id) { $0.camera = to; $0.followLive = false }
            apply(); refreshLights()
        case .camera:
            guard let name = b.camera else { return }
            edit(id) { $0.camera = name; $0.followLive = false }
            apply(); refreshLights()
        }
    }

    /// Puts the next (or previous) source of the operator's source row on Next (every camera
    /// until the row is set up), skipping what's on Live, and has this controller follow Next
    /// so it flies that camera. Sources that aren't PTZ cameras, such as a floor camera, come
    /// up too; the controller has nothing to fly while one is on Next.
    private func stepNext(_ id: String, by step: Int) {
        let s = booth.atem.state, me = booth.me
        let live = s.program[me]
        let order = store.volunteerSources(s).map(\.input)
        guard !order.isEmpty else { return }
        let pickable = order.count > 1 ? order.filter { $0 != live } : order
        guard !pickable.isEmpty else { return }
        // Step from what's on Next, or, if that isn't in the row, from the end it would come in from.
        var i = order.firstIndex { $0 == s.preview[me] } ?? (step > 0 ? -1 : order.count)
        for _ in 0..<order.count {
            i = (i + step + order.count) % order.count
            if pickable.contains(order[i]) {
                booth.atem.setPreview(order[i], me: me)
                ptz.follow(atemInput: order[i])
                break
            }
        }
        let mine = setup(id)
        if mine.camera != nil || mine.followLive { edit(id) { $0.camera = nil; $0.followLive = false } }
    }

    // MARK: Output

    /// Works out what each camera should be doing from every controller, and sends what changed.
    private func apply() {
        var target: [UUID: Motion] = [:]
        for (id, m) in wants where m.moving {
            guard let cam = camera(for: id) else { continue }
            var t = target[cam.id] ?? Motion()
            // Two controllers on one camera: the harder push wins, axis by axis.
            if abs(m.pan) > abs(t.pan) { t.pan = m.pan }
            if abs(m.tilt) > abs(t.tilt) { t.tilt = m.tilt }
            if abs(m.zoom) > abs(t.zoom) { t.zoom = m.zoom }
            if abs(m.focus) > abs(t.focus) { t.focus = m.focus }
            target[cam.id] = t
        }
        for cam in Set(sent.keys).union(target.keys) {
            let new = quantized(target[cam] ?? Motion())
            let old = sent[cam] ?? Motion()
            guard new != old else { continue }
            if new.pan != old.pan || new.tilt != old.tilt {
                ptz.padDrive(camera: cam, pan: new.pan, tilt: new.tilt)
                if new.pan == 0 && new.tilt == 0 { stopAgain(cam) { $0.pan == 0 && $0.tilt == 0 } send: { self.ptz.padDrive(camera: cam, pan: 0, tilt: 0) } }
            }
            if new.zoom != old.zoom {
                ptz.padZoom(camera: cam, new.zoom)
                if new.zoom == 0 { stopAgain(cam) { $0.zoom == 0 } send: { self.ptz.padZoom(camera: cam, 0) } }
            }
            if new.focus != old.focus {
                ptz.padFocus(camera: cam, new.focus)
                if new.focus == 0 { stopAgain(cam) { $0.focus == 0 } send: { self.ptz.padFocus(camera: cam, 0) } }
            }
            sent[cam] = new.moving ? new : nil
        }
        let now = Set(sent.keys)
        if now != active { active = now }
    }

    /// Speeds in steps of 1/64, so a stick wobbling within one of the camera's speed steps
    /// doesn't send the same move again and again.
    private func quantized(_ m: Motion) -> Motion {
        func q(_ v: Double) -> Double { (v * 64).rounded() / 64 }
        return Motion(pan: q(m.pan), tilt: q(m.tilt), zoom: q(m.zoom), focus: q(m.focus))
    }

    /// Every stop goes out twice, a tenth of a second apart, unless the camera is moving again.
    private func stopAgain(_ cam: UUID, still: @escaping (Motion) -> Bool, send: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, still(self.sent[cam] ?? Motion()) else { return }
            send()
        }
    }

    /// A held move goes out again every half second, so one lost packet can't stop it short
    /// or, worse, leave a stop unheard.
    private func tick() {
        for (cam, m) in sent where m.moving {
            if m.pan != 0 || m.tilt != 0 { ptz.padDrive(camera: cam, pan: m.pan, tilt: m.tilt) }
            if m.zoom != 0 { ptz.padZoom(camera: cam, m.zoom) }
            if m.focus != 0 { ptz.padFocus(camera: cam, m.focus) }
        }
    }

    /// Stops everything the controllers are moving (CueVideo quitting).
    func stopAll() {
        wants.removeAll()
        apply()
        restoreMarkers()
    }

    // MARK: PTZ Pilot

    static var ptzPilotFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PTZ Pilot/settings.json")
    }

    /// Copies PTZ Pilot's controller setups: which camera each drives (matched by address,
    /// then by name), its axes and its buttons. Replaces the controllers set up here.
    /// Says what it did, or why it couldn't.
    @discardableResult
    func importPTZPilot() -> String {
        guard let data = try? Data(contentsOf: Self.ptzPilotFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "No PTZ Pilot settings found on this Mac."
        }
        let theirCams = (root["cameras"] as? [[String: Any]]) ?? []
        var out: [PadSetup] = []
        for c in (root["controllers"] as? [[String: Any]]) ?? [] where (c["kind"] as? String ?? "gamepad") == "gamepad" {
            let name = c["name"] as? String ?? "Controller"
            let index = (c["id"] as? String)?.split(separator: "#").last.flatMap { Int($0) } ?? 0
            var s = PadSetup(id: "\(name)#\(index)", name: name)
            if let camId = c["cameraId"] as? String, let theirs = theirCams.first(where: { $0["id"] as? String == camId }) {
                let host = theirs["host"] as? String ?? ""
                let theirName = theirs["name"] as? String ?? ""
                s.camera = (ptz.cameras.first { !host.isEmpty && $0.host == host } ?? ptz.cameras.first { $0.name == theirName })?.name
            }
            for (k, v) in (c["axes"] as? [String: [String: Any]]) ?? [:] where PadSetup.axisKeys.contains(k) {
                var a = PadAxis(PadAxis.Action(rawValue: v["action"] as? String ?? "") ?? .none)
                a.invert = v["invert"] as? Bool ?? false
                a.deadzone = min(0.5, max(0, (v["deadzone"] as? NSNumber)?.doubleValue ?? 0.08))
                a.saturation = min(0.3, max(0, (v["saturation"] as? NSNumber)?.doubleValue ?? 0.03))
                a.curve = min(4, max(0.5, (v["curve"] as? NSNumber)?.doubleValue ?? 2))
                a.maxSpeed = min(1, max(0, (v["maxSpeed"] as? NSNumber)?.doubleValue ?? 1))
                s.axes[k] = a
            }
            for (k, v) in (c["buttons"] as? [String: [String: Any]]) ?? [:] where PadSetup.buttonKeys.contains(k) {
                var b = PadButton(PadButton.Kind(rawValue: v["type"] as? String ?? "") ?? .none)
                // PTZ Pilot counts presets from 0 in its settings (shown as 1 to 4); CueVideo from 1.
                if b.type == .presetRecall { b.preset = ((v["preset"] as? NSNumber)?.intValue ?? 0) + 1 }
                s.buttons[k] = b
            }
            out.append(s)
        }
        guard !out.isEmpty else { return "PTZ Pilot has no game controllers set up." }
        store.update { $0.controllers = out }
        apply(); refreshLights()
        return "Copied \(out.count) controller\(out.count == 1 ? "" : "s") from PTZ Pilot: " + out.map { "\($0.name) driving \($0.camera ?? "the camera on Next")" }.joined(separator: ", ") + "."
    }
}

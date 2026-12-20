import SwiftUI
import AppKit
import CueATEM

/// Which cameras show their tracking area on their pictures. Shown only while someone is
/// setting it up, so it never clutters the pictures during a service. Not saved.
final class TrackAreaEditor: ObservableObject {
    static let shared = TrackAreaEditor()
    @Published private(set) var showing: Set<UUID> = []
    private init() {}

    func isShowing(_ id: UUID) -> Bool { showing.contains(id) }
    func toggle(_ id: UUID) { if showing.contains(id) { showing.remove(id) } else { showing.insert(id) } }
    func hide(_ id: UUID) { showing.remove(id) }
}

extension PTZController {
    /// Sets a camera's tracking area. The whole picture is saved as no area at all, so the
    /// config file only mentions it for cameras where it was narrowed.
    func setTrackArea(_ area: TrackArea, camera id: UUID) {
        guard let i = cameras.firstIndex(where: { $0.id == id }) else { return }
        let a = area.clamped()
        let new: TrackArea? = a.isFull ? nil : a
        if cameras[i].trackArea != new { cameras[i].trackArea = new }
    }
}

/// A camera's tracking area laid over its picture: the picture outside it dimmed, an outline,
/// and, when there's room, a handle on each edge to drag it. `box` is where the picture sits in
/// this view (it's letterboxed in its frame).
struct TrackAreaOverlay: View {
    let camera: UUID
    let box: CGRect
    @ObservedObject private var ptz = Booth.shared.ptz
    @ObservedObject private var editor = TrackAreaEditor.shared
    /// The area while an edge is being dragged; saved when the drag ends.
    @State private var draft: TrackArea?

    enum Edge: CaseIterable { case left, right, top, bottom }

    /// Handles only on pictures big enough to aim at; small tiles just show the area.
    private var editable: Bool { box.width >= 260 && box.height >= 140 }
    private var saved: TrackArea { ptz.cameras.first { $0.id == camera }?.area ?? .full }
    private var area: TrackArea { draft ?? saved }

    var body: some View {
        let r = frame(area)
        ZStack(alignment: .topLeading) {
            // Outside the area, dimmed.
            Path { p in p.addRect(box); p.addRect(r) }
                .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
            Rectangle().stroke(T.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .frame(width: r.width, height: r.height)
                .position(x: r.midX, y: r.midY)
                .allowsHitTesting(false)
            if editable {
                ForEach(Edge.allCases, id: \.self) { e in handle(e, r) }
                caption(r)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(name: TrackAreaOverlay.space)
    }

    /// The area in this view's coordinates.
    private func frame(_ a: TrackArea) -> CGRect {
        let n = a.rect
        return CGRect(x: box.minX + n.minX * box.width, y: box.minY + n.minY * box.height,
                      width: n.width * box.width, height: n.height * box.height)
    }

    /// A bar along one edge, with a grip in its middle. Dragging it moves that edge only.
    private func handle(_ e: Edge, _ r: CGRect) -> some View {
        let across = e == .left || e == .right
        let grab: CGFloat = 18
        let at: CGPoint = {
            switch e {
            case .left: return CGPoint(x: r.minX, y: r.midY)
            case .right: return CGPoint(x: r.maxX, y: r.midY)
            case .top: return CGPoint(x: r.midX, y: r.minY)
            case .bottom: return CGPoint(x: r.midX, y: r.maxY)
            }
        }()
        return ZStack {
            Rectangle().fill(Color.white.opacity(0.001))  // the part that takes the drag
            Capsule().fill(T.accent)
                .frame(width: across ? 6 : 36, height: across ? 36 : 6)
                .overlay(Capsule().stroke(Color.black.opacity(0.5), lineWidth: 1))
        }
        .frame(width: across ? grab : max(grab, r.width), height: across ? max(grab, r.height) : grab)
        .contentShape(Rectangle())
        .position(at)
        .onHover { inside in
            if inside { (across ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(TrackAreaOverlay.space))
                .onChanged { g in draft = moved(e, to: g.location, from: draft ?? saved) }
                .onEnded { g in
                    let a = moved(e, to: g.location, from: draft ?? saved)
                    draft = nil
                    ptz.setTrackArea(a, camera: camera)
                }
        )
        .help(help(e))
    }

    /// The area with one edge moved to a point in this view. The edge stops at the picture's
    /// edge and short of the opposite one, so the area keeps a usable size.
    private func moved(_ e: Edge, to p: CGPoint, from a: TrackArea) -> TrackArea {
        guard box.width > 0, box.height > 0 else { return a }
        let x = Double((p.x - box.minX) / box.width), y = Double((p.y - box.minY) / box.height)
        let most = 1 - TrackArea.minSize
        var n = a
        switch e {
        case .left: n.left = min(max(0, x), most - a.right)
        case .right: n.right = min(max(0, 1 - x), most - a.left)
        case .top: n.top = min(max(0, y), most - a.bottom)
        case .bottom: n.bottom = min(max(0, 1 - y), most - a.top)
        }
        // Within a hair of the picture's edge counts as on it, so the whole picture is easy to get back.
        if n.left < 0.01 { n.left = 0 }
        if n.right < 0.01 { n.right = 0 }
        if n.top < 0.01 { n.top = 0 }
        if n.bottom < 0.01 { n.bottom = 0 }
        return n
    }

    private func help(_ e: Edge) -> String {
        let side = ["left", "right", "top", "bottom"][Edge.allCases.firstIndex(of: e)!]
        return "Drag to move the \(side) edge of the tracking area. Tracking only follows someone inside it."
    }

    /// What this is, the margins, and buttons to reset it or stop showing it.
    private func caption(_ r: CGRect) -> some View {
        let a = area
        let pct = { (v: Double) in "\(Int((v * 100).rounded()))%" }
        return HStack(spacing: 8) {
            Text("Tracking area").font(.sans(11, .bold))
            Text(a.isFull ? "whole picture" : "L \(pct(a.left))  R \(pct(a.right))  T \(pct(a.top))  B \(pct(a.bottom))")
                .font(.system(size: 10, design: .monospaced))
            if !a.isFull {
                Button("Reset") { draft = nil; ptz.setTrackArea(.full, camera: camera) }
                    .buttonStyle(.plain).font(.sans(11, .semibold)).foregroundStyle(T.accent)
                    .help("Track anywhere in the picture again")
            }
            Button("Done") { editor.hide(camera) }
                .buttonStyle(.plain).font(.sans(11, .semibold)).foregroundStyle(T.accent)
                .help("Hide the tracking area (it stays set)")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10).frame(height: 24)
        .background(Capsule().fill(Color.black.opacity(0.7)))
        .fixedSize()
        .position(x: box.midX, y: box.maxY - 22)
    }

    /// The coordinate space handles are dragged in: the view the overlay fills.
    static let space = "trackArea"
}

/// Shows or hides a camera's tracking area on its pictures, for dragging its edges. Says when
/// an area is set, since it changes who tracking will follow.
struct TrackAreaButton: View {
    let camera: PTZCamera
    @ObservedObject private var editor = TrackAreaEditor.shared
    @ObservedObject private var ptz = Booth.shared.ptz

    var body: some View {
        let on = editor.isShowing(camera.id)
        let set = !(ptz.cameras.first { $0.id == camera.id }?.area.isFull ?? true)
        Button { editor.toggle(camera.id) } label: {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.dashed").font(.system(size: 11, weight: .bold))
                Text(on ? "Hide area" : (set ? "Area: set" : "Tracking area")).font(.sans(11, .semibold))
            }
            .foregroundStyle(on ? T.onAction : (set ? T.accent : T.inkMuted))
            .frame(maxWidth: .infinity).frame(height: 24)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: T.rSM).fill(on ? T.accent : T.surfaceSunken))
        }
        .buttonStyle(PressStyle())
        .help(on ? "Hide the tracking area. It stays set."
                 : "Show where tracking may follow someone on this camera's pictures, and drag its edges to change it. Someone outside it isn't followed; the camera holds while they're out.")
    }
}

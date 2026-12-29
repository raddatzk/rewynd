import Buffer
import Playback
import SwiftUI

/// All cameras: one fills the screen, several share a grid. Tapping a tile enlarges it; the
/// others keep running underneath, so going back is instant.
///
/// Every tile stays the same view while it moves between its grid place and full screen, so
/// its video layer is never handed between views.
struct CameraGrid: View {
    var model: MonitorModel
    /// The grid stays between these heights (screen coordinates), clear of the top bar and the
    /// controls; full screen ignores them.
    var top: CGFloat
    var bottom: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let full = CGRect(origin: .zero, size: geometry.size)
            let gridArea = CGRect(x: 16, y: top, width: max(full.width - 32, 1), height: max(bottom - top, 1))
            // Each camera with its own format: one held upright must not turn the others upright.
            let places = Self.places(aspects: model.feeds.map(Self.aspect(of:)),
                                     in: model.feeds.count == 1 ? full : gridArea)
            let focused = model.feeds.count > 1 ? model.focusedID : nil
            ZStack(alignment: .topLeading) {
                ForEach(Array(model.feeds.enumerated()), id: \.element.id) { index, feed in
                    let isFocused = feed.id == focused
                    let rect = isFocused ? full : places[index]
                    let isAlone = model.feeds.count == 1 || isFocused
                    CameraTile(model: model, feed: feed, isAlone: isAlone, showsLabel: model.feeds.count > 1) {
                        withAnimation(.snappy(duration: 0.35)) { model.focus(feed.id) }
                    }
                        .frame(width: rect.width, height: rect.height)
                        .clipShape(RoundedRectangle(cornerRadius: isAlone ? 0 : 12))
                        .offset(x: rect.minX, y: rect.minY)
                        .zIndex(isFocused ? 1 : 0)
                        .opacity(focused == nil || isFocused ? 1 : 0)
                        .allowsHitTesting(focused == nil)
                        .accessibilityHidden(focused != nil && !isFocused)
                }
            }
        }
        .ignoresSafeArea()
    }

    /// Width over height of the pictures: 16:9, or 9:16 for a camera held upright.
    @MainActor
    static func aspect(of feed: CameraFeed?) -> CGFloat {
        let quarterTurns = Int((feed?.report.rotation ?? 0) / 90) % 4
        return quarterTurns % 2 == 1 ? 9.0 / 16.0 : 16.0 / 9.0
    }

    /// Grid places: as many columns as show the pictures largest, e.g. 2×2 on a landscape iPad,
    /// four rows on top of each other in portrait. Each picture counts with its own format
    /// (width over height), so mixed upright and landscape cameras get the best common grid.
    static func places(aspects: [CGFloat], in area: CGRect, spacing: CGFloat = 6) -> [CGRect] {
        let count = aspects.count
        guard count > 0 else { return [] }
        if count == 1 { return [area] }
        func pictureArea(columns: Int) -> CGFloat {
            let rows = (count + columns - 1) / columns
            let width = (area.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
            let height = (area.height - spacing * CGFloat(rows - 1)) / CGFloat(rows)
            return aspects.reduce(0) { total, aspect in
                let fitted = min(width, height * aspect)
                return total + fitted * (fitted / aspect)
            }
        }
        let columns = (1...count).max { pictureArea(columns: $0) < pictureArea(columns: $1) } ?? 1
        let rows = (count + columns - 1) / columns
        let width = (area.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let height = (area.height - spacing * CGFloat(rows - 1)) / CGFloat(rows)
        return (0..<count).map { index in
            let row = index / columns
            var column = index % columns
            var x = area.minX + CGFloat(column) * (width + spacing)
            // A last row with one tile centres it.
            if row == rows - 1, count % columns == 1, columns > 1 {
                column = 0
                x = area.midX - width / 2
            }
            return CGRect(x: x, y: area.minY + CGFloat(row) * (height + spacing), width: width, height: height)
        }
    }
}

/// One camera's picture with its name and, when something is off, what is going on.
struct CameraTile: View {
    var model: MonitorModel
    var feed: CameraFeed
    /// Full screen: the state goes to the banner at the top instead of onto the tile.
    var isAlone: Bool
    var showsLabel: Bool
    var enlarge: () -> Void
    @State private var confirmsForget = false

    private var canEnlarge: Bool { showsLabel && !isAlone }

    var body: some View {
        ZStack(alignment: .topLeading) {
            PlayerSurface(player: feed.player, rotation: feed.report.rotation)
            if !isAlone, let note = FeedNote(feed: feed) {
                TileNote(note: note, action: noteAction)
            }
            if showsLabel, !isAlone {
                TileLabel(feed: feed)
                    .padding(8)
            }
        }
        .background(isAlone ? Theme.background : Theme.surface)
        .contentShape(Rectangle())
        .onTapGesture { if canEnlarge { enlarge() } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Camera \(feed.name)"))
        .accessibilityValue(FeedNote(feed: feed)?.text ?? String(localized: "Picture running"))
        .accessibilityHint(canEnlarge ? String(localized: "Enlarges this camera") : "")
        .accessibilityAddTraits(canEnlarge ? .isButton : [])
        .accessibilityAction { if canEnlarge { enlarge() } }
        .accessibilityActions { actions }
        .contextMenu { actions }
        .confirmationDialog(String(localized: "Forget “\(feed.name)”?"), isPresented: $confirmsForget,
                            titleVisibility: .visible) {
            Button("Forget", role: .destructive) {
                withAnimation(.snappy) { model.forget(feed.id) }
            }
        } message: {
            Text("It will need to scan the QR code again.")
        }
    }

    /// The button on a paused or lost tile: free the place.
    private var noteAction: TileNote.Action? {
        switch feed.kind {
        case .remote:
            TileNote.Action(title: String(localized: "Disconnect")) {
                withAnimation(.snappy) { model.disconnect(feed.id) }
            }
        case .local:
            TileNote.Action(title: String(localized: "Turn Off")) { model.setOwnCamera(false) }
        case .test:
            nil
        }
    }

    /// Long press on a tile, also full screen, and VoiceOver's actions.
    @ViewBuilder private var actions: some View {
        switch feed.kind {
        case .local:
            Button(model.ownCameraSide == .front ? "Switch to Back Camera" : "Switch to Front Camera",
                   systemImage: "arrow.triangle.2.circlepath.camera") {
                model.ownCameraSide = model.ownCameraSide == .front ? .back : .front
            }
            if model.ownCameraFrameRates.count > 1 {
                OwnFrameRatePicker(model: model)
                    .pickerStyle(.menu)
            }
            Button("Turn Off", systemImage: "video.slash") { model.setOwnCamera(false) }
        case .test:
            Button("Remove", systemImage: "xmark.circle") {
                withAnimation(.snappy) { model.remove(feed.id) }
            }
        case .remote:
            // Also when paused or lost: the place is freed, the pairing stays.
            Button("Disconnect", systemImage: "bolt.horizontal.circle") {
                withAnimation(.snappy) { model.disconnect(feed.id) }
            }
            Button("Forget …", systemImage: "trash", role: .destructive) { confirmsForget = true }
        }
    }
}

/// Name and connection symbol in the tile's corner.
private struct TileLabel: View {
    var feed: CameraFeed

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(feed.connection == .connected && !feed.interrupted ? Theme.signal : Theme.textSecondary)
            Text(feed.name).lineLimit(1)
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.chrome, in: Capsule())
        .accessibilityHidden(true)
    }

    private var symbol: String {
        if feed.isTest { return "testtube.2" }
        if feed.kind == .local {
            if feed.interrupted { return "pause.circle" }
            return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        }
        switch feed.connection {
        case .connected: return feed.interrupted ? "pause.circle" : "video.fill"
        case .paused: return "pause.circle"
        case .lost: return "video.slash"
        }
    }
}

/// What a camera's picture is missing, if anything. Shown on its tile, or as the banner when it
/// is alone on the screen.
struct FeedNote {
    enum Kind { case lost, paused, waiting }
    var kind: Kind
    var text: String

    @MainActor
    init?(feed: CameraFeed) {
        switch feed.connection {
        case .lost:
            kind = .lost
            text = String(localized: "Lost connection to \(feed.name). Waiting for the camera …")
            return
        case .paused:
            kind = .paused
            text = String(localized: "“\(feed.name)” is paused, e.g. because the app is in the background or the iPhone is locked. It will reconnect by itself.")
            return
        case .connected:
            break
        }
        if feed.interrupted {
            kind = .paused
            text = feed.pauseNote.map { String(localized: "Camera paused: \($0)") }
                ?? String(localized: "Camera paused, e.g. because the app is in the background.")
            return
        }
        switch feed.report.status {
        case .filling(let remaining):
            kind = .waiting
            text = String(localized: "Buffer filling, picture in \(Int(remaining.seconds.rounded(.up))) s")
        case .stalled:
            kind = .waiting
            text = String(localized: "No pictures arrived at this point in time.")
        case .noSignal:
            kind = .waiting
            text = String(localized: "Waiting for the first picture …")
        case .playing, .looping:
            return nil
        }
    }
}

/// A note across a tile; a paused or lost camera's place can be freed from it.
private struct TileNote: View {
    struct Action {
        var title: String
        var perform: () -> Void
    }

    var note: FeedNote
    var action: Action?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.title2)
            Text(note.text)
                .font(.footnote)
                .multilineTextAlignment(.center)
            if note.kind != .waiting, let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.bordered)
                    .font(.footnote.weight(.semibold))
            }
        }
        .foregroundStyle(Theme.text)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.opacity(note.kind == .waiting ? 0.4 : 0.7))
    }

    private var icon: String {
        switch note.kind {
        case .lost: "video.slash"
        case .paused: "pause.circle"
        case .waiting: "hourglass"
        }
    }
}

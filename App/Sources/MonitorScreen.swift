import Buffer
import Playback
import SwiftUI
import Transport

struct MonitorScreen: View {
    var onExit: () -> Void
    @State private var model = MonitorModel()
    @State private var showsDiagnostics = false
    @State private var showsSettings = false
    @State private var topBarBottom: CGFloat = 64
    @State private var controlsTop: CGFloat = 900

    var body: some View {
        Group {
            if model.needsName {
                MonitorNameSetup { name in
                    // The monitor view appears next and starts the receiver.
                    model.setInitialName(name)
                } onCancel: {
                    onExit()
                }
            } else {
                monitor
                    .onAppear { model.start() }
            }
        }
        .background(Theme.background)
        .keepAwake()
        .onDisappear { model.stop() }
        .statusBarHidden()
    }

    private var monitor: some View {
        ZStack {
            if hasCamera {
                CameraGrid(model: model, top: topBarBottom + 8, bottom: controlsTop - 8)
            } else {
                WaitingView(model: model)
            }

            if let camera = model.identifyingCamera {
                if hasCamera {
                    // Someone may be watching: light up only the edge, keep the picture free.
                    IdentifyEdge(color: model.identityColor, camera: camera)
                        .transition(.opacity)
                } else {
                    IdentifyOverlay(name: model.monitorName, color: model.identityColor, camera: camera)
                        .transition(.opacity)
                }
            }

            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    if showsGridButton {
                        GridButton { withAnimation(.snappy(duration: 0.35)) { model.focus(nil) } }
                    } else {
                        BackButton(action: exit)
                    }
                    MonitorBadge(name: model.monitorName, color: model.identityColor)
                    if let name = enlargedName {
                        Text(name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 40)
                            .background(Theme.chrome, in: Capsule())
                    }
                    Spacer()
                    if !hasCamera {
                        // The settings, e.g. for test cameras, are reachable before any camera came.
                        Button { showsSettings = true } label: {
                            Image(systemName: "gearshape")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: Theme.barHeight, height: Theme.barHeight)
                                .background(Theme.chrome, in: Circle())
                        }
                        .accessibilityLabel("Einstellungen")
                    }
                    if hasCamera {
                        StatusPill(text: modeText, color: model.displayMode.color, symbol: model.displayMode.symbol)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { topBarBottom = $0 }
                if let note = model.saveNote {
                    Banner(text: note, systemImage: "photo.on.rectangle")
                } else if let banner = bannerText {
                    Banner(text: banner, systemImage: "exclamationmark.triangle.fill")
                }
                Spacer()
                if showsDiagnostics {
                    DiagnosticsPanel(model: model)
                }
                if hasCamera {
                    controls
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { controlsTop = $0 }
                }
            }
            .padding()
        }
        .persistentSystemOverlays(.hidden)
        .animation(.easeInOut(duration: 0.3), value: model.identifyingCamera)
        .sheet(isPresented: $showsSettings) {
            MonitorSettings(model: model)
        }
    }

    private var hasCamera: Bool { model.hasCamera }

    /// A camera is enlarged out of several: the top left button goes back to the grid.
    private var showsGridButton: Bool { model.feeds.count > 1 && model.focusedID != nil }

    private var enlargedName: String? {
        guard model.feeds.count > 1 else { return nil }
        return model.focusedFeed?.name
    }


    private var controls: some View {
        VStack(spacing: 12) {
            if model.isLooping, let loop = model.loopState {
                ReplayControls(model: model, state: loop) {
                    SaveButton(model: model)
                    panelButtons
                }
            } else {
                HStack(spacing: 16) {
                    ModeSwitcher(selection: model.displayMode, delaySeconds: model.delaySeconds) { model.select($0) }
                    Spacer()
                    panelButtons
                }
            }
        }
        .padding(12)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 16))
    }

    private var panelButtons: some View {
        HStack(spacing: 16) {
                Button {
                    showsSettings = true
                } label: {
                    Image(systemName: "gearshape").font(.title2)
                }
                .accessibilityLabel("Einstellungen")
                Button {
                    showsDiagnostics.toggle()
                } label: {
                    Image(systemName: showsDiagnostics ? "info.circle.fill" : "info.circle").font(.title2)
                }
                .accessibilityLabel(showsDiagnostics ? String(localized: "Diagnose ausblenden") : String(localized: "Diagnose einblenden"))
        }
    }

    private var modeText: String {
        switch model.displayMode {
        case .live: return String(localized: "LIVE")
        case .delayed: return String(localized: "DELAY \(model.delaySeconds) s")
        case .loop:
            let rate = model.loopState?.rate ?? 1
            return rate == 1 ? String(localized: "REPLAY") : String(localized: "REPLAY \(rateText(rate))")
        }
    }

    /// Above all: a camera turned away; then what the camera shown alone is missing. In the grid
    /// each tile says that itself.
    private var bannerText: String? {
        if let rejected = model.rejectedCamera {
            return String(localized: "„\(rejected)“ wurde abgewiesen: Es sind schon \(MonitorReceiver.maximumCameras) Kameras verbunden.")
        }
        guard let feed = model.focusedFeed else { return nil }
        return FeedNote(feed: feed)?.text
    }

    private func exit() {
        model.stop()
        onExit()
    }
}

/// Live, delayed and replay as three equal choices. The selected one shows the current state in its
/// tone; each also has a symbol and text, so it reads without colour.
struct ModeSwitcher: View {
    var selection: DisplayMode
    var delaySeconds: Int
    var select: (DisplayMode) -> Void

    var body: some View {
        HStack(spacing: 2) {
            segment(.live, title: String(localized: "Live"))
            segment(.delayed, title: String(localized: "Delay \(delaySeconds) s"),
                    spoken: String(localized: "Delay, \(delaySeconds) Sekunden"))
            segment(.loop, title: String(localized: "Replay"))
        }
        .padding(3)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func segment(_ mode: DisplayMode, title: String, spoken: String? = nil) -> some View {
        let selected = selection == mode
        return Button {
            select(mode)
        } label: {
            Label(title, systemImage: mode.symbol)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .foregroundStyle(selected ? mode.onColor : Theme.textSecondary)
                .background(selected ? mode.color : .clear, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken ?? title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(mode == .loop ? String(localized: "Zeigt die letzten Sekunden bis jetzt noch einmal") : "")
    }

}

func rateText(_ rate: Double) -> String {
    switch rate {
    case 1: "1×"
    case 0.5: "½×"
    case 0.25: "¼×"
    case 2: "2×"
    default: String(format: "%.2f×", rate)
    }
}

/// The QR code a camera scans to pair.
struct PairingCodeView: View {
    var model: MonitorModel
    @State private var showsText = false

    var body: some View {
        VStack(spacing: 12) {
            if let image = model.pairingImage() {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 260, maxHeight: 260)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("QR-Code zum Koppeln")
            }
            Button(showsText ? String(localized: "Code ausblenden") : String(localized: "Code als Text")) { showsText.toggle() }
                .font(.footnote)
            if showsText, let code = model.pairingCode {
                Text(code.text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("pairing-code-text")
            }
        }
    }
}

private struct WaitingView: View {
    var model: MonitorModel

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Circle().fill(model.identityColor).frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                Text(model.monitorName).font(.largeTitle.bold())
            }
            Text("Kamera koppeln")
                .font(.title2.bold())
            Text("Auf dem iPhone „Kamera“ wählen und diesen Code ins Bild halten.")
                .multilineTextAlignment(.center)
            PairingCodeView(model: model)
            if model.knownCameraCount > 0 {
                Text("Gekoppelte Kameras: auf dem iPhone diesen Monitor antippen.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let hint = NetworkHint.Kind.choose(problem: model.listenProblem, hasWiFi: model.wifi.hasWiFi,
                                                  searchingLong: model.listenProblem != nil || !model.wifi.hasWiFi,
                                                  peer: String(localized: "Kamera")) {
                NetworkHint(kind: hint)
            } else {
                Text("Ohne Router WLAN auf beiden Geräten eingeschaltet lassen.")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(32)
        .frame(maxWidth: 520)
    }
}

private struct MonitorSettings: View {
    @Bindable var model: MonitorModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsForget = false
    @State private var forgetting: KnownCamera?
    @State private var showsWelcome = false
    @State private var name = ""
    @State private var color = Color.clear

    var body: some View {
        NavigationStack {
            Form {
                // Most used first: the delay, then the cameras; set-once and help further down.
                Section {
                    Stepper(value: $model.delaySeconds, in: MonitorModel.durationRange, step: MonitorModel.durationStep) {
                        LabeledContent("Verzögerung", value: "\(model.delaySeconds) s")
                    }
                } header: {
                    Text("Zeit, gilt für alle Kameras")
                } footer: {
                    Text("Das Replay zeigt die doppelte Zeit bis jetzt. Ausgewählt ist die letzte Verzögerung: ab dem Bild, das gerade zu sehen war.")
                }
                Section {
                    if model.knownCameras.isEmpty {
                        Text("Noch keine Kamera gekoppelt.")
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(model.knownCameras, id: \.cameraID) { camera in
                        KnownCameraRow(model: model, camera: camera) { forgetting = camera }
                    }
                    if model.knownCameraCount > 1 {
                        Button("Alle Kameras vergessen", role: .destructive) { confirmsForget = true }
                    }
                } header: {
                    Text("Gekoppelte Kameras")
                } footer: {
                    Text("Getrennte Kameras kommen zurück, wenn du sie auf dem iPhone wieder verbindest. Vergessene müssen den QR-Code neu scannen.")
                }
                Section {
                    Toggle("Eigene Kamera mitnutzen", isOn: Binding(get: { model.usesOwnCamera },
                                                                   set: { model.setOwnCamera($0) }))
                        .disabled(!model.usesOwnCamera && model.freeSlots == 0)
                    if model.usesOwnCamera {
                        Picker("Kamera", selection: $model.ownCameraSide) {
                            Text("Vorne").tag(CameraSide.front)
                            Text("Hinten").tag(CameraSide.back)
                        }
                        .pickerStyle(.segmented)
                    }
                } header: {
                    Text(LocalCamera.name)
                } footer: {
                    if let problem = model.ownCameraProblem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                    } else if !model.usesOwnCamera && model.freeSlots == 0 {
                        Text("Alle \(MonitorReceiver.maximumCameras) Plätze sind belegt.")
                    } else {
                        Text("Vorne filmt dich, während du zusiehst. Hinten, wenn jemand anderes das Gerät hält und dich filmt.")
                    }
                }
                Section("Kamera hinzufügen") {
                    PairingCodeView(model: model)
                        .frame(maxWidth: .infinity)
                }
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    ColorPicker("Farbe", selection: $color, supportsOpacity: false)
                    Button("Zufällige Farbe") { color = Color(hex: IdentityColor.random()) ?? color }
                } header: {
                    Text("Dieser Monitor")
                } footer: {
                    Text("Name und Farbe erscheinen auf den Kameras. Bei mehreren Monitoren hilft das, den richtigen zu wählen.")
                }
                Section("Hilfe und Info") {
                    Button {
                        showsWelcome = true
                    } label: {
                        Label("So funktioniert's", systemImage: "questionmark.circle")
                    }
                    NavigationLink {
                        AboutView()
                    } label: {
                        Label("Über Rewynd", systemImage: "info.circle")
                    }
                }
                Section {
                    NavigationLink {
                        DeveloperSettings(model: model)
                    } label: {
                        Label("Für Entwickler", systemImage: "hammer")
                    }
                }
            }
            .fullScreenCover(isPresented: $showsWelcome) {
                WelcomeScreen { showsWelcome = false }
            }
            .navigationTitle("Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
            .onAppear {
                name = model.monitorName
                color = model.identityColor
            }
            // Also when the sheet is swiped away, not only with "Fertig".
            .onDisappear {
                model.rename(to: name, color: IdentityColor.hex(from: color) ?? model.monitorColor)
            }
            .confirmationDialog("Alle gekoppelten Kameras vergessen?", isPresented: $confirmsForget, titleVisibility: .visible) {
                Button("Vergessen", role: .destructive) { model.forgetAllCameras() }
            }
            .confirmationDialog(forgetting.map { String(localized: "„\(model.name(of: $0))“ vergessen?") } ?? "",
                                isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
                                titleVisibility: .visible, presenting: forgetting) { camera in
                Button("Vergessen", role: .destructive) { model.forget(camera.cameraID) }
            } message: { _ in
                Text("Sie muss danach den QR-Code neu scannen.")
            }
        }
    }
}

private struct DiagnosticsPanel: View {
    var model: MonitorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let feed = model.referenceFeed {
                let stats = feed.statistics
                if model.feeds.count > 1 {
                    Text(feed.name).font(.caption.bold())
                }
                row("Status", statusText(feed))
                row("Puffer", String(localized: "\(stats.span.secondsText) · \(Diagnostics.megabytes(stats.byteCount)) · \(stats.frameCount) Frames"))
                row("Empfangen", String(localized: "\(feed.receivedFramesPerSecond) fps · \(stats.storedFrames) gespeichert · \(stats.droppedFrames) verworfen · \(stats.evictedFrames) entfernt"))
                row("Anzeige", String(localized: "\(feed.displayedFramesPerSecond) fps · \(feed.report.displayedFrames) Frames · \(feed.report.rendererFailures) Neustarts"))
            }
            if model.feeds.count > 1 {
                row("Kameras", model.feeds.map { feed in
                    "\(feed.name): \(feed.receivedFramesPerSecond)/\(feed.displayedFramesPerSecond) fps"
                }.joined(separator: " · "))
            }
            row("Speicher", String(localized: "\(Diagnostics.megabytes(model.memoryFootprint)) belegt · \(Diagnostics.megabytes(model.availableMemory)) frei · \(model.memoryWarnings) Warnungen"))
            row("Temperatur", Diagnostics.thermalState())
        }
        .font(.caption.monospacedDigit())
        .padding(12)
        .frame(maxWidth: 560, alignment: .leading)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 12))
    }

    private func statusText(_ feed: CameraFeed) -> String {
        switch feed.report.status {
        case .noSignal: String(localized: "kein Signal")
        case .filling(let remaining): String(localized: "füllt, noch \(remaining.secondsText)")
        case .playing(let lag): String(localized: "spielt, Abstand \(lag.secondsText)")
        case .stalled(let lag): String(localized: "Lücke, Abstand \(lag.secondsText)")
        case .looping(let loop): String(localized: "Replay \(loop.position.secondsText) / \(loop.duration.secondsText) · \(Diagnostics.megabytes(loop.byteCount))")
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
            Text(value)
        }
    }
}

/// Full screen in the monitor's colour, so the user sees which monitor a camera picked.
private struct IdentifyOverlay: View {
    var name: String
    var color: Color
    var camera: String

    var body: some View {
        ZStack {
            color.opacity(0.92).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "video.badge.checkmark").font(.system(size: 72))
                Text(name).font(.system(size: 56, weight: .bold))
                Text("„\(camera)“ möchte sich mit diesem Monitor verbinden.")
                    .font(.title2)
                    .multilineTextAlignment(.center)
            }
            // The identification colours are light, so dark text reads best on them.
            .foregroundStyle(Theme.background)
            .padding(40)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("identify-overlay")
    }
}

/// The quiet variant while a picture is shown: the monitor's colour glows in from the edges and
/// fades towards the middle, breathing slowly, with a small note above the controls.
private struct IdentifyEdge: View {
    var color: Color
    var camera: String
    @State private var breathing = false
    @State private var showsNote = false

    var body: some View {
        let tint = color
        ZStack(alignment: .bottom) {
            EdgeGlow(tint: tint, depth: breathing ? 0.1 : 0.07)
                .opacity(breathing ? 0.9 : 0.5)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            if showsNote {
                HStack(spacing: 10) {
                    Circle().fill(tint).frame(width: 12, height: 12)
                        .shadow(color: tint, radius: breathing ? 8 : 3)
                    Text("„\(camera)“ möchte sich verbinden")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(tint.opacity(0.7), lineWidth: 1))
                // Above the controls, clear of the banners at the top.
                .padding(.bottom, 96)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { breathing = true }
            withAnimation(.spring(duration: 0.5, bounce: 0.25).delay(0.15)) { showsNote = true }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("identify-edge")
    }
}

/// Colour that comes in from all four edges and fades out towards the centre.
private struct EdgeGlow: View {
    var tint: Color
    /// Share of the shorter side the glow reaches in.
    var depth: Double

    var body: some View {
        GeometryReader { geometry in
            let reach = min(geometry.size.width, geometry.size.height) * depth
            let stops: [Gradient.Stop] = [
                .init(color: tint.opacity(0.75), location: 0),
                .init(color: tint.opacity(0.25), location: 0.4),
                .init(color: tint.opacity(0), location: 1),
            ]
            ZStack {
                VStack(spacing: 0) {
                    LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom).frame(height: reach)
                    Spacer(minLength: 0)
                    LinearGradient(stops: stops, startPoint: .bottom, endPoint: .top).frame(height: reach)
                }
                HStack(spacing: 0) {
                    LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing).frame(width: reach)
                    Spacer(minLength: 0)
                    LinearGradient(stops: stops, startPoint: .trailing, endPoint: .leading).frame(width: reach)
                }
            }
            .blendMode(.screen)
        }
    }
}

/// Hosts the player's display layer.
struct PlayerSurface: UIViewRepresentable {
    var player: VideoPlayer
    var rotation: UInt16

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.displayLayer = player.displayLayer
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        view.rotation = rotation
        // The tile behind the picture shows through the bars beside it.
        view.backgroundColor = .clear
    }
}

/// A paired camera: its name, whether it is connected, and what can be done with it.
private struct KnownCameraRow: View {
    var model: MonitorModel
    var camera: KnownCamera
    var forget: () -> Void

    var body: some View {
        let feed = model.feeds.first { $0.id == camera.cameraID }
        let onMonitor = feed != nil
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name(of: camera))
                Text(Self.status(of: feed))
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Menu {
                if onMonitor {
                    Button("Trennen", systemImage: "bolt.horizontal.circle") { model.disconnect(camera.cameraID) }
                }
                Button("Vergessen …", systemImage: "trash", role: .destructive, action: forget)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(String(localized: "Aktionen für \(model.name(of: camera))"))
        }
        .accessibilityElement(children: .combine)
        .accessibilityActions {
            if onMonitor {
                Button("Trennen") { model.disconnect(camera.cameraID) }
            }
            Button("Vergessen", action: forget)
        }
        .swipeActions {
            Button("Vergessen", role: .destructive, action: forget)
            if onMonitor {
                Button("Trennen") { model.disconnect(camera.cameraID) }
                    .tint(.gray)
            }
        }
    }

    private static func status(of feed: CameraFeed?) -> String {
        switch feed?.connection {
        case .connected: String(localized: "Verbunden")
        case .paused: String(localized: "Pausiert")
        case .lost: String(localized: "Verbindung verloren")
        case nil: String(localized: "Nicht verbunden")
        }
    }
}

/// "Sichern" in the replay controls: the selected part into Photos. With one camera shown it
/// saves at once; in the grid it asks which cameras, with their sizes, since several videos fill
/// the storage quickly.
private struct SaveButton: View {
    var model: MonitorModel
    @State private var asks = false

    var body: some View {
        Button {
            if let feed = model.saveTargetWithoutAsking {
                model.save([feed])
            } else {
                asks = true
            }
        } label: {
            Group {
                if let progress = model.saveProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(progress.total > 1 ? String(localized: "Sichere \(progress.done + 1) von \(progress.total) …")
                                                : String(localized: "Sichere …"))
                    }
                } else {
                    Label("Sichern", systemImage: "square.and.arrow.down")
                }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .foregroundStyle(Theme.text)
            .background(Capsule().strokeBorder(Theme.line, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .disabled(model.saveProgress != nil)
        .accessibilityHint("Sichert den ausgewählten Teil in Fotos")
        .confirmationDialog("Welche Kameras sichern?", isPresented: $asks, titleVisibility: .visible) {
            ForEach(model.feeds) { feed in
                Button(String(localized: "„\(feed.name)“ sichern, ca. \(size(of: [feed]))")) { model.save([feed]) }
            }
            Button(String(localized: "Alle \(model.feeds.count) sichern, ca. \(size(of: model.feeds))")) { model.save(model.feeds) }
        } message: {
            Text("Jede Kamera wird ein eigenes Video, alle beginnen im selben Moment.")
        }
    }

    private func size(of feeds: [CameraFeed]) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(model.saveSize(of: feeds)), countStyle: .file)
    }
}

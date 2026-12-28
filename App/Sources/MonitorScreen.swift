import Buffer
import Playback
import SwiftUI
import Transport

struct MonitorScreen: View {
    var onExit: () -> Void
    @State private var model = MonitorModel()
    @State private var showsDiagnostics = false
    @State private var showsSettings = false

    var body: some View {
        ZStack {
            PlayerSurface(player: model.player, rotation: model.report.rotation)
                .ignoresSafeArea()

            if case .waiting = model.cameraState {
                WaitingView(model: model)
            }

            if let camera = model.identifyingCamera {
                if hasCamera {
                    // Someone may be watching: light up only the edge, keep the picture free.
                    IdentifyEdge(color: model.monitorColor, camera: camera)
                        .transition(.opacity)
                } else {
                    IdentifyOverlay(name: model.monitorName, color: model.monitorColor, camera: camera)
                        .transition(.opacity)
                }
            }

            VStack(spacing: 12) {
                HStack(alignment: .top) {
                    Button(action: exit) {
                        Image(systemName: "chevron.left")
                            .font(.headline)
                            .padding(12)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    MonitorBadge(name: model.monitorName, color: model.monitorColor)
                    Spacer()
                    if hasCamera {
                        StatusPill(text: modeText, color: modeColor)
                    }
                }
                if let banner = bannerText {
                    Banner(text: banner, systemImage: "exclamationmark.triangle.fill")
                }
                Spacer()
                if showsDiagnostics {
                    DiagnosticsPanel(model: model)
                }
                if let loop = model.loopState {
                    LoopControls(model: model, state: loop)
                } else if hasCamera {
                    controls
                }
            }
            .padding()
        }
        .background(Color.black)
        .keepAwake()
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .animation(.easeInOut(duration: 0.3), value: model.identifyingCamera)
        .sheet(isPresented: $showsSettings) {
            MonitorSettings(model: model)
        }
    }

    private var hasCamera: Bool {
        if case .waiting = model.cameraState { return false }
        return true
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Picker("Modus", selection: $model.mode) {
                Text("Live").tag(MonitorModel.Mode.live)
                Text("−\(model.delaySeconds) s").tag(MonitorModel.Mode.delayed)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)

            Button {
                model.startLoop()
            } label: {
                Label("Schleife \(model.loopSeconds) s", systemImage: "repeat")
            }
            .buttonStyle(.borderedProminent)

            Spacer()
            Button {
                showsSettings = true
            } label: {
                Image(systemName: "gearshape").font(.title2)
            }
            Button {
                showsDiagnostics.toggle()
            } label: {
                Image(systemName: showsDiagnostics ? "info.circle.fill" : "info.circle").font(.title2)
            }
        }
        .padding(12)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    }

    private var modeText: String {
        if let loop = model.loopState {
            return loop.rate == 1 ? "SCHLEIFE" : "SCHLEIFE \(rateText(loop.rate))"
        }
        return model.mode == .live ? "LIVE" : "−\(model.delaySeconds) s"
    }

    private var modeColor: Color {
        if model.isLooping { return .purple }
        return model.mode == .live ? .green : .blue
    }

    private var bannerText: String? {
        if case .lost(let name, _) = model.cameraState {
            return "Verbindung zu \(name) verloren. Warte auf die Kamera …"
        }
        if case .paused(let name) = model.cameraState {
            return "„\(name)“ ist pausiert, z. B. weil das iPhone gesperrt ist. Sie verbindet sich von selbst wieder."
        }
        if model.cameraInterrupted {
            return "Kamera pausiert, z. B. weil die App im Hintergrund ist."
        }
        switch model.report.status {
        case .filling(let remaining):
            return "Puffer füllt sich, Bild in \(Int(remaining.seconds.rounded(.up))) s"
        case .stalled:
            return "Zu diesem Zeitpunkt kamen keine Bilder an."
        case .noSignal:
            if case .connected = model.cameraState { return "Warte auf das erste Bild …" }
            return nil
        case .playing, .looping:
            return nil
        }
    }

    private func exit() {
        model.stop()
        onExit()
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

/// Pause, frame steps, slow motion and a scrubber for the loop.
private struct LoopControls: View {
    var model: MonitorModel
    var state: LoopState
    @State private var scrubPosition: Double?
    @State private var wasPausedBeforeScrubbing = false

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Text(timeText(scrubPosition ?? state.position.seconds))
                    .font(.caption.monospacedDigit())
                    .frame(width: 48, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { scrubPosition ?? state.position.seconds },
                        set: { value in
                            scrubPosition = value
                            model.seekLoop(to: value)
                        }
                    ),
                    in: 0...max(state.duration.seconds, 0.1),
                    onEditingChanged: { editing in
                        if editing {
                            wasPausedBeforeScrubbing = state.isPaused
                            model.setLoopPaused(true)
                        } else {
                            model.setLoopPaused(wasPausedBeforeScrubbing)
                            scrubPosition = nil
                        }
                    }
                )
                Text(timeText(state.duration.seconds))
                    .font(.caption.monospacedDigit())
                    .frame(width: 48, alignment: .trailing)
            }
            HStack(spacing: 20) {
                Button { model.stepLoop(by: -1) } label: {
                    Image(systemName: "backward.frame.fill")
                }
                .accessibilityLabel("Ein Bild zurück")
                Button { model.setLoopPaused(!state.isPaused) } label: {
                    Image(systemName: state.isPaused ? "play.fill" : "pause.fill")
                        .frame(width: 28)
                }
                .accessibilityLabel(state.isPaused ? "Abspielen" : "Pause")
                Button { model.stepLoop(by: 1) } label: {
                    Image(systemName: "forward.frame.fill")
                }
                .accessibilityLabel("Ein Bild vor")

                Picker("Tempo", selection: Binding(get: { state.rate }, set: { model.setLoopRate($0) })) {
                    Text("¼×").tag(0.25)
                    Text("½×").tag(0.5)
                    Text("1×").tag(1.0)
                    Text("2×").tag(2.0)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)

                Spacer()
                Button("Schleife beenden") { model.stopLoop() }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
            }
            .font(.title3)
        }
        .padding(12)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }

    private func timeText(_ seconds: Double) -> String {
        String(format: "%.1f s", seconds)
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
            Button(showsText ? "Code ausblenden" : "Code als Text") { showsText.toggle() }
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
                Circle().fill(MonitorColor.color(model.monitorColor)).frame(width: 28, height: 28)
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
                    .foregroundStyle(.secondary)
            }
            Text("Ohne Router WLAN auf beiden Geräten eingeschaltet lassen.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let error = model.listenError {
                Text(error).font(.footnote).foregroundStyle(.orange)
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
    @State private var name = ""
    @State private var color = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    Picker("Farbe", selection: $color) {
                        ForEach(MonitorColor.all.indices, id: \.self) { index in
                            Label {
                                Text(MonitorColor.all[index].name)
                            } icon: {
                                Image(systemName: "circle.fill").foregroundStyle(MonitorColor.all[index].color)
                            }
                            .tag(index)
                        }
                    }
                } header: {
                    Text("Dieser Monitor")
                } footer: {
                    Text("Name und Farbe erscheinen auf den Kameras. Bei mehreren Monitoren hilft das, den richtigen zu wählen.")
                }
                Section("Zeiten, gelten für alle Kameras") {
                    Stepper(value: $model.delaySeconds, in: MonitorModel.durationRange, step: MonitorModel.durationStep) {
                        LabeledContent("Verzögerung", value: "\(model.delaySeconds) s")
                    }
                    Stepper(value: $model.loopSeconds, in: MonitorModel.durationRange, step: MonitorModel.durationStep) {
                        LabeledContent("Schleifenlänge", value: "\(model.loopSeconds) s")
                    }
                }
                Section("Kamera hinzufügen") {
                    PairingCodeView(model: model)
                        .frame(maxWidth: .infinity)
                }
                Section {
                    LabeledContent("Gekoppelte Kameras", value: "\(model.knownCameraCount)")
                    Button("Alle Kameras vergessen", role: .destructive) { confirmsForget = true }
                        .disabled(model.knownCameraCount == 0)
                } footer: {
                    Text("Vergessene Kameras müssen den QR-Code neu scannen.")
                }
            }
            .navigationTitle("Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") {
                        model.rename(to: name, color: color)
                        dismiss()
                    }
                }
            }
            .onAppear {
                name = model.monitorName
                color = model.monitorColor
            }
            .confirmationDialog("Alle gekoppelten Kameras vergessen?", isPresented: $confirmsForget, titleVisibility: .visible) {
                Button("Vergessen", role: .destructive) { model.forgetAllCameras() }
            }
        }
    }
}

private struct DiagnosticsPanel: View {
    var model: MonitorModel

    var body: some View {
        let stats = model.bufferStatistics
        VStack(alignment: .leading, spacing: 4) {
            row("Status", statusText)
            row("Puffer", "\(stats.span.secondsText) · \(Diagnostics.megabytes(stats.byteCount)) · \(stats.frameCount) Frames")
            row("Empfangen", "\(model.receivedFramesPerSecond) fps · \(stats.storedFrames) gespeichert · \(stats.droppedFrames) verworfen · \(stats.evictedFrames) entfernt")
            row("Anzeige", "\(model.displayedFramesPerSecond) fps · \(model.report.displayedFrames) Frames · \(model.report.rendererFailures) Neustarts")
            row("Speicher", "\(Diagnostics.megabytes(model.memoryFootprint)) belegt · \(Diagnostics.megabytes(model.availableMemory)) frei · \(model.memoryWarnings) Warnungen")
            row("Temperatur", Diagnostics.thermalState())
        }
        .font(.caption.monospacedDigit())
        .padding(12)
        .frame(maxWidth: 560, alignment: .leading)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
    }

    private var statusText: String {
        switch model.report.status {
        case .noSignal: "kein Signal"
        case .filling(let remaining): "füllt, noch \(remaining.secondsText)"
        case .playing(let lag): "spielt, Abstand \(lag.secondsText)"
        case .stalled(let lag): "Lücke, Abstand \(lag.secondsText)"
        case .looping(let loop): "Schleife \(loop.position.secondsText) / \(loop.duration.secondsText) · \(Diagnostics.megabytes(loop.byteCount))"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
            Text(value)
        }
    }
}

/// Full screen in the monitor's colour, so the user sees which monitor a camera picked.
private struct IdentifyOverlay: View {
    var name: String
    var color: Int
    var camera: String

    var body: some View {
        ZStack {
            MonitorColor.color(color).opacity(0.9).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "video.badge.checkmark").font(.system(size: 72))
                Text(name).font(.system(size: 56, weight: .bold))
                Text("„\(camera)“ möchte sich mit diesem Monitor verbinden.")
                    .font(.title2)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white)
            .padding(40)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("identify-overlay")
    }
}

/// The quiet variant while a picture is shown: the monitor's colour glows in from the edges and
/// fades towards the middle, breathing slowly, with a small note above the controls.
private struct IdentifyEdge: View {
    var color: Int
    var camera: String
    @State private var breathing = false
    @State private var showsNote = false

    var body: some View {
        let tint = MonitorColor.color(color)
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
    }
}

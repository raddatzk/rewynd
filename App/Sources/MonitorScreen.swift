import Buffer
import Playback
import SwiftUI

struct MonitorScreen: View {
    var onExit: () -> Void
    @State private var model = MonitorModel()
    @State private var showsDiagnostics = false

    var body: some View {
        ZStack {
            PlayerSurface(player: model.player, rotation: model.report.rotation)
                .ignoresSafeArea()

            if case .waiting = model.cameraState {
                WaitingView(name: model.serviceName, error: model.listenError)
            }

            VStack(spacing: 12) {
                HStack(alignment: .top) {
                    Button(action: exit) {
                        Image(systemName: "chevron.left")
                            .font(.headline)
                            .padding(12)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    Spacer()
                    if case .waiting = model.cameraState {} else {
                        StatusPill(text: modeText, color: model.mode == .live ? .green : .blue)
                    }
                }
                if let banner = bannerText {
                    Banner(text: banner, systemImage: "exclamationmark.triangle.fill")
                }
                Spacer()
                if showsDiagnostics {
                    DiagnosticsPanel(model: model)
                }
                if case .waiting = model.cameraState {} else {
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
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Picker("Modus", selection: $model.mode) {
                Text("Live").tag(PlaybackMode.live)
                Text("−\(Int(MonitorModel.delay.seconds)) s").tag(PlaybackMode.delayed(MonitorModel.delay))
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 260)
            Spacer()
            Button {
                showsDiagnostics.toggle()
            } label: {
                Image(systemName: showsDiagnostics ? "info.circle.fill" : "info.circle")
                    .font(.title2)
            }
        }
        .padding(12)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    }

    private var modeText: String {
        switch model.mode {
        case .live: "LIVE"
        case .delayed(let delay): "−\(Int(delay.seconds)) s"
        }
    }

    private var bannerText: String? {
        if case .lost(let name, _) = model.cameraState {
            return "Verbindung zu \(name) verloren. Warte auf die Kamera …"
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
        case .playing:
            return nil
        }
    }

    private func exit() {
        model.stop()
        onExit()
    }
}

private struct WaitingView: View {
    var name: String
    var error: String?

    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text("Warte auf eine Kamera")
                .font(.title.bold())
            Text("Auf dem iPhone „Kamera“ wählen und **\(name)** antippen.")
                .multilineTextAlignment(.center)
            Text("Ohne Router: WLAN auf beiden Geräten eingeschaltet lassen.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let error {
                Text(error).font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding(32)
        .frame(maxWidth: 480)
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
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
            Text(value)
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

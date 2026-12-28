import AVFoundation
import Capture
import SwiftUI
import Transport

struct CameraScreen: View {
    var onExit: () -> Void
    @State private var model = CameraModel()
    @State private var showsCodeEntry = false

    var body: some View {
        ZStack {
            preview
                .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack(alignment: .top) {
                    Button(action: exit) {
                        Image(systemName: "chevron.left")
                            .font(.headline)
                            .padding(12)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    Spacer()
                    StatusPill(text: statusText, color: statusColor)
                }
                if let message = model.captureMessage {
                    Banner(text: message, systemImage: "exclamationmark.triangle.fill")
                }
                if let message = model.pairingMessage {
                    Banner(text: message, systemImage: "qrcode")
                }
                Spacer()
                switch model.linkState {
                case .idle:
                    PairingPanel(model: model, showsCodeEntry: $showsCodeEntry)
                case .searching(let name):
                    searchingFooter(name)
                case .connected:
                    connectedFooter
                default:
                    connectedFooter
                    Button("Code eingeben") { showsCodeEntry = true }
                        .font(.footnote)
                }
            }
            .padding()
        }
        .background(Color.black)
        .keepAwake()
        .task { await model.start() }
        .onDisappear { model.stop() }
        .statusBarHidden()
        .sheet(isPresented: $showsCodeEntry) {
            CodeEntry { model.submit(code: $0) }
        }
        .sheet(item: $model.confirmation) { confirmation in
            ConnectConfirmation(model: model, confirmation: confirmation)
                .presentationDetents([.medium])
        }
    }

    private func searchingFooter(_ name: String) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            Text("Suche \(name) …")
            Spacer()
            Button("Abbrechen") { model.cancelSearch() }
        }
        .padding(12)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var preview: some View {
        if let capture = model.capture {
            CameraPreview(capture: capture)
        } else if model.usesTestSource {
            VStack(spacing: 8) {
                Image(systemName: "testtube.2").font(.largeTitle)
                Text("Testquelle aktiv").font(.headline)
                Text("Sendet ein bewegtes Testbild mit Uhrzeit.").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.black
        }
    }

    private var connectedFooter: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(model.statistics.sentFrames) Frames gesendet · \(model.statistics.droppedFrames) verworfen")
                Text("Warteschlange \(model.statistics.pendingBytes / 1024) KB")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            Spacer()
            Button("Trennen", role: .destructive) { model.disconnect() }
                .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    }

    private var statusText: String {
        switch model.linkState {
        case .idle: "Nicht verbunden"
        case .searching(let name): "Suche \(name) …"
        case .connecting(let name): "Verbinde mit \(name) …"
        case .connected(let name): "Sendet an \(name)"
        case .reconnecting(let name, _): "Verbindung zu \(name) verloren, verbinde neu …"
        case .paused(let name): "Pausiert, verbindet sich wieder mit \(name)"
        }
    }

    private var statusColor: Color {
        switch model.linkState {
        case .idle: .gray
        case .searching, .connecting, .reconnecting, .paused: .orange
        case .connected: .red
        }
    }

    private func exit() {
        model.stop()
        onExit()
    }
}

/// Shown while not connected: scan hint, monitors on the network, manual code entry.
private struct PairingPanel: View {
    var model: CameraModel
    @Binding var showsCodeEntry: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("QR-Code des Monitors ins Bild halten", systemImage: "qrcode.viewfinder")
                .font(.headline)
            Text("Auf dem iPad „Monitor“ wählen. Gekoppelte Monitore unten antippen.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if model.monitors.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Suche nach Monitoren …").font(.subheadline)
                }
            }
            ForEach(model.monitors) { monitor in
                let known = monitor.monitorID.map(model.knownMonitorIDs.contains) ?? false
                Button { model.select(monitor) } label: {
                    HStack {
                        Circle().fill(MonitorColor.color(monitor.color)).frame(width: 16, height: 16)
                        Text(monitor.name)
                        Text(MonitorColor.name(monitor.color))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(known ? "gekoppelt" : "nicht gekoppelt")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if known { Image(systemName: "chevron.right") }
                    }
                    .padding()
                    .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
            Button("Code eingeben") { showsCodeEntry = true }
                .font(.footnote)
            if let error = model.browseError {
                Text(error).font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding()
        .frame(maxWidth: 520)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
    }
}

/// Before connecting to a paired monitor: it lights up, and the user checks it is the right one.
private struct ConnectConfirmation: View {
    var model: CameraModel
    var confirmation: CameraModel.Confirmation

    var body: some View {
        let monitor = confirmation.monitor
        VStack(spacing: 20) {
            Circle()
                .fill(MonitorColor.color(monitor.color))
                .frame(width: 72, height: 72)
                .overlay {
                    if confirmation.identify == .lighting { ProgressView().tint(.white) }
                }
            VStack(spacing: 6) {
                Text("Mit „\(monitor.name)“ verbinden?")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button("Abbrechen", role: .cancel) { model.cancelConfirmation() }
                    .buttonStyle(.bordered)
                Button("Nochmal aufleuchten") { model.identifyAgain() }
                    .buttonStyle(.bordered)
                    .disabled(confirmation.identify == .lighting)
                Button("Verbinden") { model.confirmConnect() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
    }

    private var statusText: String {
        let color = MonitorColor.name(confirmation.monitor.color)
        return switch confirmation.identify {
        case .lighting: "Der Monitor wird gleich aufleuchten …"
        case .identified: "Der gewählte Monitor leuchtet jetzt \(color.isEmpty ? "" : color + " ")auf, bei laufendem Bild nur am Rand. Ist es der richtige?"
        case .noAnswer: "Der Monitor antwortet nicht. Ist er eingeschaltet und auf „Monitor“?"
        }
    }
}

/// Manual fallback when the code cannot be scanned, e.g. in the simulator.
private struct CodeEntry: View {
    var submit: (String) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("rewynd:1:…", text: $text, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                } footer: {
                    Text("Den Code findest du auf dem Monitor unter „Kamera hinzufügen“ → „Code als Text“.")
                }
            }
            .navigationTitle("Code eingeben")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Koppeln") {
                        submit(text)
                        dismiss()
                    }
                    .disabled(text.isEmpty)
                }
            }
        }
    }
}

struct StatusPill: View {
    var text: String
    var color: Color

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(text).font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.black.opacity(0.55), in: Capsule())
    }
}

struct Banner: View {
    var text: String
    var systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.orange.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// The live camera image, kept upright with the device's rotation.
struct CameraPreview: UIViewRepresentable {
    var capture: CameraCapture

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.attach(session: capture.session, device: capture.device)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        private var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var coordinator: AVCaptureDevice.RotationCoordinator?
        private var observation: NSKeyValueObservation?

        func attach(session: AVCaptureSession, device: AVCaptureDevice?) {
            previewLayer.session = session
            previewLayer.videoGravity = .resizeAspectFill
            guard let device else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
            self.coordinator = coordinator
            apply(coordinator.videoRotationAngleForHorizonLevelPreview)
            observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                MainActor.assumeIsolated { self?.apply(angle) }
            }
        }

        private func apply(_ angle: CGFloat) {
            if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }
}

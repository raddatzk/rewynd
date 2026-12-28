import AVFoundation
import Capture
import SwiftUI
import Transport

struct CameraScreen: View {
    var onExit: () -> Void
    @State private var model = CameraModel()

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
                Spacer()
                if case .idle = model.linkState {
                    MonitorList(monitors: model.monitors, error: model.browseError) { model.connect(to: $0) }
                } else {
                    connectedFooter
                }
            }
            .padding()
        }
        .background(Color.black)
        .keepAwake()
        .task { await model.start() }
        .onDisappear { model.stop() }
        .statusBarHidden()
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
        case .connecting(let name): "Verbinde mit \(name) …"
        case .connected(let name): "Sendet an \(name)"
        case .reconnecting(let name, _): "Verbindung zu \(name) verloren, verbinde neu …"
        }
    }

    private var statusColor: Color {
        switch model.linkState {
        case .idle: .gray
        case .connecting, .reconnecting: .orange
        case .connected: .red
        }
    }

    private func exit() {
        model.stop()
        onExit()
    }
}

private struct MonitorList: View {
    var monitors: [DiscoveredMonitor]
    var error: String?
    var select: (DiscoveredMonitor) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Monitor wählen")
                .font(.headline)
            if monitors.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Suche nach Monitoren …")
                }
                Text("Auf dem anderen Gerät „Monitor“ wählen. Ohne Router muss WLAN auf beiden Geräten eingeschaltet sein.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(monitors) { monitor in
                Button { select(monitor) } label: {
                    HStack {
                        Image(systemName: "ipad.landscape")
                        Text(monitor.name)
                        Spacer()
                        Image(systemName: "chevron.right")
                    }
                    .padding()
                    .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding()
        .frame(maxWidth: 520)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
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

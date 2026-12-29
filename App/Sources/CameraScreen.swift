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
                HStack(spacing: 10) {
                    BackButton(action: exit)
                    if model.frameRates.count > 1 {
                        FrameRateMenu(model: model)
                    }
                    Spacer()
                    StatusPill(text: statusText, color: statusColor, symbol: statusSymbol)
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
                    Button("Enter code") { showsCodeEntry = true }
                        .font(.footnote)
                }
            }
            .padding()
        }
        .background(Theme.background)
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
            Text("Looking for \(name) …")
            Spacer()
            Button("Cancel") { model.cancelSearch() }
        }
        .padding(12)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var preview: some View {
        if let capture = model.capture {
            CameraPreview(capture: capture)
        } else if model.usesTestSource {
            VStack(spacing: 8) {
                Image(systemName: "testtube.2").font(.largeTitle)
                Text("Test source active").font(.headline)
                Text("Sends a moving test picture with the time.").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Theme.background
        }
    }

    private var connectedFooter: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(model.statistics.sentFrames) frames sent · \(model.statistics.droppedFrames) dropped")
                Text("Queue \(model.statistics.pendingBytes / 1024) KB")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            Spacer()
            Button("Disconnect", role: .destructive) { model.disconnect() }
                .buttonStyle(.bordered)
                .tint(Theme.signal)
        }
        .padding(12)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 16))
    }

    private var statusText: String {
        switch model.linkState {
        case .idle: String(localized: "Not connected")
        case .searching(let name): String(localized: "Looking for \(name) …")
        case .connecting(let name): String(localized: "Connecting to \(name) …")
        case .connected(let name): String(localized: "Streaming to \(name)")
        case .reconnecting(let name, _): String(localized: "Lost connection to \(name), reconnecting …")
        case .paused(let name): String(localized: "Paused, will reconnect to \(name)")
        }
    }

    /// Coral means "on air": only while actually sending. Every state also has its own symbol.
    private var statusColor: Color {
        switch model.linkState {
        case .idle, .paused: Theme.textSecondary
        case .searching, .connecting, .reconnecting: Theme.accent
        case .connected: Theme.signal
        }
    }

    private var statusSymbol: String {
        switch model.linkState {
        case .idle: "video.slash"
        case .searching, .connecting, .reconnecting: "arrow.triangle.2.circlepath"
        case .paused: "pause.circle"
        case .connected: "video.fill"
        }
    }

    private func exit() {
        model.stop()
        onExit()
    }
}

/// Picks 30 or 60 fps; also while streaming. The pill always says the rate in use.
private struct FrameRateMenu: View {
    var model: CameraModel
    @ScaledMetric(relativeTo: .subheadline) private var barHeight = Theme.barHeight

    var body: some View {
        Menu {
            Picker(selection: Binding(get: { model.framesPerSecond }, set: { model.setFramesPerSecond($0) })) {
                ForEach(model.frameRates, id: \.self) { rate in
                    Text(verbatim: Self.label(rate)).tag(rate)
                }
            } label: {
                Text("Frame rate")
            }
            .pickerStyle(.inline)
            Text("60 fps is smoother but uses more battery.")
        } label: {
            Text(verbatim: Self.label(model.framesPerSecond))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 14)
                .frame(minHeight: barHeight)
                .background(Theme.chrome, in: Capsule())
                .contentShape(Capsule())
        }
        .accessibilityLabel("Frame rate")
        .accessibilityValue(Text(verbatim: Self.label(model.framesPerSecond)))
    }

    private static func label(_ rate: Int) -> String {
        String(localized: "\(rate) fps")
    }
}

/// Shown while not connected: scan hint, monitors on the network, manual code entry.
private struct PairingPanel: View {
    var model: CameraModel
    @Binding var showsCodeEntry: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Point the camera at the monitor's QR code", systemImage: "qrcode.viewfinder")
                .font(.headline)
            Text("Choose “Monitor” on the iPad. Tap a paired monitor below.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if model.monitors.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Looking for monitors …").font(.subheadline)
                }
            }
            ForEach(model.monitors) { monitor in
                let known = monitor.monitorID.map(model.knownMonitorIDs.contains) ?? false
                Button { model.select(monitor) } label: {
                    HStack {
                        Circle().fill(monitor.color.flatMap { Color(hex: $0) } ?? Theme.textSecondary)
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                        Text(monitor.name)
                        Spacer()
                        Text(known ? String(localized: "paired") : String(localized: "not paired"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if known { Image(systemName: "chevron.right") }
                    }
                    .padding()
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
            if model.monitors.isEmpty,
               let hint = NetworkHint.Kind.choose(problem: model.browseProblem, hasWiFi: model.wifi.hasWiFi,
                                                  searchingLong: model.searchingLong, peer: String(localized: "Monitor")) {
                NetworkHint(kind: hint)
            }
            Button("Enter code") { showsCodeEntry = true }
                .font(.footnote)
        }
        .padding()
        .frame(maxWidth: 520)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 20))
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
                .fill(monitor.color.flatMap { Color(hex: $0) } ?? Theme.textSecondary)
                .frame(width: 72, height: 72)
                .overlay {
                    if confirmation.identify == .lighting { ProgressView().tint(Theme.background) }
                }
            VStack(spacing: 6) {
                Text("Connect to “\(monitor.name)”?")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel) { model.cancelConfirmation() }
                    .buttonStyle(.bordered)
                Button("Light up again") { model.identifyAgain() }
                    .buttonStyle(.bordered)
                    .disabled(confirmation.identify == .lighting)
                Button("Connect") { model.confirmConnect() }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(Theme.onAccent)
            }
        }
        .padding(24)
    }

    private var statusText: String {
        switch confirmation.identify {
        case .lighting: String(localized: "The monitor will light up in a moment …")
        case .identified: String(localized: "The chosen monitor now lights up in its colour (only at the edge while it shows a picture). Is it the right one?")
        case .noAnswer: String(localized: "The monitor isn't responding. Is it switched on and set to “Monitor”?")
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
                    Text("You'll find the code on the monitor under “Add camera” → “Code as text”.")
                }
            }
            .navigationTitle("Enter code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pair") {
                        submit(text)
                        dismiss()
                    }
                    .disabled(text.isEmpty)
                }
            }
        }
    }
}

/// State at a glance: symbol in the state's tone plus text, so it also reads without colour.
struct StatusPill: View {
    var text: String
    var color: Color
    var symbol: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text).font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: barHeight)
        .background(Theme.chrome, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ScaledMetric(relativeTo: .subheadline) private var barHeight = Theme.barHeight
}

/// Back from an enlarged camera to the grid; looks like the back button next to it would.
struct GridButton: View {
    var action: () -> Void
    @ScaledMetric(relativeTo: .subheadline) private var size = Theme.barHeight

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.grid.2x2")
                .font(.subheadline.weight(.semibold))
                .frame(width: size, height: size)
                .background(Theme.chrome, in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel("Back to all cameras")
    }
}

/// Round back button, same height as the pills next to it so the top bar lines up.
struct BackButton: View {
    var action: () -> Void
    @ScaledMetric(relativeTo: .subheadline) private var size = Theme.barHeight

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.subheadline.weight(.semibold))
                .frame(width: size, height: size)
                .background(Theme.chrome, in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel("Back to role selection")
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
            .foregroundStyle(Theme.onSignal)
            .background(Theme.signal, in: RoundedRectangle(cornerRadius: 12))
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

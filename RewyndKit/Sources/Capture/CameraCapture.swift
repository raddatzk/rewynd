@preconcurrency import AVFoundation
import Foundation
import Synchronization

/// One of the device's cameras at 1080p and 30 fps, the back camera unless told otherwise.
///
/// Frames are not rotated on the camera: each frame carries the rotation the monitor has to
/// apply, which is cheaper than rotating every image here.
public final class CameraCapture: NSObject, @unchecked Sendable {
    public enum InterruptionReason: Sendable {
        case background
        case usedByAnotherApp
        case multipleForegroundApps
        case systemPressure
        case other
    }

    public enum Event: Sendable {
        case running
        /// Capture stopped, e.g. app in background or camera used by another app.
        case interrupted(InterruptionReason)
        case interruptionEnded
        case failed(String)
    }

    public enum CaptureError: Error, LocalizedError, Sendable {
        case noCamera
        case cannotAddInput
        case cannotAddOutput
        case accessDenied

        public var errorDescription: String? {
            switch self {
            case .noCamera: "This device has no such camera."
            case .cannotAddInput, .cannotAddOutput: "The camera could not be set up."
            case .accessDenied: "Camera access is not allowed. Enable it in Settings."
            }
        }
    }

    /// For `AVCaptureVideoPreviewLayer`.
    public let session = AVCaptureSession()
    public let framesPerSecond: Int32 = 30

    private let sessionQueue = DispatchQueue(label: "rewynd.capture.session")
    private let outputQueue = DispatchQueue(label: "rewynd.capture.output", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private let metadataOutput = AVCaptureMetadataOutput()
    private let codeHandler = Mutex<CodeHandlerBox?>(nil)
    private let rotation = Atomic<UInt16>(90)
    private let frameHandler: @Sendable (CapturedFrame) -> Void
    private let eventHandler: @Sendable (Event) -> Void
    public let position: AVCaptureDevice.Position
    /// The camera in use, after `configure()`.
    public private(set) var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var notificationTokens: [NSObjectProtocol] = []

    public init(position: AVCaptureDevice.Position = .back, frames: @escaping @Sendable (CapturedFrame) -> Void,
                events: @escaping @Sendable (Event) -> Void) {
        self.position = position
        self.frameHandler = frames
        self.eventHandler = events
        super.init()
    }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// Sets up the session. Call on the main actor; it also starts tracking device rotation.
    @MainActor
    public func configure() throws {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw CaptureError.accessDenied }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw CaptureError.noCamera
        }
        self.device = device

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError.cannotAddInput }
        session.addInput(input)

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: outputQueue)
        guard session.canAddOutput(output) else { throw CaptureError.cannotAddOutput }
        session.addOutput(output)
        if let connection = output.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(0) {
                connection.videoRotationAngle = 0
            }
            // The front camera too shows people as others see them, like every other camera.
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
        }

        try device.lockForConfiguration()
        let frameDuration = CMTime(value: 1, timescale: framesPerSecond)
        let supports30 = device.activeFormat.videoSupportedFrameRateRanges.contains {
            $0.minFrameRate <= Double(framesPerSecond) && Double(framesPerSecond) <= $0.maxFrameRate
        }
        if supports30 {
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
        }
        device.unlockForConfiguration()

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator
        rotation.store(Self.degrees(coordinator.videoRotationAngleForHorizonLevelCapture), ordering: .relaxed)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] coordinator, _ in
            self?.rotation.store(Self.degrees(coordinator.videoRotationAngleForHorizonLevelCapture), ordering: .relaxed)
        }
        observeInterruptions()
    }

    /// Reports QR codes in the camera image until `stopScanningCodes()`. Called on the main queue.
    @MainActor
    public func startScanningCodes(handler: @escaping @Sendable (String) -> Void) {
        codeHandler.withLock { $0 = CodeHandlerBox(handler: handler) }
        if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
            metadataOutput.metadataObjectTypes = [.qr]
        }
    }

    /// Code detection costs processing time, so it is off while streaming.
    @MainActor
    public func stopScanningCodes() {
        codeHandler.withLock { $0 = nil }
        metadataOutput.metadataObjectTypes = []
    }

    public func start() {
        sessionQueue.async { [session] in
            if !session.isRunning {
                session.startRunning()
            }
        }
    }

    public func stop() {
        sessionQueue.async { [session] in
            session.stopRunning()
        }
    }

    private static func degrees(_ angle: CGFloat) -> UInt16 {
        let normalized = (Int(angle.rounded()) % 360 + 360) % 360
        return UInt16(normalized)
    }

    private func observeInterruptions() {
        let center = NotificationCenter.default
        let handler = eventHandler
        notificationTokens.append(center.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: session, queue: nil) { _ in
            handler(.running)
        })
        notificationTokens.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            handler(.failed(error?.localizedDescription ?? "Camera error"))
            #if os(iOS)
            // Media services were reset: try to start again.
            if error?.code == AVError.Code.mediaServicesWereReset.rawValue {
                self?.start()
            }
            #endif
        })
        #if os(iOS)
        notificationTokens.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { note in
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            let reason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
            let mapped: InterruptionReason = switch reason {
            case .videoDeviceNotAvailableInBackground: .background
            case .videoDeviceInUseByAnotherClient: .usedByAnotherApp
            case .videoDeviceNotAvailableWithMultipleForegroundApps: .multipleForegroundApps
            case .videoDeviceNotAvailableDueToSystemPressure: .systemPressure
            default: .other
            }
            handler(.interrupted(mapped))
        })
        notificationTokens.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { _ in
            handler(.interruptionEnded)
        })
        #endif
    }
}

extension CameraCapture: AVCaptureVideoDataOutputSampleBufferDelegate {
    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let frame = CapturedFrame(
            pixelBuffer: pixelBuffer,
            presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
            rotation: rotation.load(ordering: .relaxed)
        )
        frameHandler(frame)
    }
}

/// Holds the callback in a class: a closure stored directly in a `Mutex` grows a thunk per access.
private final class CodeHandlerBox: Sendable {
    let handler: @Sendable (String) -> Void
    init(handler: @escaping @Sendable (String) -> Void) { self.handler = handler }
}

extension CameraCapture: AVCaptureMetadataOutputObjectsDelegate {
    public func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                               from connection: AVCaptureConnection) {
        guard let box = codeHandler.withLock({ $0 }) else { return }
        for case let code as AVMetadataMachineReadableCodeObject in metadataObjects {
            if let text = code.stringValue {
                box.handler(text)
            }
        }
    }
}

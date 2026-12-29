@preconcurrency import AVFoundation
import Foundation
import Synchronization

/// One of the device's cameras at 1080p and 30 or 60 fps, the back camera unless told otherwise.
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
    /// The rates the user can choose from; 60 only where the camera does 1080p at 60 fps.
    public static let frameRates = [30, 60]
    /// The rate in use, after `configure()`.
    public var framesPerSecond: Int { frameRate.load(ordering: .relaxed) }
    /// The rates of `frameRates` this camera supports, after `configure()`.
    public private(set) var supportedFrameRates: [Int] = [30]

    private let sessionQueue = DispatchQueue(label: "rewynd.capture.session")
    private let outputQueue = DispatchQueue(label: "rewynd.capture.output", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private let metadataOutput = AVCaptureMetadataOutput()
    private let codeHandler = Mutex<CodeHandlerBox?>(nil)
    private let rotation = Atomic<UInt16>(90)
    private let frameRate = Atomic<Int>(30)
    private let requestedFrameRate: Int
    private let frameHandler: @Sendable (CapturedFrame) -> Void
    private let eventHandler: @Sendable (Event) -> Void
    public let position: AVCaptureDevice.Position
    /// The camera in use, after `configure()`.
    public private(set) var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var notificationTokens: [NSObjectProtocol] = []

    public init(position: AVCaptureDevice.Position = .back, framesPerSecond: Int = 30,
                frames: @escaping @Sendable (CapturedFrame) -> Void, events: @escaping @Sendable (Event) -> Void) {
        self.position = position
        self.requestedFrameRate = framesPerSecond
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
        try configureSession(with: device)

        // After the session's configuration is committed, so its preset doesn't undo the format.
        supportedFrameRates = Self.frameRates.filter { Self.format(of: device, for: $0) != nil }
        if supportedFrameRates.isEmpty { supportedFrameRates = [Self.frameRates[0]] }
        let rate = supportedFrameRates.contains(requestedFrameRate) ? requestedFrameRate : supportedFrameRates[0]
        try apply(framesPerSecond: rate, to: device)

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator
        rotation.store(Self.degrees(coordinator.videoRotationAngleForHorizonLevelCapture), ordering: .relaxed)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] coordinator, _ in
            self?.rotation.store(Self.degrees(coordinator.videoRotationAngleForHorizonLevelCapture), ordering: .relaxed)
        }
        observeInterruptions()
    }

    @MainActor
    private func configureSession(with device: AVCaptureDevice) throws {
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
    }

    /// Switches the frame rate, also while running. A rate the camera can't do is ignored;
    /// `done` gets the rate in use, on the main queue.
    public func setFramesPerSecond(_ framesPerSecond: Int, done: @escaping @MainActor @Sendable (Int) -> Void) {
        guard let device else { return }
        sessionQueue.async { [self] in
            try? apply(framesPerSecond: framesPerSecond, to: device)
            let current = self.framesPerSecond
            Task { @MainActor in done(current) }
        }
    }

    /// Sets the frame rate, changing to a 1080p format that supports it where the current one doesn't.
    private func apply(framesPerSecond fps: Int, to device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if !Self.supports(device.activeFormat, fps), let format = Self.format(of: device, for: fps) {
            // Replaces the session preset; the format keeps 1080p.
            device.activeFormat = format
        }
        guard Self.supports(device.activeFormat, fps) else { return }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        frameRate.store(fps, ordering: .relaxed)
    }

    private static func supports(_ format: AVCaptureDevice.Format, _ fps: Int) -> Bool {
        format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate }
    }

    /// A 1920×1080 format for `fps`: the one in use if it can, else preferably not binned and in
    /// the pixel format the output delivers, so nothing has to be converted.
    private static func format(of device: AVCaptureDevice, for fps: Int) -> AVCaptureDevice.Format? {
        if supports(device.activeFormat, fps) { return device.activeFormat }
        let candidates = device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return size.width == 1920 && size.height == 1080 && supports(format, fps)
        }
        func rank(_ format: AVCaptureDevice.Format) -> Int {
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            #if os(iOS)
            let binned = format.isVideoBinned
            #else
            let binned = false
            #endif
            return (binned ? 0 : 2) + (subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 1 : 0)
        }
        return candidates.max { rank($0) < rank($1) }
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

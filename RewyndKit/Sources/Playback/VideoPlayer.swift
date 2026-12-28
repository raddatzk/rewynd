@preconcurrency import AVFoundation
import Buffer
import Foundation
import Media
import Synchronization

/// Plays one camera's `StreamStore` into an `AVSampleBufferDisplayLayer`.
///
/// A timer asks the playback cursor which frames are due and hands them to the layer's
/// `sampleBufferRenderer`, which decodes them in hardware.
public final class VideoPlayer: @unchecked Sendable {
    public struct Report: Hashable, Sendable {
        public var status: PlaybackStatus
        /// Rotation of the shown frame, clockwise degrees.
        public var rotation: UInt16
        public var displayedFrames: Int
        public var rendererFailures: Int

        public init(status: PlaybackStatus, rotation: UInt16, displayedFrames: Int, rendererFailures: Int) {
            self.status = status
            self.rotation = rotation
            self.displayedFrames = displayedFrames
            self.rendererFailures = rendererFailures
        }
    }

    /// Ticks per second; above the frame rate so frames are shown close to their time.
    public static let tickRate = 120

    @MainActor public let displayLayer: AVSampleBufferDisplayLayer
    /// Thread-safe; used from the player queue.
    private let renderer: AVSampleBufferVideoRenderer
    private let store: StreamStore
    private let clock: any MonotonicClock
    private let queue = DispatchQueue(label: "rewynd.player", qos: .userInteractive)
    private let factory = SampleBufferFactory()
    private let reportSink = ReportSink<Report>()
    private let frameDuration = CMTime(value: 1, timescale: 30)

    // Only touched on `queue`.
    private var timer: DispatchSourceTimer?
    private var report = Report(status: .noSignal, rotation: 0, displayedFrames: 0, rendererFailures: 0)
    private var lastReported: Report?
    private var lastReportTime = Timestamp.zero

    @MainActor
    public init(store: StreamStore, clock: any MonotonicClock = SystemClock()) {
        self.store = store
        self.clock = clock
        displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.videoGravity = .resizeAspect
        renderer = displayLayer.sampleBufferRenderer
    }

    deinit {
        timer?.cancel()
    }

    /// `handler` is called on a background queue when the status changes, at most a few times per second.
    public func onReport(_ handler: @escaping @Sendable (Report) -> Void) {
        reportSink.set(handler)
    }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let interval = DispatchTimeInterval.nanoseconds(1_000_000_000 / Self.tickRate)
            timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    /// Clears the picture, e.g. when the camera changed.
    public func clear() {
        queue.async { [self] in
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            store.resetCursor()
        }
    }

    private func tick() {
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            // Happens e.g. after the app was in the background.
            renderer.flush()
            store.resetCursor()
            report.rendererFailures += 1
        }

        let now = clock.now()
        let step = store.advance(now: now)
        if step.flush {
            renderer.flush()
        }
        for scheduled in step.frames {
            guard let buffer = factory.makeSampleBuffer(for: scheduled.frame.sample, display: scheduled.display,
                                                        frameDuration: frameDuration) else { continue }
            renderer.enqueue(buffer)
            if scheduled.display {
                report.displayedFrames += 1
                report.rotation = scheduled.frame.sample.rotation
            }
        }
        report.status = step.status
        publishReport(now: now)
    }

    private func publishReport(now: Timestamp) {
        let changedKind = lastReported.map { !Self.sameKind($0, report) } ?? true
        // A loop's position drives a slider, which needs more frequent updates.
        let interval: Duration = if case .looping = report.status { .milliseconds(50) } else { .milliseconds(250) }
        guard changedKind || now - lastReportTime >= interval else { return }
        lastReported = report
        lastReportTime = now
        reportSink.send(report)
    }

    private static func sameKind(_ a: Report, _ b: Report) -> Bool {
        guard a.rotation == b.rotation else { return false }
        switch (a.status, b.status) {
        case (.noSignal, .noSignal), (.filling, .filling), (.playing, .playing), (.stalled, .stalled), (.looping, .looping):
            return true
        default: return false
        }
    }
}

/// Holds a callback that may be replaced from any thread.
///
/// The closure lives in a class instance. Storing it directly as the value of a `Mutex`
/// makes Swift wrap it in another reabstraction thunk on every access in debug builds,
/// until the stack overflows (this crashed the monitor after about 10 minutes).
final class ReportSink<Value: Sendable>: Sendable {
    private final class Box: Sendable {
        let handler: @Sendable (Value) -> Void
        init(_ handler: @escaping @Sendable (Value) -> Void) { self.handler = handler }
    }

    private let box = Mutex<Box?>(nil)

    func set(_ handler: @escaping @Sendable (Value) -> Void) {
        let new = Box(handler)
        box.withLock { $0 = new }
    }

    func send(_ value: Value) {
        let current = box.withLock { $0 }
        current?.handler(value)
    }
}

import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import Synchronization

/// A camera stand-in for the simulator and tests.
///
/// Draws a moving bar, the frame number and the camera's wall-clock time. On the monitor the
/// shown clock can be compared with a real clock to check the delay.
public final class SyntheticVideoSource: Sendable {
    public let width: Int
    public let height: Int
    public let framesPerSecond: Int

    private struct State {
        var timer: DispatchSourceTimer?
        var frameIndex = 0
    }

    // Creating these per frame costs more than drawing the frame. Frames are drawn one at a time.
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.S"
        return formatter
    }()
    nonisolated(unsafe) private let largeFont: CTFont
    nonisolated(unsafe) private let smallFont: CTFont
    // CVPixelBufferPool is thread-safe.
    nonisolated(unsafe) private let pool: CVPixelBufferPool?
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "rewynd.synthetic-source", qos: .userInitiated)

    /// Written next to the frame number, so several test sources can be told apart.
    public let name: String

    public init(width: Int = 1920, height: Int = 1080, framesPerSecond: Int = 30, name: String = "Test source") {
        self.name = name
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        largeFont = CTFontCreateWithName("Menlo-Bold" as CFString, CGFloat(height) * 0.2, nil)
        smallFont = CTFontCreateWithName("Menlo-Bold" as CFString, CGFloat(height) * 0.06, nil)
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        self.pool = pool
    }

    /// Delivers frames at the configured rate until `stop()`.
    public func start(handler: @escaping @Sendable (CapturedFrame) -> Void) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let interval = DispatchTimeInterval.nanoseconds(1_000_000_000 / framesPerSecond)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let index = self.state.withLock { state -> Int in
                defer { state.frameIndex += 1 }
                return state.frameIndex
            }
            let time = CMClockGetTime(CMClockGetHostTimeClock())
            if let frame = self.makeFrame(index: index, presentationTime: time) {
                handler(frame)
            }
        }
        let previous = state.withLock { state -> DispatchSourceTimer? in
            defer { state.timer = timer }
            return state.timer
        }
        previous?.cancel()
        timer.resume()
    }

    public func stop() {
        state.withLock { state in
            state.timer?.cancel()
            state.timer = nil
        }
    }

    /// Renders one frame. Public so tests can drive the source without a timer.
    public func makeFrame(index: Int, presentationTime: CMTime, date: Date = Date()) -> CapturedFrame? {
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        draw(in: context, index: index, date: date)
        return CapturedFrame(pixelBuffer: buffer, presentationTime: presentationTime, rotation: 0)
    }

    private func draw(in context: CGContext, index: Int, date: Date) {
        let w = CGFloat(width)
        let h = CGFloat(height)
        let seconds = Double(index) / Double(framesPerSecond)

        // Background slowly changes hue so motion and freezes are easy to spot.
        let hue = CGFloat(seconds.truncatingRemainder(dividingBy: 20) / 20)
        context.setFillColor(Self.color(hue: hue, saturation: 0.35, brightness: 0.25))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // A bar sweeping left to right once per second.
        let phase = CGFloat(index % framesPerSecond) / CGFloat(framesPerSecond)
        context.setFillColor(CGColor(red: 1, green: 0.8, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: phase * (w - 60), y: 0, width: 60, height: h * 0.12))

        // A grid of squares, one lit per frame within the second.
        let cell = w / CGFloat(framesPerSecond)
        for column in 0..<framesPerSecond {
            let lit = column == index % framesPerSecond
            context.setFillColor(lit ? CGColor(red: 1, green: 1, blue: 1, alpha: 1) : CGColor(red: 1, green: 1, blue: 1, alpha: 0.15))
            context.fill(CGRect(x: CGFloat(column) * cell + 2, y: h * 0.14, width: cell - 4, height: cell - 4))
        }

        drawText(timeFormatter.string(from: date), in: context, at: CGPoint(x: w * 0.06, y: h * 0.45), font: largeFont)
        drawText("Frame \(index)  ·  \(name)", in: context, at: CGPoint(x: w * 0.06, y: h * 0.3), font: smallFont)
    }

    private func drawText(_ text: String, in context: CGContext, at point: CGPoint, font: CTFont) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = point
        CTLineDraw(line, context)
    }

    private static func color(hue: CGFloat, saturation: CGFloat, brightness: CGFloat) -> CGColor {
        // HSV to RGB.
        let h = hue * 6
        let sector = Int(h) % 6
        let f = h - CGFloat(Int(h))
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - f * saturation)
        let t = brightness * (1 - (1 - f) * saturation)
        let (r, g, b): (CGFloat, CGFloat, CGFloat) = switch sector {
        case 0: (brightness, t, p)
        case 1: (q, brightness, p)
        case 2: (p, brightness, t)
        case 3: (p, q, brightness)
        case 4: (t, p, brightness)
        default: (brightness, p, q)
        }
        return CGColor(red: r, green: g, blue: b, alpha: 1)
    }
}

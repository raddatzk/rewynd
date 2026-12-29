import Buffer
import SwiftUI

/// Replay: way back, frame steps, play/pause, auto-replay and speed on top; below them the
/// filmstrip of the window with handles for start and end and the playhead on it.
struct ReplayControls<Trailing: View>: View {
    var model: MonitorModel
    var state: LoopState
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    backButton
                    Spacer(minLength: 8)
                    transport
                    autoRepeat
                    Spacer(minLength: 8)
                    speed
                    trailing()
                }
                VStack(spacing: 10) {
                    HStack(spacing: 16) {
                        backButton
                        Spacer()
                        trailing()
                    }
                    HStack(spacing: 16) {
                        transport
                        autoRepeat
                        Spacer(minLength: 8)
                        speed
                    }
                }
            }
            FilmstripScrubber(model: model, state: state)
        }
        .tint(Theme.loop)
    }

    private var backButton: some View {
        Button {
            model.select(model.mode == .live ? .live : .delayed)
        } label: {
            Label(model.mode == .live ? String(localized: "Zurück zu Live") : String(localized: "Zurück zum Delay"),
                  systemImage: "arrow.uturn.backward")
                .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .tint(Theme.text)
    }

    private var transport: some View {
        HStack(spacing: 18) {
            Button { model.stepLoop(by: -1) } label: {
                Image(systemName: "backward.frame.fill")
            }
            .accessibilityLabel("Ein Bild zurück")
            Button { model.setLoopPaused(!state.isPaused) } label: {
                Image(systemName: state.isPaused ? "play.fill" : "pause.fill")
                    .font(.title2)
                    .frame(width: 52, height: 52)
                    .foregroundStyle(Theme.onLoop)
                    .background(Theme.loop, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.isPaused ? String(localized: "Abspielen") : String(localized: "Pause"))
            Button { model.stepLoop(by: 1) } label: {
                Image(systemName: "forward.frame.fill")
            }
            .accessibilityLabel("Ein Bild vor")
        }
        .font(.title3)
    }

    /// Filled when on, outlined when off: the shape tells it, not only the colour.
    private var autoRepeat: some View {
        let isOn = state.autoRepeat
        return Button {
            model.setLoopAutoRepeat(!isOn)
        } label: {
            Label("Auto-Replay", systemImage: "repeat")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .foregroundStyle(isOn ? Theme.onLoop : Theme.textSecondary)
                .background {
                    if isOn {
                        Capsule().fill(Theme.loop)
                    } else {
                        Capsule().strokeBorder(Theme.line, lineWidth: 1.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityHint("Startet am Ende wieder von vorn")
    }

    private var speed: some View {
        Picker("Tempo", selection: Binding(get: { state.rate }, set: { model.setLoopRate($0) })) {
            Text("¼×").tag(0.25)
            Text("½×").tag(0.5)
            Text("1×").tag(1.0)
            Text("2×").tag(2.0)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 220)
    }
}

/// The replay window as pictures. Handles set where the replay starts and ends; tapping or
/// dragging anywhere else moves the playhead.
struct FilmstripScrubber: View {
    var model: MonitorModel
    var state: LoopState
    @State private var dragStart: Double?
    @State private var dragEnd: Double?
    @State private var scrub: Double?
    @State private var wasPaused = false
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 56
    private let handleWidth: CGFloat = 16
    private let minimumLength = LoopState.minimumRange.seconds

    private var duration: Double { max(state.duration.seconds, 0.1) }
    private var start: Double { dragStart ?? state.rangeStart.seconds }
    private var end: Double { dragEnd ?? state.rangeEnd.seconds }
    private var position: Double { min(max(scrub ?? state.position.seconds, start), end) }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .topLeading) {
                    pictures(width: width)
                        .gesture(scrubGesture(width: width))
                        .accessibilityElement()
                        .accessibilityLabel("Position im Replay")
                        .accessibilityHint(model.filmstripCamera.map { String(localized: "Bilder von \($0.name)") } ?? "")
                        .accessibilityValue(secondsText(position - start))
                        .accessibilityAdjustableAction { direction in
                            model.stepLoop(by: direction == .increment ? 5 : -5)
                        }
                    shade(from: 0, to: x(start, width))
                    shade(from: x(end, width), to: width)
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Theme.loop, lineWidth: 3)
                        .frame(width: max(x(end, width) - x(start, width), handleWidth * 2), height: height)
                        .offset(x: x(start, width))
                        .allowsHitTesting(false)
                    playhead
                        .offset(x: x(position, width) - 6)
                        .allowsHitTesting(false)
                    handle(isStart: true, width: width)
                        .offset(x: x(start, width) - 14)
                    handle(isStart: false, width: width)
                        .offset(x: x(end, width) - 30)
                }
            }
            .frame(height: height)
            .coordinateSpace(.named("filmstrip"))

            HStack {
                Text(relativeText(start))
                Spacer()
                if let camera = model.filmstripCamera {
                    // In the grid: whose pictures these are. Enlarging a camera makes it the leader.
                    Label(camera.name, systemImage: "film")
                        .lineLimit(1)
                    Text(verbatim: "·")
                }
                Text("\(secondsText(position - start)) / \(secondsText(end - start))")
                    .foregroundStyle(Theme.text)
                Spacer()
                Text(relativeText(end))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Theme.textSecondary)
            .accessibilityHidden(true)
        }
    }

    // MARK: Parts

    private func pictures(width: CGFloat) -> some View {
        let pictures = model.filmstrip
        return HStack(spacing: 0) {
            if pictures.isEmpty {
                Theme.surface
            } else {
                ForEach(pictures) { picture in
                    Image(decorative: picture.image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width / CGFloat(pictures.count), height: height)
                        .clipped()
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private func shade(from left: CGFloat, to right: CGFloat) -> some View {
        Theme.background.opacity(0.65)
            .frame(width: max(right - left, 0), height: height)
            .offset(x: left)
            .allowsHitTesting(false)
    }

    private var playhead: some View {
        VStack(spacing: 0) {
            Capsule().fill(Theme.text).frame(width: 12, height: 6)
            Rectangle().fill(Theme.text).frame(width: 3)
        }
        .frame(width: 12, height: height + 6)
        .offset(y: -6)
    }

    /// 44 points wide to hit, 16 drawn: grip lines on the replay tone.
    private func handle(isStart: Bool, width: CGFloat) -> some View {
        ZStack {
            UnevenRoundedRectangle(cornerRadii: isStart
                                   ? .init(topLeading: 6, bottomLeading: 6)
                                   : .init(bottomTrailing: 6, topTrailing: 6))
                .fill(Theme.loop)
                .frame(width: handleWidth, height: height)
            VStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    Capsule().fill(Theme.onLoop).frame(width: 6, height: 2)
                }
            }
        }
        .frame(width: 44, height: height)
        .contentShape(Rectangle())
        .gesture(handleGesture(isStart: isStart, width: width))
        .accessibilityElement()
        .accessibilityLabel(isStart ? String(localized: "Start des Replays") : String(localized: "Ende des Replays"))
        .accessibilityValue(relativeText(isStart ? start : end))
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 0.5 : -0.5
            if isStart {
                model.setLoopRange(start: start + delta, end: end)
            } else {
                model.setLoopRange(start: start, end: end + delta)
            }
        }
    }

    // MARK: Gestures

    private func handleGesture(isStart: Bool, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("filmstrip"))
            .onChanged { value in
                beginInteraction()
                let time = time(at: value.location.x, width: width)
                if isStart {
                    let newStart = min(time, end - minimumLength)
                    dragStart = max(newStart, 0)
                    model.setLoopRange(start: dragStart!, end: end)
                    model.seekLoop(to: dragStart!)
                } else {
                    let newEnd = max(time, start + minimumLength)
                    dragEnd = min(newEnd, duration)
                    model.setLoopRange(start: start, end: dragEnd!)
                    model.seekLoop(to: dragEnd!)
                }
            }
            .onEnded { _ in
                dragStart = nil
                dragEnd = nil
                endInteraction()
            }
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("filmstrip"))
            .onChanged { value in
                beginInteraction()
                let time = min(max(time(at: value.location.x, width: width), start), end)
                scrub = time
                model.seekLoop(to: time)
            }
            .onEnded { _ in
                scrub = nil
                endInteraction()
            }
    }

    /// The picture holds still while a finger is on the strip.
    private func beginInteraction() {
        guard dragStart == nil, dragEnd == nil, scrub == nil else { return }
        wasPaused = state.isPaused
        model.setLoopPaused(true)
    }

    private func endInteraction() {
        model.setLoopPaused(wasPaused)
    }

    // MARK: Geometry and text

    private func x(_ time: Double, _ width: CGFloat) -> CGFloat {
        CGFloat(time / duration) * width
    }

    private func time(at x: CGFloat, width: CGFloat) -> Double {
        min(max(Double(x / max(width, 1)) * duration, 0), duration)
    }

    private func secondsText(_ seconds: Double) -> String {
        "\(max(seconds, 0).formatted(.number.precision(.fractionLength(1)))) s"
    }

    /// Relative to the end of the window: the moment the replay started.
    private func relativeText(_ time: Double) -> String {
        let back = duration - time
        return back < 0.05 ? secondsText(0) : "−\(secondsText(back))"
    }
}

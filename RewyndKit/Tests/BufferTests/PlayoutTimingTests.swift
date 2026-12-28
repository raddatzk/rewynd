import Media
import Testing
@testable import Buffer

@Suite("PlayoutTiming")
struct PlayoutTimingTests {
    let frame: Int64 = 33_333_333

    @Test func burstsArePlayedAtTheirOriginalPace() {
        var timing = PlayoutTiming()
        var previous: Timestamp?
        for i in 0..<300 {
            let pts = Int64(i) * frame
            // Ten frames are held back and arrive together when the tenth is captured.
            let arrival = Timestamp(nanoseconds: (Int64(i / 10) * 10 + 9) * frame + 5_000_000)
            let playout = timing.playoutTime(presentationTime: pts, arrival: arrival)
            #expect(playout >= arrival)
            if let previous {
                #expect(playout - previous == .nanoseconds(frame))
            }
            previous = playout
        }
    }

    @Test func aLateFramePushesTheTimelineBack() {
        var timing = PlayoutTiming()
        let start = Timestamp(nanoseconds: 10_000_000_000)
        #expect(timing.playoutTime(presentationTime: 0, arrival: start) == start)
        let late = start + .nanoseconds(frame) + .milliseconds(200)
        #expect(timing.playoutTime(presentationTime: frame, arrival: late) == late)
        // The next frame on time keeps the later timeline.
        let onTime = start + .nanoseconds(2 * frame)
        #expect(timing.playoutTime(presentationTime: 2 * frame, arrival: onTime) == late + .nanoseconds(frame))
    }

    @Test func framesFarAheadReanchor() {
        var timing = PlayoutTiming()
        _ = timing.playoutTime(presentationTime: 0, arrival: Timestamp(nanoseconds: 5_000_000_000))
        // Presentation time jumps 3 s ahead of real time.
        let arrival = Timestamp(nanoseconds: 5_100_000_000)
        let playout = timing.playoutTime(presentationTime: 3_100_000_000, arrival: arrival)
        #expect(playout == arrival)
    }

    @Test func neverGoesBackwards() {
        var timing = PlayoutTiming()
        let first = timing.playoutTime(presentationTime: 10 * frame, arrival: Timestamp(nanoseconds: 1_000_000_000))
        timing.reset()
        let second = timing.playoutTime(presentationTime: 0, arrival: Timestamp(nanoseconds: 900_000_000))
        #expect(second >= first)
    }
}

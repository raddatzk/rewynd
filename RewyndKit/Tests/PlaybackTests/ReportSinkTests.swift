import Synchronization
import Testing
@testable import Playback

@Suite("ReportSink")
struct ReportSinkTests {
    /// Regression: the callback used to sit directly in a Mutex, which grew a thunk per access
    /// and overflowed the stack after a few thousand reports.
    @Test func survivesAMillionReports() {
        let sink = ReportSink<Int>()
        let total = Atomic<Int>(0)
        sink.set { value in total.add(value, ordering: .relaxed) }
        for _ in 0..<1_000_000 {
            sink.send(1)
        }
        #expect(total.load(ordering: .relaxed) == 1_000_000)
    }

    @Test func usesTheLatestHandler() {
        let sink = ReportSink<Int>()
        let first = Atomic<Int>(0)
        let second = Atomic<Int>(0)
        sink.send(1)
        sink.set { first.add($0, ordering: .relaxed) }
        sink.send(1)
        sink.set { second.add($0, ordering: .relaxed) }
        sink.send(1)
        #expect(first.load(ordering: .relaxed) == 1)
        #expect(second.load(ordering: .relaxed) == 1)
    }
}

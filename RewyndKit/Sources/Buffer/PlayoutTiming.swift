import Media

/// Turns arrival times into smooth playout times.
///
/// Wi-Fi, and peer-to-peer Wi-Fi in particular, delivers frames in bursts. Playing frames by
/// arrival would reproduce that stutter. Instead every frame is placed at
/// `presentationTime + offset`, where the offset maps the camera's clock onto the monitor's.
///
/// The offset only moves later: a frame that arrives later than its slot pushes the timeline
/// back, so no frame is ever due before it has arrived. If frames start arriving far ahead of
/// their slots (camera clock drift, a jump in presentation times), the offset is reset.
struct PlayoutTiming: Sendable {
    /// How far ahead of its slot a frame may arrive before the timeline is re-anchored.
    static let maximumLead: Duration = .seconds(1)

    private var offset: Int64?
    private var lastPlayout: Timestamp?

    mutating func reset() {
        offset = nil
    }

    mutating func playoutTime(presentationTime: Int64, arrival: Timestamp) -> Timestamp {
        let candidate = arrival.nanoseconds &- presentationTime
        if let current = offset {
            if candidate > current {
                offset = candidate
            } else if current &- candidate > Self.maximumLead.nanoseconds {
                offset = candidate
            }
        } else {
            offset = candidate
        }
        var playout = Timestamp(nanoseconds: presentationTime &+ offset!)
        // Never go backwards, so the buffer stays sorted by playout time.
        if let last = lastPlayout, playout < last {
            playout = last
        }
        lastPlayout = playout
        return playout
    }
}

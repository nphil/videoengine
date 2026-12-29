import Foundation

/// When a paced run may read on. Up to `lead` seconds ahead of the playhead it always may, and while the player waits for
/// data: whatever it waits for, more output is what ends the wait.
///
/// Past the lead only the playlist counts. AVPlayer reads one that does not grow every half target duration and gives up on
/// it for good after some 49 s, playing or paused: it plays what it has loaded and then waits, or fails the item with -12888
/// (field logs, 2026-11-08 and 2026-11-20; measured with AVPlayer on macOS 27, 2026-12-28). Only a new segment counts, not a
/// comment or a date range. So a playlist that has stood still for a while gets one: after a target duration while the
/// playhead moves, after `pausedStill` while it stands. What a pause or a move back put on top of the lead shrinks again,
/// as a segment is shorter than the time to the next.
struct PaceGate: Sendable {
    /// Leaves 24 of the 49 s for making the segment over a slow link and for the player's next look at the playlist. With a
    /// segment every 41 s an item paused for five minutes played on at once (AVPlayer on macOS 26, 2026-12-28).
    static let pausedStill: TimeInterval = 25
    /// The lead a source gets however much memory it takes. AVPlayer seeks no nearer than three target durations to the
    /// end of a growing playlist, so with less a skip of 10 s ahead would need a new run.
    static let leastLead: TimeInterval = 55

    var lead: TimeInterval
    let targetDuration: TimeInterval
    private var segments = 0
    private var grownAt: TimeInterval = 0
    private var playhead: TimeInterval = 0
    private var movedAt: TimeInterval = 0

    init(lead: TimeInterval, targetDuration: TimeInterval) {
        self.lead = lead
        self.targetDuration = targetDuration
    }

    /// - Parameters:
    ///   - segments: How many the playlist lists.
    ///   - now: A monotonic clock, in seconds.
    mutating func allows(
        produced: TimeInterval, playhead: TimeInterval, playerWaiting: Bool, segments: Int, now: TimeInterval
    ) -> Bool {
        if segments != self.segments { (self.segments, grownAt) = (segments, now) }
        if playhead != self.playhead { (self.playhead, movedAt) = (playhead, now) }
        if playerWaiting || produced - playhead <= lead { return true }
        // Reports of a moving playhead come every second or sooner.
        return now - grownAt >= (now - movedAt < 2 ? targetDuration : Self.pausedStill)
    }

    /// Twice `base` over a far link (100 ms or more to the first byte) or one with less than the media's
    /// rate to spare, where refilling after a dropout is slow, so more of the dropout is ridden out from
    /// output already made. On any other link no more than what `memoryBytes` hold next to `reserve` seconds, so the
    /// output stays off the disk, but `leastLead` at least.
    static func lead(
        base: TimeInterval, latency: TimeInterval?, bytesPerSecond: Double?, mediaBytesPerSecond: Double?,
        memoryBytes: Int, reserve: TimeInterval
    ) -> TimeInterval {
        if let latency, latency >= 0.1 { return base * 2 }
        guard let mediaBytesPerSecond, mediaBytesPerSecond > 0 else { return base }
        if let bytesPerSecond, bytesPerSecond < mediaBytesPerSecond * 2 { return base * 2 }
        return min(base, max(leastLead, Double(memoryBytes) / mediaBytesPerSecond - reserve))
    }
}

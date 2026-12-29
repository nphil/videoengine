import Testing
@testable import VideoEngine

/// Pacing against a model of AVPlayer on the remux's live playlist: it loads listed segments at four times real time up to
/// 60 s ahead, reads the playlist again a target duration after it grew and every half one while it does not, and gives up
/// on it for good once it has stood still for four target durations (with one of 11 s it took 49 s on macOS 27, 2026-12-28,
/// and on iOS a paused item failed 46 and 50 s after the pause, field log, 2026-11-20).
struct PaceGateTests {
    private struct Player {
        static let target: Double = 10
        var playhead = 0.0
        /// End of the buffered media from the playhead on.
        var loaded = 0.0
        /// End of the segments in the player's copy of the playlist, and when it found the last of them.
        var listed = 0.0
        var grew = 0.0
        var nextRead = 0.0
        var playing = true
        var gaveUp = false

        var waiting: Bool { playing && loaded - playhead < 0.05 }

        mutating func step(now: Double, dt: Double, served: Double) {
            if !gaveUp, now >= nextRead {
                nextRead = now + (served == listed ? Self.target / 2 : Self.target)
                if served != listed { (listed, grew) = (served, now) }
                gaveUp = now - grew > 4 * Self.target
            }
            if !gaveUp, loaded < listed { loaded = min(listed, loaded + 4 * dt, playhead + 60) }
            if playing { playhead = min(loaded, playhead + dt) }
        }

        mutating func seek(to time: Double) {
            playhead = time
            loaded = time
        }
    }

    private typealias Rule = (_ produced: Double, _ playhead: Double, _ waiting: Bool, _ segments: Int, _ now: Double) -> Bool

    /// The remux reading at eight times real time while allowed. A segment runs from one keyframe to the next, whose
    /// packet ends it.
    private struct Simulation {
        let segment: Double
        var reportsWaiting = false
        let allows: Rule
        var player = Player()
        var produced = 0.0
        var now = 0.0
        /// Longest times the player waited for data and the playlist stood still since `resetTimes()`.
        var longestWait = 0.0
        var longestStill = 0.0
        private var waitingSince: Double?
        private var grownAt = 0.0

        var segments: Int { Int(produced / segment) }
        var ahead: Double { produced - player.playhead }

        init(segment: Double, reportsWaiting: Bool = false, allows: @escaping Rule) {
            self.segment = segment
            self.reportsWaiting = reportsWaiting
            self.allows = allows
        }

        mutating func run(for seconds: Double) {
            let dt = 0.1
            for _ in 0..<Int((seconds / dt).rounded()) {
                let before = segments
                if allows(produced, player.playhead, reportsWaiting && player.waiting, before, now) { produced += 8 * dt }
                if segments != before { grownAt = now }
                longestStill = max(longestStill, now - grownAt)
                player.step(now: now, dt: dt, served: Double(segments) * segment)
                now += dt
                if player.waiting {
                    let since = waitingSince ?? now
                    waitingSince = since
                    longestWait = max(longestWait, now - since)
                } else {
                    waitingSince = nil
                }
            }
        }

        mutating func resetTimes() {
            longestWait = 0
            longestStill = 0
            waitingSince = nil
        }
    }

    private static func gated() -> Rule {
        var gate = PaceGate(lead: 75, targetDuration: Player.target)
        return { gate.allows(produced: $0, playhead: $1, playerWaiting: $2, segments: $3, now: $4) }
    }

    /// The keyframe distances of a Blu-ray, of streaming video and of an encode at its longest.
    private static let segments = [1.0, 4, 10]

    /// The field case, with only the playhead reported by the consumer.
    @Test(arguments: segments) func backwardSeekWithinTheRunKeepsPlaying(segment: Double) {
        var paced = Simulation(segment: segment, allows: Self.gated())
        paced.run(for: 300)
        let target = paced.player.playhead - 100
        paced.player.seek(to: target)
        paced.resetTimes()
        paced.run(for: 600)
        #expect(paced.longestWait < 2)
        #expect(paced.longestStill < 12)
        #expect(paced.player.playhead - target > 595)
        // Of the 100 s it was too far ahead then, the longest segments leave the most.
        #expect(paced.ahead < (segment == 10 ? 125 : 75 + segment + 1))
    }

    /// Seeking back again and again, as a scrubbing viewer does, never leaves production waiting for a
    /// playhead that is far behind what it has produced.
    @Test(arguments: segments) func repeatedBackwardSeeksKeepPlaying(segment: Double) {
        var sim = Simulation(segment: segment, allows: Self.gated())
        sim.run(for: 400)
        for step in [90.0, 40.0, 150.0] {
            sim.player.seek(to: max(0, sim.player.playhead - step))
            sim.resetTimes()
            let from = sim.player.playhead
            sim.run(for: 120)
            #expect(sim.longestWait < 2)
            #expect(sim.player.playhead - from > 115)
        }
    }

    /// Paused in Picture in Picture by an audio interruption (field log, 2026-11-20), then resumed with the
    /// buffer dropped.
    @Test(arguments: segments) func aLongPauseKeepsTheItemAliveAndResumesPlaying(segment: Double) {
        var sim = Simulation(segment: segment, reportsWaiting: true, allows: Self.gated())
        sim.run(for: 200)
        sim.player.playing = false
        sim.resetTimes()
        sim.run(for: 600)
        #expect(!sim.player.gaveUp)
        #expect(sim.longestStill < 28)
        // One segment for each 25 s, one under way and one as it began.
        #expect(sim.ahead <= 75 + (600 / PaceGate.pausedStill + 2) * segment)
        sim.player.loaded = sim.player.playhead
        sim.player.playing = true
        let resumedAt = sim.player.playhead
        sim.resetTimes()
        sim.run(for: 120)
        #expect(sim.longestWait < 2)
        #expect(sim.player.playhead - resumedAt > 115)
    }

    /// What the gate is for: production that only waits for the playhead loses the player.
    @Test func theLeadAloneStarvesThePlayer() {
        let leadAlone: Rule = { produced, playhead, _, _, _ in produced - playhead <= 75 }
        var back = Simulation(segment: 4, allows: leadAlone)
        back.run(for: 300)
        back.player.seek(to: back.player.playhead - 100)
        back.resetTimes()
        back.run(for: 600)
        #expect(back.longestWait > 400)

        var paused = Simulation(segment: 4, allows: leadAlone)
        paused.run(for: 200)
        paused.player.playing = false
        paused.run(for: 60)
        #expect(paused.player.gaveUp)
    }

    @Test func leadDoublesOverAFarOrNarrowLinkAndElsewhereFitsInMemory() {
        func lead(latency: Double = 0.01, link: Double = 100e6, media: Double, memory: Int = 800_000_000) -> Double {
            PaceGate.lead(base: 75, latency: latency, bytesPerSecond: link, mediaBytesPerSecond: media, memoryBytes: memory, reserve: 40)
        }
        #expect(lead(media: 1.4e6) == 75)
        #expect(lead(latency: 0.12, media: 1.4e6) == 150)
        #expect(lead(link: 2e6, media: 1.4e6) == 150)
        // 100 s of an 80 Mbit/s film fit, the 40 behind and under way among them; of a faster one or in less, not even that.
        #expect(lead(media: 8e6) == 60)
        #expect(lead(media: 8e6, memory: 100_000_000) == 55)
        #expect(lead(latency: 0.12, media: 8e6, memory: 100_000_000) == 150)
    }
}

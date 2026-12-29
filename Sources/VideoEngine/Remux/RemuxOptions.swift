import Foundation
import LoopbackHLS

/// The sample entry an HEVC stream gets in the MP4 output.
public struct HEVCTag: Sendable, Equatable {
    /// Four-character code to force, or nil to let the muxer choose (it picks "hev1").
    public var fourCC: String?

    public init(fourCC: String?) {
        self.fourCC = fourCC
    }

    public static let muxerDefault = HEVCTag(fourCC: nil)
    /// Parameter sets only in the sample entry; the form Apple documents for HLS.
    public static let hvc1 = HEVCTag(fourCC: "hvc1")
    /// Parameter sets allowed in-band as well.
    public static let hev1 = HEVCTag(fourCC: "hev1")
}

public struct RemuxOptions: Sendable {
    /// Sample entry for HEVC that is not Dolby Vision profile 5, which is always `dvh1`.
    public var hevcTag: HEVCTag = .hvc1
    public var dolbyVision: DolbyVisionMode = .automatic
    /// The Dolby Vision record to write when the source carries none, such as one built from the media
    /// server's profile, level and layer fields.
    public var dolbyVisionFallback: DolbyVisionConfiguration?
    /// The audio stream to play and which codecs are copied rather than re-encoded to AAC.
    public var audio = AudioPolicy()
    /// Sidecar text subtitles (read with `SubtitleFile.read`), offered next to the source's own.
    public var sidecarSubtitles: [SidecarSubtitles] = []
    /// Also offers each picture subtitle stream (PGS, DVB, VobSub) as a WebVTT rendition named
    /// "<name> (text from picture)", so AVPlayer shows it in Picture in Picture and over AirPlay, where the
    /// app's own overlay is not drawn. The cues are the text Vision reads from the pictures, with their
    /// start and end times: lossy, and read in the background at utility priority, so a rendition's slots
    /// are listed later than the video. The `overlay` track is unchanged. Off by default. Added in v2.2.0.
    public var bitmapSubtitleText = false
    /// MP4 muxer options; they override the run's own (`strict`, `use_editlist`).
    public var muxerOptions: [String: String] = [:]
    /// Added to the run's movflags: `frag_keyframe+empty_moov+default_base_moof`, with `delay_moov` when
    /// AC-3 or E-AC-3 is copied and `write_colr` for Dolby Vision profile 5.
    public var extraMovflags: [String] = []
    public var ioBufferBytes = 256 << 10
    /// How far production may run ahead of the playhead before it waits; twice this over a far or narrow
    /// link (`PaceGate`).
    public var paceLeadSeconds: TimeInterval = 75
    /// Smaller sources are remuxed to the end without pacing, so scrubbing never waits on them.
    public var paceMinSourceBytes: Int64 = 200 << 20
    /// How much output may be held in memory; past it, blocks go to a file in `tempDirectory`. Nil is a quarter of
    /// what the system still allows the app, 1 GB at most (v3.3.0).
    public var memoryBytes: Int?
    /// Seconds allowed for opening the source and reading its stream info.
    public var openTimeout: TimeInterval = 30
    /// Seconds without a new packet before the run fails with `.timedOut`.
    public var stallTimeout: TimeInterval = 20
    /// Whether `start(at:)` and `seek(to:)` return the multivariant playlist, which declares the codecs,
    /// resolution and dynamic range up front, or the media playlist alone.
    public var multivariantPlaylist = true
    public var tempDirectory = FileManager.default.temporaryDirectory
    public var tempFilePrefix = "videoengine-stream-"

    public init() {}
}

public struct RemuxProgress: Sendable, Equatable {
    /// Everything produced so far, held or not.
    public var bytesWritten: Int64
    /// Media time produced so far, on the output timeline (0 at the run's start point).
    public var mediaSeconds: TimeInterval
    /// How much of `mediaSeconds` the playlist lists (v3.2.0): the segments written to their end. It trails by up
    /// to one segment, which a file with a keyframe every 10 s makes 10 s long, and a player plays no further than
    /// this until it reads the playlist again.
    public var sealedSeconds: TimeInterval = 0
    /// The playlist's target duration, after which a player reads it again; 0 until the source is open (v3.2.0).
    public var targetDuration: TimeInterval = 0
    /// Output before this was released once the playhead had passed it: a player can go back to here and no further,
    /// though the playlist still lists the rest (v3.3.0). `seekReusing(to:)` knows; an app that seeks the item
    /// itself has to look.
    public var heldFromSeconds: TimeInterval = 0
    /// The player asked for released output, as Picture in Picture's skip back can make it do. It goes on asking for
    /// 30 s and then pauses where it was; either seek of its position makes a new run (v3.3.0).
    public var wantsReleased = false
    /// Output held in memory and on disk now, and everything that went to disk so far (v3.3.0).
    public var memoryBytes = 0
    public var diskBytes = 0
    public var spilledBytes: Int64 = 0
    public var packets: Int
    /// True while production waits for the playhead.
    public var isPaced: Bool
    /// The source's recent download rate (`ByteRangeSource.bytesPerSecond`); nil for a local file.
    public var sourceBytesPerSecond: Double?
    /// The source's time to first byte (`ByteRangeSource.latency`); nil for a local file.
    public var sourceLatency: TimeInterval?
    /// True while the run waits on its source (`ByteRangeSource.isFetching`). A player waiting on a run
    /// whose output stays put while this is false waits on something that will not come.
    public var isFetching: Bool
    /// True while the source waits for the link to come back (`ByteRangeSource.isReconnecting`).
    public var isReconnecting: Bool
    /// True once the run has written everything and finished successfully (v2.2.0), the moment
    /// `RemuxEvent.finished` is sent, and from then on. False for a run that failed or was stopped
    /// first. A run that is finished is not stuck: never restart it for a lack of progress.
    public var isFinished: Bool

    public init(
        bytesWritten: Int64 = 0, mediaSeconds: TimeInterval = 0, packets: Int = 0, isPaced: Bool = false,
        sourceBytesPerSecond: Double? = nil, sourceLatency: TimeInterval? = nil, isFetching: Bool = false,
        isReconnecting: Bool = false, isFinished: Bool = false
    ) {
        self.bytesWritten = bytesWritten
        self.mediaSeconds = mediaSeconds
        self.packets = packets
        self.isPaced = isPaced
        self.sourceBytesPerSecond = sourceBytesPerSecond
        self.sourceLatency = sourceLatency
        self.isFetching = isFetching
        self.isReconnecting = isReconnecting
        self.isFinished = isFinished
    }
}

public enum RemuxEvent: Sendable {
    case opened(MediaInfo)
    /// The init segment is written. `videoSampleEntry` (hvc1, hev1, avc1, ...) is the first thing to check
    /// when the picture stays black.
    case headerWritten(initBytes: Int, videoSampleEntry: String?)
    /// The output timeline starts at movie time `origin`: the earliest first timestamp of the copied
    /// streams, relative to the container's start. Subtitles and chapters on the movie timeline line up
    /// with the output once shifted by it.
    case timeline(origin: TimeInterval)
    /// Sent at most twice a second.
    case progress(RemuxProgress)
    case finished(RemuxProgress)
    /// The run was ended by `stop()` or replaced by `seek(to:)`.
    case stopped(RemuxProgress)
    case failed(VideoEngineError, RemuxProgress)
}

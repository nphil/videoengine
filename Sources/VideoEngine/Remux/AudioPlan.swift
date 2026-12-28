import Foundation

/// Which audio stream a run plays and how it gets into the MP4.
public struct AudioPolicy: Sendable, Equatable {
    /// Stream index of the audio the viewer picked. Nil takes the stream flagged default, else the first.
    public var preferredIndex: Int?
    /// Codecs copied when their gate passes; everything else is re-encoded to AAC (or E-AC-3 5.1, see
    /// `surroundCodec`).
    public var copyable: Set<String>
    /// AAC bit rate for re-encoded mono and stereo.
    public var stereoBitRate: Int
    /// AAC bit rate for re-encoded 5.1, which is what anything above two channels becomes.
    public var surroundBitRate: Int
    /// E-AC-3 with more than six channels keeps its 5.1 core: the MP4 muxer cannot describe a 7.1
    /// dependent substream or a second independent one.
    public var eac3Core: Bool
    /// What re-encoded audio above two channels becomes (v2.2.0+). The default is AAC; `.eac3` makes it
    /// E-AC-3 5.1 at `eac3BitRate`. Stereo and mono stay AAC. The retry after a copy that broke the muxer
    /// is always AAC.
    public var surroundCodec: SurroundCodec = .aac
    /// E-AC-3 bit rate for re-encoded 5.1 when `surroundCodec` is `.eac3` (v2.2.0+).
    public var eac3BitRate: Int = 640_000
    /// Delay, dialogue lift and night mode (v2.2.0+). Shaping runs only on re-encoded audio, so setting any
    /// of it re-encodes a stream that would have been copied.
    public var shaping = AudioShaping()

    /// The codec of re-encoded surround audio (v2.2.0+).
    public enum SurroundCodec: Sendable, Equatable {
        case aac
        case eac3
    }

    public init(preferredIndex: Int? = nil, copyable: Set<String> = AudioPolicy.provenCopyable,
                stereoBitRate: Int = 192_000, surroundBitRate: Int = 384_000, eac3Core: Bool = true) {
        self.preferredIndex = preferredIndex
        self.copyable = copyable
        self.stereoBitRate = stereoBitRate
        self.surroundBitRate = surroundBitRate
        self.eac3Core = eac3Core
    }

    /// Formats AVPlayer is known to play when copied. MP3, Opus, multichannel FLAC and ALAC, implicit-SBR
    /// HE-AAC and AAC with a program config element are re-encoded until a device test proves them.
    public static let provenCopyable: Set<String> = ["aac", "ac3", "eac3", "flac", "alac"]
}

/// The facts about one audio stream that its plan is decided from.
struct AudioStreamFacts: Equatable {
    var index: Int
    var codec: String
    var channels: Int
    var sampleRate: Int
    /// Bits per decoded sample, 0 when the container does not say.
    var bitsPerSample: Int
    var isDefault: Bool
    /// The AAC AudioSpecificConfig; empty for other codecs.
    var audioSpecificConfig: [UInt8] = []
    /// Audio blocks in the stream's first E-AC-3 frame; nil for other codecs and before a packet was read.
    var dolbyBlocks: Int?

    /// The blocks (256 samples each) of the E-AC-3 frame a packet starts with, 6 in most streams, or nil when it
    /// does not start with one. A frame holds 4,096 bytes at most, so 5.1 above 1,024 kbit/s needs shorter ones.
    static func dolbyBlocks(inPacket bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        // Sync word; stream type 2, substream 3, size 11; rate code 2, block code 2, mode 3, LFE 1; bitstream id 5.
        guard bytes.count > 5, bytes[0] == 0x0B, bytes[1] == 0x77, bytes[5] >> 3 > 10 else { return nil }
        // Rate code 3 halves the rate and puts another rate code where the block code would be.
        guard bytes[4] >> 6 != 3 else { return 6 }
        return [1, 2, 3, 6][Int(bytes[4] >> 4 & 3)]
    }
}

/// The one audio stream a run maps, and whether it is copied or re-encoded. HLS allows a single audio
/// track per variant, and the muxer enables only the first one anyway.
struct AudioPlan: Equatable {
    enum Action: Equatable {
        case copy
        /// The `eac3_core` filter keeps the first independent substream: 5.1 at most.
        case copyCore
        case reencode(channels: Int, bitRate: Int, encoding: Encoding = .aac)
    }

    enum Encoding: Equatable {
        case aac
        case eac3
    }

    var streamIndex: Int
    var codec: String
    var action: Action
    /// Applied while re-encoding; nil when nothing is shaped.
    var shaping: AudioShaping?

    /// The codec as the muxer receives it untouched, or nil when it is re-encoded.
    var copiedCodec: String? {
        if case .reencode = action { return nil }
        return codec
    }

    /// The codec the MP4 holds: the source's when copied, else what the encoder writes.
    var outputCodec: String {
        guard case .reencode(_, _, let encoding) = action else { return codec }
        return encoding == .eac3 ? "eac3" : "aac"
    }

    /// Whether a muxer failure before the first segment is answered by running again with AAC: the output
    /// is a copy, or E-AC-3 whose sample entry the muxer builds from the first packet.
    var retriesAsAAC: Bool { copiedCodec != nil || outputCodec == "eac3" }

    static func decide(_ streams: [AudioStreamFacts], policy: AudioPolicy, forceReencode: Bool = false) -> AudioPlan? {
        let preferred = policy.preferredIndex.flatMap { index in streams.first { $0.index == index } }
        guard let stream = preferred ?? streams.first(where: \.isDefault) ?? streams.first else { return nil }
        let surround = stream.channels > 2
        let shaping = policy.shaping.isActive ? policy.shaping : nil
        // The forced re-encode is the fallback for a copy that broke the muxer, so it stays AAC.
        let encoding: Encoding = surround && policy.surroundCodec == .eac3 && !forceReencode ? .eac3 : .aac
        var action = Action.reencode(
            channels: surround ? 6 : 2,
            bitRate: encoding == .eac3 ? policy.eac3BitRate : surround ? policy.surroundBitRate : policy.stereoBitRate,
            encoding: encoding
        )
        if !forceReencode, shaping == nil, policy.copyable.contains(stream.codec) {
            switch stream.codec {
            case "aac":
                if isPlayableAAC(stream.audioSpecificConfig) { action = .copy }
            case "eac3":
                // An MP4 sample is six blocks, so shorter frames go several to a sample, which Apple's decoder
                // refuses (`!dat`, 560226676) whichever way the muxer is fed.
                if stream.dolbyBlocks ?? 6 == 6 { action = stream.channels > 6 && policy.eac3Core ? .copyCore : .copy }
            case "flac", "alac":
                if stream.channels <= 2, stream.sampleRate <= 96_000, stream.bitsPerSample <= 24 { action = .copy }
            default:
                action = .copy
            }
        }
        return AudioPlan(streamIndex: stream.index, codec: stream.codec, action: action, shaping: shaping)
    }

    /// AAC-LC with a channel configuration, HE-AAC with explicit SBR (object type 5 or 29), or xHE-AAC
    /// (42). Implicit SBR and a program config element (configuration 0) are unproven in AVPlayer.
    /// xHE-AAC is left to the player because FFmpeg cannot decode its speech frames.
    static func isPlayableAAC(_ config: [UInt8]) -> Bool {
        func bits(_ start: Int, _ count: Int) -> Int? {
            guard (start + count + 7) / 8 <= config.count else { return nil }
            var value = 0
            for bit in start..<start + count { value = value << 1 | Int(config[bit / 8] >> UInt8(7 - bit % 8) & 1) }
            return value
        }
        guard let objectType = bits(0, 5), let frequencyIndex = bits(5, 4) else { return false }
        if objectType == 5 || objectType == 29 { return true }
        // Object type 31 escapes to 32 plus the next six bits.
        if objectType == 31 { return bits(5, 6) == 42 - 32 }
        // Frequency index 15 is followed by the rate itself in 24 bits.
        guard objectType == 2, let channels = bits(frequencyIndex == 15 ? 33 : 9, 4) else { return false }
        return channels != 0
    }
}

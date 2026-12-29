# VideoEngine

The Swift layer over the FFmpeg binaries. One
library product, `VideoEngine`, with two targets, both Swift 6 with strict
concurrency, iOS 27 and later:

- **`LoopbackHLS`**: the 127.0.0.1 HTTP server, fragment index, playlists and
  WebVTT tracks. No FFmpeg dependency.
- **`VideoEngine`**: sources, probe, remux, transcode, subtitles, hardware
  facts and diagnostics. Depends on `LoopbackHLS` and the FFmpeg binaries.

The `FFmpeg` product (the raw `Libav*` modules) is unchanged. Apps pin the
package with `exactVersion`, because any breaking public API change is a major version; additive changes are a minor version (2.1.0 adds `FrameExtractor`).

Threading: every public type is `Sendable`. Each FFmpeg run owns one dedicated
thread; state shared with callers sits behind `OSAllocatedUnfairLock`. Nothing
in the engine is `@MainActor`, and no call blocks the caller's thread.

## API

### Sources

`ByteRangeSource` is what FFmpeg reads through a custom `AVIOContext`; FFmpeg
never opens a network URL itself.

- `HTTPRangeSource(url:headers:knownLength:readAheadBytes:requestTimeout:retryWindow:)`
  sends credentials as headers (`X-Plex-Token`, `ApiKey`), never in the URL.
  A reply counts only when it is 206 with a matching `Content-Range` (or 200
  from offset 0). A failed request is retried, 0.25 s apart doubling to 2 s,
  until `retryWindow` (30 s) has passed since the first failure, then reported
  as an error, never as the end of the file; the remux's stall timeout does
  not count that wait. A change of network (Wi-Fi to cellular, a VPN coming
  up) ends the requests in flight at once instead of leaving them hung until
  `requestTimeout`. `knownLength` (Plex `Part.size`) saves the size lookup. A
  read no request covers starts a 512 KiB request, so the header, the index
  at the end and the resume point each cost one round trip; a sequential run
  doubles each request up to `readAheadBytes` and keeps two in flight, three
  from 50 ms to the first byte and four from 150 ms, since one connection
  carries less over a far link. Reads return as bytes arrive and recent
  requests stay cached. `bytesPerSecond`, `latency` (shortest recent time to
  the first byte), `isReconnecting` and `outageSeconds` describe the link
  (`RemuxProgress.sourceBytesPerSecond`, `sourceLatency`, `isReconnecting`).
  `isFetching` (`RemuxProgress.isFetching`) is true while a read is under way:
  a player waiting on a run whose output stays put while it is false waits on
  nothing, which an app can treat as stuck at once rather than after a timer.
  `RemuxProgress.isFinished` (v2.2.0+) is true once the run has written
  everything, with `.finished`, and stays true. A run started near the end
  finishes in a few seconds, before a frame shows, and its output no longer
  moves: a stall watch must treat `isFinished` as complete, never as stuck,
  and never restart a finished run.
- `FileRangeSource(fileURL:)` reads local files.
- `ByteRangeSources.make(for:headers:readAheadBytes:)` picks one by scheme.

### Probe

`MediaProbe.probe(...)` returns `MediaInfo`: container, duration, streams with
codec, language, title and dispositions, and colour and HDR details (transfer,
primaries, mastering display, content light level, Dolby Vision record).

### Remux

`RemuxSession` plays what AVPlayer cannot open by copying the source into a
growing fragmented MP4 served as HLS on 127.0.0.1.

```swift
let session = RemuxSession(
    sourceFactory: { HTTPRangeSource(url: partURL, headers: ["X-Plex-Token": token], knownLength: part.size) },
    options: options, logger: logger
)
let url = try await session.start(at: resumeTime)   // master.m3u8
for await event in session.events { … }            // opened, headerWritten, timeline, progress, finished, failed, stopped
session.updatePlayhead(item.currentTime().seconds)   // paces production
session.setPlayerWaiting(player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
let seekURL = try await session.seek(to: target)     // a new run; replace the item
session.rest()                                       // left paused for long: frees the output (v3.3.0+)
session.stop()
```

- **Output in memory (v3.3.0+).** The output is held in blocks of 4 MB
  (`StreamStore`), in memory up to `memoryBytes`: by default a quarter of what
  the system still allows the app, 64 MB to 1 GB. Blocks past that go to one
  file in `tempDirectory` whose places are used again; it loses its name as it
  is opened, so it goes with the process. A film passes through without being
  stored: what lies 20 s or more behind the playhead is released, oldest first,
  as soon as more than 320 MB are held (the limit, when that is lower). The
  first block stays, as it holds the init segment. While the system is short of
  memory the limit is 96 MB. `RemuxProgress` reports `heldFromSeconds`,
  `memoryBytes`, `diskBytes` and `spilledBytes`.
- **Going back.** The playlist lists every segment to the end, released ones
  too. AVPlayer has some 35 s behind the playhead itself; for what is older and
  gone it asks again and again for 30 s, then gives the seek up and pauses where
  it was (macOS 26, 2026-12-28; 404 and 503 alike). `seekReusing(to:)` starts a
  new run for a target before `heldFromSeconds`; an app that seeks the item
  itself must compare first. A seek it does not make (Picture in Picture's own
  skip) shows as `wantsReleased`: call `seek(to:)`.
- **Rest.** A paused item must see its playlist grow, so a pause costs data
  and memory for as long as it lasts (see Pacing). `rest()` ends production,
  closes the playlist and frees the output, while the item keeps its picture.
  It plays on only from a new run, so an app that finds `isResting` calls
  `seek(to:)` its position.
- **Timeline.** Each run's output starts at its origin, the first copied
  timestamp minus the container start time, reported as `.timeline(origin:)`
  and `timelineOrigin`. A position `t` on the item is movie time `t + origin`:
  the app shows `t + origin` and seeks the new item to `target - origin`.
- **Segments** are sealed as each fragment closes, so the first listing
  follows the first keyframe interval. `EXT-X-TARGETDURATION` is fixed per run
  (at least 10, else the longest indexed keyframe gap).
- **Multivariant playlist** (`options.multivariantPlaylist`, on by default):
  `CODECS`, `RESOLUTION`, `FRAME-RATE`, `VIDEO-RANGE` (SDR, PQ, HLG) and
  `SUPPLEMENTAL-CODECS` for Dolby Vision 8.1/8.4, read from the init segment.
- **HEVC and Dolby Vision.** HEVC is written as `hvc1`. Profile 5 becomes
  `dvh1` with the record kept (or added from `dolbyVisionFallback`, for a
  server that reports the profile but the file lacks the box), colour left
  unspecified. Profile 8 with compatibility 1 or 4 keeps its record unless
  `dolbyVision = .baseLayerOnly`. Profile 7 is stripped to its HDR10 base
  layer. Any other record is dropped.
- **Audio** (`options.audio`, `AudioPolicy`): one stream, the viewer's pick
  (`preferredIndex`), else the default, else the first. Copied: AAC-LC with a
  channel configuration, explicit-SBR HE-AAC, AC-3, E-AC-3 (above 5.1 its core
  through `eac3_core`), FLAC and ALAC up to stereo, 96 kHz and 24 bits.
  Everything else is decoded, mixed down to 5.1(side) or stereo and encoded to
  AAC (192 kbit/s stereo, 384 kbit/s 5.1, `aac_at` where available). AC-3 and
  E-AC-3 copies use `delay_moov`. E-AC-3 in frames of fewer than six blocks
  (5.1 above 1,024 kbit/s, seen at 1,536) is re-encoded too: an MP4 sample is
  six blocks, the muxer joins short frames to fill it, and Apple's decoder
  refuses the result with `!dat` (560226676, "Cannot Decode"). The first packet
  tells. File transcodes (`TranscodeRules`) go by codec alone and still copy it.
  A copy that breaks the muxer before the first
  segment is retried once as a re-encode.
- **Subtitles.** Source subtitle streams are read alongside, never muxed. Text
  (SRT, ASS, WebVTT, mov_text) becomes WebVTT renditions of the multivariant
  playlist (`/subs/<n>/index.m3u8`, fixed 10 s slots), offered by AVPlayer
  under their names. A source stream's slot is listed once the producer is
  5 s past it, since its cues arrive as the file is read; a sidecar track's
  cues are all known, so its slots are listed as soon as the video reaches
  them. A subtitle playlist request waits until the playlist lists a slot:
  AVPlayer fails the item (CoreMediaErrorDomain -12888) when a rendition it
  selects at load answers an empty live playlist.
  `options.sidecarSubtitles` adds downloaded text tracks. Picture subtitles
  (PGS, VobSub, DVB) decode to `SubtitleOverlayTrack`, which the app draws:
  `session.subtitleStreams[i].overlay?.bitmaps(at: movieTime)`.
  `SubtitleFile.read(fileURL:forcedOnly:)` reads sidecar files (.srt, .vtt,
  .ass, .smi, .sup).
- **Text from picture subtitles (v2.2.0+).** The overlay track does not
  show in Picture in Picture or over AirPlay, since AVPlayer draws only what
  is in the playlist. With `options.bitmapSubtitleText = true` (default off)
  each picture stream is also offered as a WebVTT rendition named
  "<name> (text from picture)", for example "English (text from picture)",
  next to its overlay entry in `session.subtitleStreams`; the two share
  `streamIndex`, and the rendition has `isRecognizedFromPicture == true`. Its
  cues are what Vision (`VNRecognizeTextRequest`, accurate level, language
  correction on, language from the stream's tag when Vision supports it,
  else detected) reads from each event's pictures, lines top to bottom,
  with the event's own start and end times. An event that reads as empty
  gets no cue. The rendition carries the stream's language and its default,
  forced and hearing-impaired flags; it is AUTOSELECT only when the stream
  is default or forced, so AVPlayer offers it but does not pick it for the
  viewer. An app that draws the overlay itself should not also select the
  rendition, or the text shows twice. Reading is lossy by design and the
  overlay stays the pixel-accurate rendering. It runs on one utility-priority
  queue per stream, off the remux thread, which only enqueues: production
  is never held up. At most 512 events wait per stream; later ones are
  dropped, which only leaves a cue missing, and the run logs the count as
  `subtitle-text-dropped`. Slots follow the usual rule, listed once the producer has
  read 5 s past them, with one addition: a slot is listed only after every
  event read so far has been recognised, and not while a picture of the
  stream is on screen without an end yet, so a listed slot never gains a
  cue. The rendition therefore trails the video by the reading time. Design
  after AetherEngine's documented feature (LGPL-3.0,
  github.com/superuser404notfound/AetherEngine); no code taken.
- **Pacing.** For sources above `paceMinSourceBytes`, production runs up to
  `paceLeadSeconds` ahead of the playhead (twice that from 100 ms to the
  first byte, or with less than twice the media's rate to spare; elsewhere less
  for a film whose window would not fit in memory, but 55 s at least), and on
  while `setPlayerWaiting(true)` says the player waits for data. Further ahead
  than that, after a pause or a move back, it adds one segment whenever the
  playlist has stood still for a target duration, or for 25 s while the playhead
  stands. AVPlayer gives up for good on a playlist that has not grown for some
  49 s, playing or paused: it plays what it has loaded and waits, or fails the
  item (-12888). A changing comment or `EXT-X-DATERANGE` does not count as
  growth (measured on macOS 27, 2026-12-28); a segment every 41 s does (macOS
  26). A segment is shorter than the time between two, so the lead comes back to
  its length. The remux thread runs at user-initiated until a segment is listed
  and 8 s are ready, then at utility.
- **Suspension.** iOS takes a suspended app's listening socket away, and the
  loopback listener fails when the app runs again (a paused Picture in
  Picture is suspended). `LoopbackServer` then listens on the same port again,
  so the URLs AVPlayer holds keep working: at once, then after growing pauses
  (0.2 s longer each time, at most 2 s), 40 attempts in about 70 s. If it gives
  up, the log says so and `loop-state` shows `listener=dead` (see Diagnostics).
- `RemuxSession.sweepStaleFiles(in:prefixes:)` removes the temp files that
  versions before v3.3.0 left behind when their process was killed, a whole film
  each; call it at launch.

### Seek back without a restart (v2.2.0+)

`seek(to:)` always starts a new run: the item is replaced and the source read
again from the keyframe before the target. `seekReusing(to:)` is additive and
keeps the run when the target is already in what it sealed:

```swift
let seek = try await session.seekReusing(to: target)
if seek.reused {
    await item.seek(to: CMTime(seconds: seek.itemTime!, preferredTimescale: 600))   // same item, same URL
} else {
    // a new run, as after seek(to:): replace the item with seek.url, then seek it to
    // target - origin once .timeline(origin:) arrives
}
```

- **When it reuses.** The run is alive (not stopped, failed or at rest), its
  origin is known, and `heldFromSeconds <= target - origin < sealed duration`,
  the sum of the segment durations in the playlist
  (`FragmentIndex.sealedDuration`). Nothing is downloaded or muxed again. A run
  that has finished counts too: its whole playlist is sealed.
- **Otherwise** it is `seek(to:)`: a target before the run's start (an earlier
  keyframe was never read) or before what is still held, past what is sealed, or
  after a failed run. A
  target a few seconds past the sealed edge starts a new run rather than
  waiting for the old one.
- **Pacing.** `seekReusing` moves the run's playhead to `itemTime` at once, and
  the playlist goes on growing however far that lies behind. Keep calling
  `updatePlayhead`.
- **Limits.** Audio and subtitle choices are fixed per session by `options`, so
  every run matches them; an app that changes the audio stream starts a new
  session. No keyframe or sample-accurate seek: AVPlayer lands inside the
  listed segment as it does for any HLS seek.

Design after AetherEngine's documented seek-back behaviour; no code taken.

### Dolby Vision profile 7 as 8.1 (v2.2.0+)

By default profile 7 is cut to its HDR10 base layer. With
`options.dolbyVision = .profile7AsProfile8` it stays Dolby Vision as
single-layer profile 8.1 (opt-in; nothing else changes):

- The enhancement layer (NAL type 63, or any NAL with `nuh_layer_id` above 0)
  is dropped from every video packet.
- Each RPU (NAL type 62) is rewritten to profile 8.1, the conversion
  `dovi_tool` calls mode 2: the enhancement-layer mapping (NLQ) is removed,
  the residual flag is set, extension blocks are re-aligned and the CRC-32 is
  recomputed. `DolbyVisionRPU` does this in Swift, bit for bit, since FFmpeg's
  `dovi_rpu` filter can strip an RPU but not convert one. An RPU that cannot be
  followed (an unknown layout) is dropped, and the stream plays as HDR10 there;
  the run logs `remux-dv-profile81` with the counts.
- The record is written as profile 8, compatibility ID 1 (`dvvC` on an `hvc1`
  entry), at the source's level. The multivariant playlist then carries
  `SUPPLEMENTAL-CODECS="dvh1.08.xx/db1p"` with `VIDEO-RANGE=PQ`, the same as for
  a native 8.1 file.
- **Applies to** a profile 7 record with RPU and a base layer, from the file or
  from `dolbyVisionFallback`, in a stream whose RPUs travel in the video
  packets: single-track MKV and MP4, MEL or FEL. A dual-track file whose RPU
  exists only in the separate enhancement track has nothing to convert in the
  base track; it plays without Dolby Vision metadata.
- **Cost.** A full enhancement layer's detail is discarded, as in any 7 to 8.1
  conversion; a minimal one loses nothing. The rewrite touches only the video
  packets that carry an RPU or enhancement layer.
- **Tests.** The rewrite is checked byte for byte against real MEL and FEL RPUs
  and their `dovi_tool convert --mode 2` output (quietvoid/dovi_tool, MIT).
  Add the device sheet row F7 / F8 with the option on: Dolby Vision on a
  display that supports it, HDR10 elsewhere.

Design after AetherEngine's documented feature; no code taken.

### E-AC-3 for surround that is re-encoded (v2.2.0+)

Design after AetherEngine's documented feature; no code taken.

By default, surround the engine cannot copy (TrueHD, MLP, DTS and DTS-HD,
Opus or Vorbis in 5.1, multichannel FLAC and ALAC) is decoded, mixed to
5.1(side) and encoded to AAC at 384 kbit/s. With
`options.audio.surroundCodec = .eac3` the same audio is encoded to E-AC-3 5.1
at `options.audio.eac3BitRate` (640 kbit/s by default) with FFmpeg's own
`eac3` encoder instead, which keeps a Dolby surround track in place of AAC.

- Off by default: `surroundCodec` is `.aac`, and nothing changes for an
  existing caller.
- Only audio that is re-encoded and has more than two channels is affected.
  Mono and stereo stay AAC, and a stream that is copied (AC-3, E-AC-3, AAC)
  stays a copy.
- E-AC-3 output gets `delay_moov` like an E-AC-3 copy, since the muxer builds
  the `ec-3` sample entry from the first packet; the master playlist declares
  `ec-3`.
- If the muxer fails before the first segment, the run starts again once with
  AAC, as it does for a failed copy.
- The pinned FFmpeg n9.0.2 binaries carry the `eac3` encoder (`smoke.c`
  checks for it). It is not yet played back on a device: see T8.

### Audio shaping (v2.2.0+)

Design after AetherEngine's documented feature; no code taken.

`options.audio.shaping` is an `AudioShaping(delay:dialogueLift:nightMode:)`:

| Setting | Effect |
|---|---|
| `delay` | seconds the sound moves later (positive) or earlier (negative), up to 2 either way, in whole milliseconds; for lip sync |
| `dialogueLift` | 0 to 12 dB added to speech: the centre channel on 5.1, the part of the mix both sides share on stereo (the sides stay) |
| `nightMode` | compressor (threshold about -24 dBFS, 4:1, 6 dB make-up) and a limiter at 0.9, so loud passages come closer to quiet ones |

- **Shaping runs only when the audio is re-encoded, and choosing any of it
  forces a re-encode.** A stream that would have been copied (AAC, AC-3,
  E-AC-3, FLAC, ALAC) is decoded and encoded again, to AAC or, for surround
  with `surroundCodec = .eac3`, to E-AC-3. Leave `shaping` at its default to
  keep copies.
- The chain is built from `pan` (lift), `acompressor` and `alimiter` (night
  mode), then `adelay` (later) or `atrim` (earlier), in that order. All are
  in the full non-GPL filter set the pinned binaries carry. The delay works in
  samples before the encoder, so timestamps and the video are untouched.
- A later delay adds its length of sound at the end; an earlier one drops the
  start.
- The retry after a muxer failure is AAC and keeps the shaping.

### Transcode

`FileTranscoder` re-encodes a local file in one VideoToolbox pass;
`ChunkedTranscoder` works in chunks of about 20 s and resumes an interrupted
run. Both take `TranscodeSettings(codec:quality:maxLongEdge:bitrateOverride:)`
and report through `TranscodeObserver`.

### Hardware

- `HardwareDecodeProbe.shared.verdict(for: VideoStreamFacts)` answers
  `.hardware`, `.softwareOnly`, `.unsupported` or `.unknown` (simulator) by
  opening a VideoToolbox session that requires a hardware decoder. Verdicts are
  cached per codec, profile, level, size class and bit depth until the OS or
  device changes. Pass the container's `hvcC`/`avcC`/`av1C` record in
  `configurationAtoms`.
- `HardwareCapabilities` is one `Sendable` snapshot: decode and encode
  support, display (HDR eligibility, EDR headroom, frame rate, gamut, capture,
  external playback), power (thermal state, Low Power Mode, battery) and
  compute. `power.shouldShedOptionalWork` is true at `serious` heat or in Low
  Power Mode.
- `LiveHardwareCapabilityProvider(display:battery:)` reads the device; the
  closures run the UIKit and AVFoundation reads on the main actor, so the
  engine has no UIKit dependency. `snapshot()` at launch and at each playback
  start; `changes()` yields on heat, power and HDR eligibility changes.
  `FixedHardwareCapabilityProvider` serves tests and previews.

### Frame extraction (v2.1.0+)

`FrameExtractor` returns one still picture from a video, for scrub thumbnails
and previews. It reads through a `ByteRangeSource`, never through the player,
so it needs no playback session and does not touch `AVPlayer`, the loopback
server or a `RemuxSession`.

- `FrameExtractor(source: any ByteRangeSource, logger: EngineLogger = .silent)`:
  nothing is read until the first call. Keep one extractor per video while
  thumbnails are needed: the first call opens the video, and the open demuxer
  and decoder are reused, so a scrub costs one keyframe per call. Give it its
  own source, made with `ByteRangeSources.make(for:headers:readAheadBytes:)`
  for the same URL and headers as playback, never playback's source object.
  Separate sources share no connection or cache, but over a network they
  still share the link's bandwidth. The extractor never calls the source's
  `cancel()` (which is permanent); the source's owner does, to end a call stuck
  in a dead network read.
- `func frame(at seconds: Double, maxWidth: Int) async throws -> ExtractedFrame`
  seeks to the keyframe at or before `seconds` (clamped to 0 or later) and
  decodes only that picture; nothing is decoded forward. `ExtractedFrame`
  holds:
  - `image: CGImage`: 8 bits per channel, shrunk to at most `maxWidth` pixels
    wide and never enlarged.
  - `actualSeconds: Double`: the keyframe's time in seconds from the start,
    never later than the request. If there is no timestamped keyframe that
    early, the call throws rather than guessing a time.
  - `bytesRead: Int64`: bytes the source returned to the demuxer during this
    call; the first call also pays for opening the video. It is not network
    transfer: `HTTPRangeSource` read-ahead and its cache can fetch more or
    fewer bytes.
- Calls run one at a time, in order, on a `utility`-priority queue of the
  extractor's own.
- Cancellation: a cancelled task gets `CancellationError` at once; queued or
  running work for it is dropped, and the read in progress is failed so FFmpeg
  stops. The open video stays open for the next call. A call stuck inside the
  source's own read holds the queue until that read returns.
- Decoding uses VideoToolbox when the device and codec allow it, otherwise
  FFmpeg's decoders (libdav1d for AV1); the Simulator always uses FFmpeg. The
  video's own colour matrix, pixel aspect ratio and 90-degree rotation are
  applied. HDR is not tone mapped: HDR10 and HLG pictures come out as plain
  SDR (flat but recognisable), and Dolby Vision profile 5 colours are not
  corrected.
- Limits, whatever the caller asks for: at most 3840 pixels wide and
  3840 x 2160 in all (larger `maxWidth` is capped); videos with pictures
  larger than 8192 x 4608 are refused; a call making no progress for 30 s
  throws `VideoEngineError.timedOut` (outage time the source reports does not
  count); a keyframe must turn up within 64 MiB of reading after the seek.
  A non-finite `seconds` or `maxWidth <= 0` throws a `VideoEngineError`.
- Other failures are `VideoEngineError`, as elsewhere in the engine.

Example: a scrubber that keeps only the newest request.

```swift
import CoreGraphics
import Foundation
import VideoEngine

@MainActor
final class ScrubThumbnails {
    private let extractor: FrameExtractor
    private var pending: Task<Void, Never>?
    private(set) var image: CGImage?

    init(url: URL, headers: [String: String]) throws {
        // A distinct source (same URL and headers), never playback's object.
        let source = try ByteRangeSources.make(for: url, headers: headers)
        extractor = FrameExtractor(source: source)
    }

    /// Call on every scrub change. The previous request is cancelled.
    func scrub(to seconds: Double) {
        pending?.cancel()
        let extractor = extractor
        pending = Task { [weak self] in
            do {
                let result = try await extractor.frame(at: seconds, maxWidth: 320)
                guard !Task.isCancelled else { return }
                self?.image = result.image
                // result.actualSeconds: where the frame really is
                // result.bytesRead: IO cost of this thumbnail
            } catch is CancellationError {
                // superseded by a newer scrub position
            } catch {
                // keep the last image; log if wanted
            }
        }
    }
}
```

This is additive in 2.1.0: no existing type, signature or behaviour changed,
so apps on 2.0.0 move to 2.1.0 by changing the pinned version only.

### Prewarm (v2.2.0+)

`EnginePrewarm.prewarm(url:headers:byteBudget:)` fetches the opening bytes of
a remote file ahead of time, so the source made for it later opens without a
network round trip. Call it when a title is highlighted or about to start.
Design after AetherEngine's documented feature; no code taken.

- `await EnginePrewarm.prewarm(url:headers:byteBudget:)` (budget default
  2 MiB, at most `EnginePrewarm.maximumByteBudget`, 16 MiB) sends one `Range`
  request for the head of an `http(s)` file and holds the bytes in memory.
  It returns true when bytes are held afterwards, false for other schemes, a
  refused or failed request, or a cancelled task, which leave nothing behind.
  A prewarm that is still valid is not fetched again.
- The key is the URL plus the headers exactly as sent (header names are not
  case-sensitive, values are), so a token in a header that differs, or is
  missing, does not match.
- The first `HTTPRangeSource` made for the same URL and headers adopts the
  bytes when it is created: its length (unless `knownLength` is given) and
  every read inside them need no request, including re-reads of the head
  after the tail. Reads past them are requested as usual. Nothing in
  `HTTPRangeSource`'s signature or behaviour changes, and sources made by
  `ByteRangeSources.make`, `MediaProbe` and `RemuxSession`
  adopt the same way.
- Held bytes are dropped when a source takes them, after three minutes and
  when the system reports memory pressure; at most eight files are held.
  `EnginePrewarm.discardAll()` drops them at once (when leaving a screen).
- One source takes the bytes: a probe made first for the same URL and headers
  uses them up, so prewarm again before the source that matters, or let the
  probe be that source.

### Certificate trust (v2.2.0+)

`EngineTLS.serverTrustEvaluator` lets an app accept an HTTPS media server the
system does not trust: a self-signed certificate or one from a private
certificate authority. Design after AetherEngine's documented feature; no
code taken.

- `EngineTLS.serverTrustEvaluator: (@Sendable (_ host: String, _ trust: SecTrust) -> Bool)?`,
  `nil` by default, which leaves every decision to the system as before.
- When set, the engine's HTTP sessions (shared by `HTTPRangeSource` and
  `EnginePrewarm`) ask it on each server-trust challenge. `true` accepts the
  connection, `false` ends it. Other challenges are untouched.
- The system's verdict is not applied before the hook, so a hook that always
  returns `true` turns certificate checking off for every host. Accept only
  what the user approved: compare `host` and the leaf certificate (for
  example its SHA-256 fingerprint, saved when the user first accepted it)
  and call `SecTrustEvaluateWithError(trust, nil)` for every other host.
- It is a process-wide setting; set it before the first request.

### Enhance picture (v3.0.0+)

Opt-in, real-time picture improvement for SDR video, run on the device's GPU while the video plays: a scaler, a
contrast-adaptive sharpen and a deband, each optional and changeable while playing. Every stage is off by default.
Design informed by AetherEngine's documented upscaling feature; no code taken. Each Apple API named here was checked
against Apple's iOS 27 documentation. CI compiles the package for the simulator and for a device and tests the
kernels, the planner and the chain on the simulator. The simulator's SDK has no MetalFX and none of VideoToolbox's
frame processors, so those two scalers are compiled into device builds only (the simulator's ladder is the engine's
own scalers) and only the device build compiles them. The first device run was on an iPhone 17 Pro (iOS 27.0.1); what
it showed is under "Measured on iPhone 17 Pro" below, and the device sheet is still open for the fixes that followed.

API (`PictureEnhancer` is `@MainActor`):

- `EnhanceOptions(upscaler:sharpen:deband:noiseReduction:deblock:vivid:)`: `upscaler` is `.off`, `.automatic` or `.lineArt`;
  `sharpen`, `deband`, and (v3.1.0+) `noiseReduction`, `deblock` and `vivid` are 0...1 and clamped (0 is off). Every argument
  has a default, so calls from before 3.1.0 compile unchanged. `EnhanceOptions.off` is the default; `isEnabled` says
  whether anything is on.
- `PictureEnhancer(options:logger:power:)` with:
  - `layer: AVSampleBufferDisplayLayer`: shows the enhanced picture, and is empty whenever the chain steps aside.
  - `options`: assign a new value at any time.
  - `displaySize: CGSize`: the pixels the picture covers on screen.
  - `state: EnhanceState` and `updates() -> AsyncStream<EnhanceState>` (the current state first): `.idle`,
    `.running(EnhancePlan)` (scaler, source and output size, sharpen, deband, noiseReduction, deblock, vivid), `.paused(.powerSaving | .droppedFrames)`
    and `.unavailable(.highDynamicRange | .noGPU | .unsupportedPicture)`. `unsupportedPicture` is only for a picture the
    chain truly cannot draw (see the gates below); a crop, a turn, an odd size or a non-square pixel is drawn.
  - `attach(to: AVPlayerItem)`, `detach()` (call it before releasing the enhancer) and `setActive(_:)`.
  - `power`: reports the thermal state and Low Power Mode; the default reads the system's.
- Diagnostics, through `EngineLogger` and kept for `EngineDiagnostics.report()`: `enhance-gpu`, `enhance-picture` (once
  per change: `result=ok` with the coded size, the shown size, the crop when there is one, the turn and the pixel shape
  when it is not square, or `result=unsupported` with the reason), `enhance-probe` (per
  scaler: `result=ready`, `failed` or `skipped`, milliseconds, output size, scale factor, the pixel formats it
  reports and the ones used in and out, model status, or the reason), `enhance-rungs` (once every scaler has an answer
  and again when it changes: one line saying for each rung `chosen`, `failed: ...`, `skipped: ...`, `demoted: ...` or
  `not needed`, then `chosen=`; v3.1.0+ adds a `policy` field saying how the picture's size shaped the ladder), `enhance-plan` (every state change; v3.1.0+ adds `noiseReduction`, `deblock`, `vivid` and `extra-passes`), `enhance-perf` (every 120 frames: shown, late,
  skipped and failed frames, GPU time average and maximum), `enhance-demote` (from which scaler to which, and why),
  `enhance-pause`, `enhance-resume` and `enhance-error`.
- Strength scale (v3.0.3+): `sharpen` 0.5 is the full contrast-adaptive result and 1.0 doubles its change, held
  near the neighbourhood's own range so it does not ring; `deband` smooths steps of up to 1 + 11 x strength codes
  (12 of 255 at 1.0). Both were too faint to see at 1080p in 3.0.2 (measured on iPhone 17 Pro).
- Changing `options` while playing: a slider dragged in steps is fine. Strength (sharpen, deband, noiseReduction, deblock, vivid) changes that come
  faster than ten a second are held back and only the newest applies, within a tenth of a second; a change of strength
  never rebuilds the scaler or restarts the ladder, and the governor keeps its record. Only a different `upscaler`, or
  turning the chain on or off, starts the ladder over.

```swift
let enhancer = PictureEnhancer(options: EnhanceOptions(upscaler: .automatic, sharpen: 0.3), logger: logger)
enhancer.layer.frame = playerLayer.frame          // same frame and videoGravity as the player's layer
enhancer.layer.videoGravity = playerLayer.videoGravity
playerLayer.superlayer?.insertSublayer(enhancer.layer, above: playerLayer)
enhancer.displaySize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
enhancer.attach(to: item)
// when playback pauses or the app backgrounds: enhancer.setActive(false); when it plays again: setActive(true)
```

How it works:

- The app owns the player. It attaches the enhancer to its `AVPlayerItem` and puts the enhancer's layer above its
  player layer. The enhancer pulls frames with an `AVPlayerItemVideoOutput` on a display link (24 to 60 Hz while frames
  come, a few times a second otherwise), runs the chain and draws the result in its own layer. AVPlayer keeps audio,
  sync and seeking, and the plain picture shows underneath whenever the chain steps aside.
- The chain: NV12 frame to BGRA with the video's own matrix (and, v3.1.0+, the deblock on the luma it reads), the
  scaler, the noise reduction when it is on (v3.1.0+), then one pass that debands, sharpens, applies vivid and dithers into the
  buffer the layer shows. Memory is bounded: pooled IOSurface buffers shared with Metal without a
  copy, at most two frames in flight, nothing large allocated per frame, output capped at 2560x1440.
- Gates, in order. Nothing asked for, or no frame yet: idle. No GPU, HDR or Dolby Vision, or a picture that cannot be
  drawn (below): unavailable, and the plain picture plays. Low Power Mode or
  thermal `serious`: paused. About a quarter of recent frames missed: step down one scaler, then pause for 10, 20 and
  40 s, then stay off; a pause ends by itself. A source that is not at least 1.1x smaller than the display skips the
  scaler. The player's frames are taken only while the chain runs, and while it waits for the first frame to learn
  what the picture is; the app also stops them with `setActive(false)`. The gate here is `serious`, where the app rule
  above says `fair`: pass a stricter `power` closure for that.

| Option | Scaler, tried best first | Runs on | iOS | Picked when |
|---|---|---|---|---|
| `.automatic` | VideoToolbox super resolution, `VTSuperResolutionScalerConfiguration` | Apple's machine-learning model; Apple does not say which compute unit | 26+ | `isSupported`, a factor from `supportedScaleFactors` is within the live-video budget (the output is at most 2560x1440; a scaler that offers only a factor above that, such as 4x of 720p, is skipped and `enhance-probe` says `skipped: only 4x, too costly for live video`), its model is already downloaded, a format the engine converts is accepted and the session starts |
| | VideoToolbox low-latency super resolution, `VTLowLatencySuperResolutionScalerConfiguration` | Apple's real-time machine-learning scaler | 26+ (27 adds 1.5x and size limits) | `isSupported`, a factor from `supportedScaleFactors(frameWidth:frameHeight:)` fits and the frame is within `maximumDimension` and `maximumPixelCount`, a format the engine converts is accepted (BGRA, otherwise 420v) and the session starts |
| | MetalFX spatial scaler, `MTLFXSpatialScaler` | GPU | 16+ | `supportsDevice` |
| | Lanczos-3, the engine's own kernels | GPU | 27+ (package floor) | always: the floor |
| `.lineArt` | the engine's own line-art scaler: Lanczos-3, then edge steepening | GPU | 27+ (package floor) | always; steps down to Lanczos |

Each scaler is set up off the main thread when first needed, the floor first so a picture shows at once, then the
better ones one at a time. The result, the formats and scale factors the device reports and the time taken go to
diagnostics as `enhance-probe`. A scaler that fails to start or fails on a frame is dropped and the next one down
takes over; one that cannot keep up makes the chain step down (`enhance-demote` names the scaler it left). A scaler
that works but is not worth running live on this picture is `skipped`, not `failed`. Both last until the item, the
picture size or the display size changes. The engine never starts Apple's model download:
`VTSuperResolutionScalerConfiguration.configurationModelStatus` says whether the model is there, and the app
downloads it with the user's knowledge.

Pixel formats: the formats a VideoToolbox scaler takes are read from it at run time (`supportedPixelFormats` and the
pixel buffer attributes of its configuration), never assumed. BGRA is used when it is offered, since the chain's own
passes work in it. Otherwise 420v (two-plane 4:2:0, video range, which is also what the player's frames are) is used:
the player's planes are cropped and turned upright into a buffer made to the scaler's requirements (two small GPU
passes), the scaler writes 420v, and one GPU pass turns that into BGRA with the video's own matrix for the rest of
the chain. A format the engine cannot convert on either side fails the scaler with the reason.

Pictures of any size and shape: the player's frames come in the order the video was coded, so the first pass of the
chain (the NV12 to BGRA pass, or the two plane passes for a 420v scaler) also cuts the picture to its clean aperture
and turns it upright by the track's `preferredTransform` (read once when the item is attached; the chain waits for it,
and the plain picture shows until then). Everything after that, the scalers, the size math and the output, sees the
upright picture, so a phone clip shot upright and coded sideways (a 90 or 270 degree transform), a half turn, a mirror,
a cropped 1088-row 1080p picture, a portrait 720x1280 or 1080x1920 clip, a 4:3 clip such as 1440x1080 and small
amateur sizes such as 320x176, 426x240, 854x480, 960x544 and 1016x572 all take the same path. Sizes are made even
(4:2:0 chroma, and scalers that want even sizes, need it): an odd last row or column is cut off and a crop's corner and
size move to even numbers, so at most one pixel a side is lost and nothing is refused for being odd. A quarter turn
inverts the pixel shape (the display buffer's pixel-aspect tag is turned with it), and the fit to the display uses the
upright, even picture with its pixel shape. The matrix guess for an untagged picture looks at the longer and the
shorter side, so a portrait clip gets the same matrix as its landscape twin. What is still refused, with the reason on
the `enhance-picture` line: frames that are not 8-bit 4:2:0 (video range and full range are both drawn), a track transform that is not a
quarter turn or a mirror (a scale or a skew), a turn the track does not explain (the player shows the frames turned and
the track says upright), a frame smaller than 2x2, and HDR (its own reason).

Measured on iPhone 17 Pro (A19 Pro, iOS 27.0.1), a 1280x720 picture on a 2556x1179 display, `.automatic`:

- `vt-super-resolution` offers only 4x (`supportedScaleFactors` is `[4]`); 4x of 720p is 5120x2880, four times the
  engine's output budget. It is not credible at video rate on a phone (Apple publishes no figure), so the engine skips
  it with `skipped: only 4x, too costly for live video` rather than counting it as a failure. A 4x factor is still used
  when the source is small enough that the result fits 2560x1440 (for example 640x360).
- `vt-low-latency` failed before the fix with "it does not take BGRA pictures (it takes 420v)". It now gets 420v, as
  described above. Its speed on the phone is not measured yet.
- `metalfx-spatial` was ready and chosen: 1280x720 to 2144x1206, GPU time 6.9 ms average and 15.2 ms at worst, no late
  frames. It remains the fallback when the VideoToolbox scalers are skipped or fail.
- Dragging a strength slider re-planned on every 0.05 step and, through the governor reset, lost demotions; this is
  fixed as described under API.

**Output layer: `AVSampleBufferDisplayLayer`.** Picture in Picture can take frames from this layer
(`AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:playbackDelegate:)`); a `CAMetalLayer` cannot do
Picture in Picture at all. The chain's BGRA buffers are wrapped in sample buffers marked display-immediately and
enqueued through `sampleBufferRenderer`. To wire Picture in Picture the app can either (1, recommended) keep building
it from its plain `AVPlayerLayer` with `ContentSource(playerLayer:)` and call `setActive(false)` when Picture in
Picture or the background starts, so the window shows the plain picture; or (2) use the enhancer's layer with a
playback delegate that forwards play, pause, skipping and the time range to the AVPlayer. Neither is verified on a
device (E2). Also for the app: give both layers the same frame and `videoGravity`, and tell the enhancer the picture
area in pixels (`displaySize`; empty means the layer's bounds times its `contentsScale`, and an unknown size means no
upscale). A clip the player turns by its `preferredTransform` is recognised from the player item's `presentationSize`
and keeps the plain picture (E3).

### Noise reduction, deblock, vivid and the low-resolution policy (v3.1.0+)

Additive: three new strengths and a rule for small pictures. An app's controls would call them Noise Reduction, Deblock and Vivid (the Android app's names). All are 0 (off) by default, change live like the other
strengths (a change is `tuning`: coalesced to one a tenth of a second, never rebuilds the scaler), obey the same gates
and the same auto-pause, and appear in `enhance-plan` and in `EnhancePlan`. Every kernel is written from the published
description of the algorithm named in Credits; no third-party shader source is used.

| Option | What it does | Where it runs | Extra GPU cost |
|---|---|---|---|
| `noiseReduction` | Reduces noise and mosquito speckle. **Temporal**, motion-adaptive, with an edge-preserving spatial step in the same kernel. Each pixel is first averaged with its 3x3 neighbours by weights that fall off with colour distance (a real edge is not blurred), then blended toward the previous frame's result by up to 0.4 + 0.5 x strength, but only where the picture is still: the blend fades out when the 3x3 average brightness change or the pixel's own change passes a tolerance of 3 + 12 x strength codes of 255, so motion and a scene change get no ghost. | After the scaler, before the sharpen and deband, at the output size, so the same code serves every scaler | **+1 pass** at the output size; history is two half-float textures at the output size (about 59 MB at 2560x1440), made once and pooled |
| `deblock` | Softens small steps across the 8x8 and 16x16 block edges of low-bitrate video. A step across a block edge up to 3 + 17 x strength codes, with quiet pixels on both sides (activity under 2 + 6 x strength codes), is pulled together over up to three pixels each side (1/2, 1/3 and 1/6 of the step, the way a loop filter shares a step); a real edge or a textured area is left alone. Luma only. | In the pass that reads the player's frame, on the source pixels in the coded frame's own 8-pixel grid, so it is before any scaler and independent of crop and turn | **0 extra passes** (the pass already reads the luma) |
| `vivid` | A tone boost for OLED screens, SDR only: local contrast (each pixel moves away from the average brightness around it by up to 0.6 x strength, the difference compressed so a big step makes no halo) and a vibrance-weighted saturation push of up to 0.5 x strength. Highlights near white (no clipping), deep shadows and skin tones are held back, and grey and a flat area are left as they are. 0.5 is clearly visible, 1.0 strong but not garish. No HDR and no EDR. | In the final pass, after the sharpen | **0 extra passes**; 16 more reads of the picture per pixel in that pass |

Why temporal for noise reduction: it is cheap and safe here. One extra pass reading two textures it already has the size of,
no motion search, no per-frame allocation, and a gate that falls back to the spatial step alone wherever the picture
moves, on the first frame, after a seek, a new item, a size or scaler change, a pause or a gap over half a second
between frames (the same `epoch` the chain already keeps), and after any chain failure. The history is kept at half
float because 8-bit history stalls small differences. It sits before the sharpen so the sharpen does not feed back
into the history. When noise reduction is on the final pass also adds a little dither, so the smoothing does not leave
banding. Spatial-only is therefore not a separate build: it is what the kernel does for a frame with no usable history,
and `enhance-plan` reports `noiseReduction` and `extra-passes=1` while it is on.

The `.automatic` policy for pictures of 720p class or smaller (v3.1.0+): a picture counts when its longer side is at most
1280 and its shorter at most 720 (landscape or portrait). The ladder order is unchanged, best scaler first:
`vt-super-resolution`, `vt-low-latency`, `metalfx-spatial`, Lanczos. What changes is what "affordable" means: a small
picture may run a model of up to 7.5 million output pixels a frame (every other picture 2560x1440, 3.7 million), so
4x of a 480p-class picture (854x480 gives 3416x1920, 6.6 million) is allowed where 4x of 720p (14.7 million) is still
`skipped: only 4x, too costly for live video`. A result over the 2560x1440 budget is scaled down by a Lanczos-2 pass pair
to the size the display needs (never to less than half the model's size; a factor that would need more than that is
skipped with the reason), so every pass after the scaler and the display buffers stay within the old budget. When 4x does
not fit or fails the ladder goes on to `vt-low-latency`, then MetalFX, then Lanczos, exactly as before; the governor
still demotes one rung on late frames. `enhance-rungs` gives the reason in a `policy` field and the chosen text reads
`chosen: the best scaler, which a small picture gets first`; the probe line of a 4x-then-downscale run carries
`model-out` (the scaler's own result size; `output` is the size after the scale down).

Estimated extra GPU work per frame, over a chain that was already ingest, scaler and final pass: `noiseReduction` +1 pass at
the output size; `deblock` 0; `vivid` 0; a 4x result scaled down +2 passes (across, then down) at the output size,
plus a half-float intermediate of the output's width and the model's height. Nothing is allocated per frame: the history,
the intermediate and the scaled-down buffer are made with the chain and kept.

Parked, not built: motion smoothing and frame interpolation (it needs motion vectors, doubles the passes, and adds
latency to audio sync); colour sliders (hue, saturation, gamma as separate controls: vivid is the one tone control
for now); and a dark-room shadow lift (lifting shadows for a dim room; the OLED black level makes it a taste control that
belongs with the colour sliders).

Looked at and not used:

- MetalFX temporal, denoised and frame-interpolation scalers, and Metal 4 `MTL4FXSpatialScaler`: they need game data
  (depth, motion) or Metal 4, where the classic spatial scaler works on every supported device.
- VideoToolbox frame-rate conversion, low-latency frame interpolation, motion blur, optical flow and temporal noise
  filter: outside the three stages.
- Core AI, Core ML and MPSGraph upscalers: they need a model the app supplies; none ships in the engine.
- `VTPixelTransferSession`, `MPSImageLanczosScale` and Core Image scaling: no quality gain over the engine's own
  Lanczos, which keeps one pipeline and can be tested on small textures.
- `AVPlayerVideoOutput` (built for stereo content) and `AVPlayerLayer.displayedPixelBuffer()` (deprecated in iOS 27).
- A switch on AVPlayer or `AVPlayerLayer` that enhances for you: none exists. Apple's super-resolution scalers work on
  pixel buffers the app feeds in and draws itself.
- `AVSampleBufferVideoRenderer.recommendedPixelBufferAttributes`: the engine's IOSurface BGRA buffers display
  directly; revisit if device logs show a copy.
- NV12 fed straight from the player to a VideoToolbox scaler without a copy: the scaler wants buffers made to its own
  attributes, and the picture has to be cropped and turned anyway, so the player's planes are read by one GPU pass
  into them (BGRA first when the scaler takes it, 420v only when it does not).
- `AVSampleBufferVideoRenderer.Receiver` (iOS 27): the documentation does not say how to get one, so the engine uses
  the renderer's `enqueue` and `flush`, which iOS 27 still documents (marked deprecated). Switch when the gap closes.

Credits: the sharpen follows the published idea of contrast-adaptive sharpening, the line-art pass the published
shock-filter and Anime4K-style descriptions of edge steepening, and the scaler the textbook Lanczos filter. v3.1.0:
the noise reduction follows the bilateral filter (Tomasi and Manduchi, 1998) combined with a motion-adaptive recursive temporal
filter, the standard form in the video-processing literature; the deblock follows the idea of the H.264 and HEVC
loop filters, which smooth a small step across a block edge only when the step and the activity beside it are small,
done here on the decoded picture; the vivid pass uses local contrast (a compressed difference from a local mean) and a
vibrance-weighted saturation push, both textbook tone operations; the scale down is the textbook Lanczos filter
stretched by the ratio. No third-party shader source is used, so there are no licence notices to add.

### Diagnostics

- `EngineLogger` carries engine events to the app's log; `.silent` drops them.
- `EngineDiagnostics.report()` returns the recent measured lines for a support
  screen or bug report: `perf-remux` (start-up stages per run), `perf-run`
  (bytes, segments, lead, memory limit, bytes that went to disk, free memory,
  thermal state per run), `hw-id` to
  `hw-eng` (first snapshot), `hw-state` (on change) and `hw-probe` (per probe),
  then the loopback server's `loop-req` and `loop-state` lines, described below.
- The enhancer's `enhance-*` lines are listed under Enhance picture.
- Each stage is also an `os_signpost` interval, subsystem `VideoEngine`,
  category `stages`, for Instruments.

#### Loopback server lines: `loop-req` and `loop-state`

AVPlayer reads a remux run from the loopback server on `127.0.0.1`. When playback
stalls with no engine event and no error, the first question is what the player
last asked for and how the server answered. Both line types go to the
`EngineLogger` as events and into `report()`: the last 120 written, then, for each
of the servers still running, its `loop-state` line and one `loop-req`
line per request still open. `LoopbackServer` takes an optional `log` closure for
the same events, `diagnosticLines()` returns the live lines, and
`recentRequests()` the last 16 requests.

`loop-req` is one line per request, written when it ends: its reply was sent, or
its connection closed first.

| Field | Meaning |
|-------|---------|
| `id`, `conn` | request number and connection number (one request per connection) |
| `kind` | `playlist`, `media` (the growing stream), `data`, `generated`, or `none` (no such path: 404) |
| `path`, `range` | the path and the `Range` header, `-` when there is none |
| `status` | the status sent, or `pending` when the connection closed before any was sent |
| `stage` | only on a request still open: `waiting` (for bytes the run has not written) or `sending` (reply queued, the client is not reading) |
| `bytes`, `ms`, `ready_ms` | body bytes; request to end; request to the moment the reply was ready |
| `conns` | connections open when it ended |
| `sent` | `ok`, `failed:<error>` (the send failed) or `aborted:<error>` (the client closed first), such as `posix-ECONNRESET` |
| `detail` | playlist: `segs:<listed>,end:<0 or 1>`; 416: `available:<bytes>`; also (503) `released:<bytes held from>` and `not-ready`, `bad-range` |

A request still open after 5 s is written again, with its `stage`, every 5 s up to
six times, and the first time also as a `loop-state` line with `event=request-slow`.

`loop-state` is the listener and the counters: `listener` (`ready`, `waiting`,
`failed`, `cancelled`, `lost`, `dead`, `stopped`), `port`, `conns`,
`oldest_conn_ms`, `accepted`, `served`, `aborted`, `pending`, `relistens`,
`since_accept_ms`, `since_request_ms`, `fds` (open descriptors of the process)
and `fd_limit`. A line carries `event=` when it reports a change:
`listener-ready`, `-waiting`, `-failed`, `-cancelled`, `-lost`, `-relisten`,
`-gave-up`, `-create-failed`, `first-request` (with `client`, the first
`User-Agent`, to show who connects), `request-slow` and `stopped`.

Reading them after a stall, when the buffer drains and nothing is reported:

1. Find the last `loop-req` before the stall.
   - None after the last refill: the player asked for nothing more, the server
     was idle and healthy (`listener=ready`, `pending=0`), and the loader
     stopped inside AVFoundation.
   - `status=pending stage=waiting`: the request reached the server and nothing
     answered it. For a finished run that is a server defect.
   - `stage=sending`, or `sent=failed:` or `sent=aborted:`: the client stopped
     reading or left.
   - `status=503` or `416`: the server refused it, and `detail` says why.
     `released:` means the player went back to what the run no longer holds.
2. In `loop-state`, a `listener` other than `ready`, or `since_accept_ms`
   growing while the player is trying, means the player could not connect.
3. A `first-request client=` that is not AVFoundation's loader names something
   else on the port.

Log the player side beside them: every range of the item's `loadedTimeRanges`,
`isPlaybackBufferFull` and `isPlaybackLikelyToKeepUp`, the item's access log and
error log, `timeControlStatus` with `reasonForWaitingToPlay`, and how many
`AVPlayerItemVideoOutput` are attached (see Duties left to the app).

### Duties left to the app

- No permanent `AVPlayerItemVideoOutput`: attach one only for a feature that
  needs pixels and remove it on pause, in the background and from `fair` heat.
  A 32BGRA output at 4K copies about 33 MB per frame, 1 GB/s at 30 fps.
- Give the `AVPlayerItem` of a remux 3 s of `preferredForwardBufferDuration`
  until it plays, and `RemuxSession.recommendedForwardBufferDuration` from then
  on. With every listed segment loaded and the goal above that, AVPlayer waits
  for its next read of the playlist: opened 2.8 s before the end of a 10 s
  segment with two listed, it began after 10.9 s with the 15 s goal and after
  0.07 s with 3 s.
- Choose the route (direct play, remux, server transcode) from the probe, the
  decode verdict and the snapshot: an HDR or Dolby Vision source on a display
  that is not HDR-eligible goes to the server.

## Adoption

### Integrating into a media app

| Step | Change | Gate |
|---|---|---|
| Package | Pin the package with `exactVersion` in the app's Swift package or XcodeGen configuration; add `VideoEngine` alongside `FFmpeg`. | CI |
| Playback | Replace app-owned remux, source, fragment index and loopback server implementations with `RemuxSession(sourceFactory:)`. Supply any server authentication headers through the source factory, call `RemuxSession.sweepStaleFiles` at an appropriate lifecycle point, and import the engine. | device |
| Transcoding | Adapt `FileTranscoder` and `ChunkedTranscoder` to the app's download workflow and forward `EngineLogger` to its logging system. | device |
| Cleanup | Remove replaced implementations and, if no longer needed, the `FFmpeg` product and remaining `Libav*` imports. Update app documentation. | CI |

After `seek(to:)`, the new item starts at the run's origin, so the scrubber
shows `t + origin`. Use `snapshot().decode.av1 == .hardware` for the AV1
hardware decode verdict.

For a remote media server, provide its authentication header to
`HTTPRangeSource` and a known length when available. Supply an `EngineLogger`,
list FFmpeg and its licence in the app's About screen, and configure
`NSAllowsLocalNetworking` when the app needs LAN HTTP access.

## Device test sheets

The simulator runs neither VideoToolbox nor AVPlayer playback, so these run on
a real iPhone (iOS 27, unplugged, Low Power Mode off, thermal nominal unless a
row says otherwise). Each accepted row records device, iOS build, fixture and
the receipt path (screenshot, video or `EngineDiagnostics.report()` text).

### Start and seek (performance)

| ID | Steps | Pass | Log |
|---|---|---|---|
| P1 | 1080p H.264 MKV, 4K HDR10 MKV (1 s and 10 s keyframes), Cues at end and none: 5 cold starts each | first frame within one keyframe interval of `playlist_ready` | `perf-remux` |
| P2 | 5 far seeks (10, 25, 50, 75, 90 %) and 3 near seeks per item | landing within 0.5 s of the target; the shown time includes the origin | `perf-remux`, `remux-start` |
| P3 | 10-minute play of the 4K item | no stall; thermal at most `fair`; `perf-run` lead stays positive | `perf-run` |
| P4 | Instruments or Console with subsystem `VideoEngine` | `open`, `find_stream_info`, `first_packet`, `first_fragment`, `playlist_ready` present per run | signposts |

### Hardware

| ID | Steps | Pass | Log |
|---|---|---|---|
| H1 | Settings, Developer, Hardware report, Share | every `hw-*` group present, `machine=iPhoneNN,N`, under 3.8 KB | `hw-id` to `hw-eng` |
| H2 | the HDR sheet below plus VP9, MPEG-2 1080i, VC-1, HEVC 4:2:2, HEVC 4:4:4, Hi10P H.264, AV1 10-bit | verdict agrees with AVPlayer showing a first frame within 5 s; no `hardware` verdict that then fails | `hw-probe` |
| H3 | an A16-class and an A17 Pro-or-newer phone; AV1 8 and 10-bit 1080p | A16: `av1=no`, routed to the server; A17 Pro: `av1=hw`, plays directly | `hw-probe` |
| H4 | Low Power Mode on, then a 10-minute 4K play until `serious` heat | `hw-state` lines follow; optional work stops | `hw-state` |

### HDR and Dolby Vision

| # | Clip | Expected |
|---|---|---|
| F1 / F2 | HDR10 MKV 4K24 with mastering and CLL / the same as MP4 `hvc1` | HDR; init segment `hvc1`, `colr` 9/16/9, `mdcv`, `clli`; same look |
| F3 / F4 | HLG MKV / HDR10+ MKV | HLG (`colr` 9/18/9) / HDR10 |
| F5 / F6 | DV P5 MKV with `dvcC` / without (server-reported record via `dolbyVisionFallback`) | `dvh1`, correct colours, no decoder error; F6 = F5 |
| F7 / F8 / F9 | DV P7 MEL / FEL single-track / dual-track MKV | HDR10 base layer, no stutter; dual-track copies the base layer only |
| F10 / F11 | DV P8.1 MKV / P8.4 (iPhone .MOV remuxed to MKV) | Dolby Vision with HDR10 fallback; `SUPPLEMENTAL-CODECS` in the master |
| F12 | 4K60 10-bit HDR10, level 5.1 | smooth, no decoder error |

Per clip: check the master's `VIDEO-RANGE` and `CODECS`, watch
`AVPlayerItem.error` (-11833, -12906), see `currentEDRHeadroom` rise above 1
while playing, then seek twice.

### Audio

| ID | Steps | Pass |
|---|---|---|
| T1 | AC-3 5.1 copy | plays from the first segment (`delay_moov`); lip sync within 40 ms on the flash-and-beep clip |
| T2 | E-AC-3 5.1 and JOC on AirPods Pro | Atmos engages for JOC |
| T3 | E-AC-3 7.1 | the 5.1 core plays; compare with an AAC re-encode |
| T4 | TrueHD and DTS family with one tone per channel | AAC 5.1: each tone on its speaker, no clipping |
| T5 / T6 | FLAC/ALAC stereo copy; MP3, Opus, Vorbis, MP2 re-encode | plays; record any silence or error |
| T7 | AAC-LC, HE-AAC, AAC with a program config element | the first two copy, the third re-encodes; all play |
| T8 | TrueHD and DTS family with `surroundCodec = .eac3`, one tone per channel | master `CODECS` has `ec-3`; plays from the first segment; each tone on its speaker; AirPods Pro report Dolby |
| T9 | flash-and-beep clip with `shaping.delay` of -0.2, 0 and +0.2 s; then `dialogueLift` 6 and `nightMode` | the beep moves 200 ms earlier and later against the flash; speech louder against effects; loud passages quieter |

### Subtitles

| ID | Steps | Pass |
|---|---|---|
| S1 | MKV with SRT en/fr and forced SRT: cues at 10 s, 10 min, 60 min | within 100 ms of mpv |
| S2 | 10 seeks, including past the produced range and to a non-keyframe | right cue within 0.5 s, no duplicates |
| S3 | track names, languages and flags in the app and in `AVPlayerViewController` | names as listed by `subtitleStreams`; selection survives a seek restart; system caption style applies |
| S4 | Picture in Picture | WebVTT visible; picture overlays absent |
| S5 | styled ASS | italics and bold kept, positioning dropped, drawings absent |
| S6 | PGS (1080p canvas on 2160p video) and BD `.m2ts` | placement in both orientations, forced-only, pause, 2x, seek |
| S7 | MKV VobSub with and without palette | pictures shown; none without a palette |
| S8 | a 12 s GOP file with long cues | long cues repeat across slots without flicker; the subtitle playlist may trail the video |
| S9 | AirPlay with the loopback URL | expected unreachable: the app falls back |
| S10 | PGS or VobSub MKV with `bitmapSubtitleText` on | "<name> (text from picture)" is listed in `AVPlayerViewController`; its cues match the pictures' text and timing; stays visible in Picture in Picture; with the option off no such track exists |

### Enhance picture

| ID | Steps | Pass |
|---|---|---|
| E1 | 720p SDR on a 1179x2556 phone, `.automatic`, 2 minutes; then 1080p on the same screen | picture stays in step with the audio (within one frame); `enhance-probe` lines show each scaler's result and `enhance-plan` the one in use; the 1080p run skips the scaler |
| E2 | Picture in Picture from the app's player layer while the enhancer runs; then with `ContentSource(sampleBufferDisplayLayer:)` | the window opens and keeps playing; coming back restores the enhanced picture with no frozen frame |
| E3 | rotate the device; play a clip with a rotation transform | the enhancer's layer follows the player layer; the rotated clip is not shown sideways (see E10 for every orientation) |
| E4 | 10 minutes at 60 fps with every stage on, then with the device warmed to `serious` and with Low Power Mode on | audio never breaks; `enhance-perf` shows late and skipped frames; heat or Low Power Mode pauses the chain within a second and the plain picture shows; it resumes when clear |
| E5 | `.automatic` before and after the super-resolution model is downloaded | not downloaded: a lower scaler runs and `enhance-probe` says why; the engine never starts the download |
| E6 | each device class: `enhance-probe` for `vt-super-resolution` and `vt-low-latency`, and the `enhance-rungs` line | `isSupported`, scale factors, pixel formats and start-up time recorded; a scaler that offers only factors above the budget is `skipped` with that reason; a scaler that takes BGRA gets BGRA, one that takes only 420v gets 420v in and out with correct colour and range, otherwise it is skipped with the reason. iPhone 17 Pro (measured): `vt-super-resolution` offers `[4]` and is skipped; `vt-low-latency` took 420v only (to re-run on the fixed build); `metalfx-spatial` 6.9 ms average, 15.2 ms at worst, no late frames |
| E7 | HDR10 and Dolby Vision files with the chain on; pause, resume, seek, background | `unavailable(highDynamicRange)` and no change to the picture; the plain picture is back at once after a seek; the background stops GPU work with no error |
| E8 | 30 minutes at 1080p scaled to 1440p, Instruments allocations | memory flat after the first minute; buffer counts stay within the pool limits; detach frees the pools |
| E9 | on a device where `vt-low-latency` is ready, 2 minutes of 720p, then drag the sharpen slider over its range | `enhance-rungs` says `chosen=vt-low-latency` (or why not); `enhance-perf` GPU time compared with MetalFX; the picture's colours and range match the plain picture; dragging causes no new `enhance-probe` lines and no flicker |
| E10 | a phone clip shot upright (90 or 270 degree transform), one shot upside down (180), a mirrored front-camera clip, a 1088-row clip with a 1080 clean aperture, an odd-sized clip (for example 853x481), and amateur sizes 320x176, 426x240, 854x480, 960x544, 1016x572, 1440x1080 and 720x1280, each with every stage on | every clip is enhanced (not `unavailable`), upright, not stretched, not mirrored, with the right crop; the `enhance-picture` line says coded, shown, crop, turn and pixel shape; the colours match the plain picture; with `vt-low-latency` chosen the rotated clip is also right (the 420v path); a clip with a skewed transform or 10-bit frames is `unavailable(unsupportedPicture)` with the reason on the `enhance-picture` line. To confirm on the device: that the player's frames really arrive in coded order with a transform set, and that a clean-aperture frame carries its aperture and is not already cropped |
| E11 | a noisy low-light clip, then a clean clip, then a clip with a hard cut, `noiseReduction` 0.5 then 1.0 | grain and speckle visibly fall on the noisy clip, the clean clip looks unchanged, a hard cut shows no ghost of the old scene, a pan or a walking person leaves no trail or smear; `enhance-plan` shows `noiseReduction` and `extra-passes=1`; `enhance-perf` GPU time rises by one pass at the output size and late frames do not |
| E12 | a low-bitrate H.264 clip with visible blocks in flat areas (sky, walls), `deblock` 0.5 then 1.0, with and without a scaler | block edges soften and gradients look smoother; hard edges, text and fine texture are not blurred; the effect is the same with the scaler off and on (it happens before the scaler); a rotated clip behaves the same |
| E13 | a colourful clip with faces, a bright sky and a night scene on an OLED phone, `vivid` 0.5 then 1.0, SDR only | 0.5 is clearly visible, 1.0 strong but not garish; faces keep natural skin tones, white and bright clouds do not clip or glow, dark areas gain no noise, grey stays grey; HDR files stay `unavailable(highDynamicRange)` and untouched; dragging the slider is smooth with no new `enhance-probe` lines |
| E14 | `.automatic` on 854x480 and 640x480 clips on a 2556x1179 phone with the super-resolution model downloaded, 2 minutes | `enhance-rungs` has a `policy` field and `chosen=vt-super-resolution` with the text `the best scaler, which a small picture gets first`, or the reason it was not chosen; the probe shows `model-out` and a smaller `output`; `enhance-perf` GPU time and late frames recorded; memory flat (E8) with the 4x buffers counted; if late frames appear the chain steps down to `vt-low-latency` and `enhance-demote` says so |
| E15 | every stage at once (`.automatic`, sharpen, deband, noiseReduction, deblock, vivid at 0.5) for 10 minutes at 30 fps on 480p, 720p and 1080p, warm device | audio never breaks; `enhance-perf` late-frame rate stays under the demote threshold or the chain steps down by itself; heat pauses it and it resumes; strength changes while playing cause no rebuild and no flicker |

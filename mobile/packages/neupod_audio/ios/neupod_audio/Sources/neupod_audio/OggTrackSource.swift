// SPDX-License-Identifier: MPL-2.0

import AVFoundation
import XiphOpusfile
import XiphVorbis

/// Ogg Vorbis and Ogg Opus, which iOS cannot decode for apps, through the
/// bundled Xiph decoders: libvorbis's vorbisfile and opusfile over libopus
/// (owner decision 5, decision 0015).
///
/// PCM comes out at the stream's own rate and channel count (Opus always
/// decodes at 48 kHz, the rate the format is coded at), as 32-bit float in
/// the same standard format AVAudioFile gives, so an Ogg track and, say, a
/// FLAC at the same rate join gaplessly. No resampling, no gain other than
/// the Opus header's output gain, which is part of decoding an Opus stream.
///
/// The length is exact: vorbisfile and opusfile trim the codec delay (Opus
/// pre-skip) and the end padding by the granule positions, and seek to the
/// sample. So consecutive tracks cut from one recording join sample for
/// sample.
///
/// How it schedules (the engine wants a range scheduled at once, ahead of
/// the next track's): every buffer of the range is scheduled immediately,
/// but they share a ring of a few seconds of memory. Buffer `k` points at
/// slot `k % ringSlots`, and a background queue decodes chunk `k` into its
/// slot once the node has consumed chunk `k - ringSlots`, many seconds
/// before the node reaches it. AVAudioPlayerNode reads a buffer's memory
/// when it plays it, not when it is scheduled. Memory stays a few MB per
/// track however long the track is.
///
/// The decoding before the node is touched (the seek, the first chunks, the
/// buffers) is [prepare], which the engine runs off the main thread for the
/// entry that follows a gapless join; [schedule] then only hands the
/// buffers to the node. Unchecked Sendable: used by one thread at a time
/// ([TrackSource]).
final class OggTrackSource: TrackSource, @unchecked Sendable {
  enum Codec: Sendable {
    case vorbis, opus
  }

  let processingFormat: AVAudioFormat
  let length: AVAudioFramePosition
  let format: EngineFormat

  private let url: URL
  private let codec: Codec
  /// The decoder opened (and checked) by init, kept for the first schedule.
  private var opened: OggDecoder?
  private let feeds = OggFeeds()

  init(url: URL, codec: Codec) throws {
    let decoder = try OggDecoder(url: url, codec: codec)
    try decoder.check(url: url)
    self.url = url
    self.codec = codec
    opened = decoder
    length = decoder.length
    processingFormat = AVAudioFormat(
      standardFormatWithSampleRate: Double(decoder.sampleRate), channelLayout: decoder.layout)
    self.format = EngineFormat(
      codec: codec == .vorbis ? "vorbis" : "opus",
      sampleRate: Int64(decoder.sampleRate),
      channelCount: Int64(decoder.channels),
      bitsPerSample: nil)
  }

  /// The engine has let go of the track (a seek, a skip, a new queue): its
  /// buffers were stopped with the node, so stop decoding for them.
  deinit { feeds.cancelAll() }

  /// The engine is stopping the node under this source's buffers (or the
  /// system has): stop decoding for them now.
  func cancel() { feeds.cancelAll() }

  #if DEBUG
    /// Feeds alive now (debugEngine `liveOggFeeds`): a feed lives while its
    /// source, its node buffers' callbacks or its queue work hold it.
    fileprivate static let feedCount = SharedInt()
    static var liveFeeds: Int { feedCount.value }
  #endif

  /// The feed [prepare] made, kept for the [schedule] of the same range.
  private var prepared: OggFeed?

  func prepare(from start: AVAudioFramePosition, frameCount: AVAudioFrameCount) {
    prepared = makeFeed(from: start, frameCount: frameCount)
  }

  func schedule(
    on node: AVAudioPlayerNode, from start: AVAudioFramePosition,
    frameCount: AVAudioFrameCount, completion: @escaping @Sendable () -> Void
  ) {
    let feed: OggFeed
    if let prepared, prepared.covers(start: start, frameCount: Int(frameCount)) {
      feed = prepared
    } else {
      prepared?.cancel()
      feed = makeFeed(from: start, frameCount: frameCount)
    }
    prepared = nil
    feed.schedule(on: node, completion: completion)
  }

  /// A feed for the range, its first chunks decoded and its buffers made.
  private func makeFeed(from start: AVAudioFramePosition, frameCount: AVAudioFrameCount)
    -> OggFeed
  {
    let decoder: OggDecoder
    if let opened {
      decoder = opened
      self.opened = nil
    } else if let reopened = try? OggDecoder(url: url, codec: codec) {
      decoder = reopened
    } else {
      // The file went away since init: the range plays as silence.
      decoder = OggDecoder.silent(channels: Int(processingFormat.channelCount))
    }
    let feed = OggFeed(
      decoder: decoder, format: processingFormat, start: start, frameCount: Int(frameCount))
    feeds.add(feed)
    feed.prepare()
    return feed
  }

  // MARK: - Choosing by content

  /// The codec of the Ogg stream at [url], from its first page (`OggS`,
  /// then the first packet: `\x01vorbis` or `OpusHead`), whatever the file
  /// is called. Nil for anything else, Ogg FLAC and Speex included.
  nonisolated static func codec(of url: URL) -> Codec? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    guard let head = try? handle.read(upToCount: 27 + 255 + 8) else { return nil }
    return codec(ofHead: [UInt8](head))
  }

  nonisolated static func codec(ofHead b: [UInt8]) -> Codec? {
    guard b.count > 27, b[0...3] == [0x4f, 0x67, 0x67, 0x53] else { return nil }  // "OggS"
    let packet = 27 + Int(b[26])
    func starts(_ magic: [UInt8]) -> Bool {
      b.count >= packet + magic.count && Array(b[packet..<packet + magic.count]) == magic
    }
    if starts([0x01] + Array("vorbis".utf8)) { return .vorbis }
    if starts(Array("OpusHead".utf8)) { return .opus }
    return nil
  }
}

// MARK: - The feed: one scheduled range, decoded into a ring

/// Chunk size and ring length. 16 slots of 32768 frames: about 11 s at
/// 48 kHz (2.7 s at 192 kHz) of decoded audio ahead, 4 MB for stereo.
private let chunkFrames = 32768
private let ringSlots = 16
/// Chunks decoded before any buffer is scheduled (OggFeed.prepare), so the
/// start never waits on the background queue.
private let chunksUpFront = 2

/// The feeds of one source, cancelled together when the source goes.
private final class OggFeeds: @unchecked Sendable {
  private let lock = NSLock()
  private var feeds: [OggFeed] = []

  func add(_ feed: OggFeed) {
    lock.withLock { feeds.append(feed) }
  }

  func cancelAll() {
    for feed in lock.withLock({ feeds }) { feed.cancel() }
  }
}

/// Decoded PCM, `ringSlots` chunks, one non-interleaved run per channel.
private final class Ring: @unchecked Sendable {
  let channels: Int
  let memory: UnsafeMutablePointer<Float>

  init(channels: Int) {
    self.channels = channels
    let count = ringSlots * channels * chunkFrames
    memory = .allocate(capacity: count)
    memory.initialize(repeating: 0, count: count)
  }

  deinit { memory.deallocate() }

  func channel(_ c: Int, slot: Int) -> UnsafeMutablePointer<Float> {
    memory + (slot * channels + c) * chunkFrames
  }
}

/// One `schedule` call: frames `start ..< start + frameCount` of the
/// decoder's stream, as a run of buffers over a [Ring].
private final class OggFeed: @unchecked Sendable {
  private let decoder: OggDecoder
  private let format: AVAudioFormat
  private let start: Int64
  private let frameCount: Int
  private let chunks: Int
  private let ring: Ring
  private let queue = DispatchQueue(label: "neupod_audio.ogg", qos: .userInitiated)

  private let lock = NSLock()
  private var cancelled = false

  /// The next chunk the decoder's read position is at (queue only, once
  /// scheduling has handed over).
  private var nextChunk = 0

  init(decoder: OggDecoder, format: AVAudioFormat, start: Int64, frameCount: Int) {
    self.decoder = decoder
    self.format = format
    self.start = start
    self.frameCount = frameCount
    chunks = (frameCount + chunkFrames - 1) / chunkFrames
    ring = Ring(channels: Int(format.channelCount))
    #if DEBUG
      OggTrackSource.feedCount.value += 1
    #endif
  }

  #if DEBUG
    deinit { OggTrackSource.feedCount.value -= 1 }
  #endif

  func cancel() { lock.withLock { cancelled = true } }

  private var isCancelled: Bool { lock.withLock { cancelled } }

  /// The buffers [prepare] made, one per chunk.
  private var buffers: [AVAudioPCMBuffer] = []

  func covers(start: Int64, frameCount: Int) -> Bool {
    start == self.start && frameCount == self.frameCount
  }

  /// Seeks, decodes the first chunks (so the start never waits on the
  /// background queue), sets the queue decoding the rest of the first ring,
  /// and makes every chunk's buffer. On any thread, once, before [schedule].
  func prepare() {
    guard chunks > 0 else { return }
    decoder.seek(to: start)
    for k in 0..<min(chunksUpFront, chunks) { decode(k) }
    // The rest of the first ring, on the queue (queued before any
    // consumed callback can queue a later chunk).
    queue.async { [self] in
      for k in chunksUpFront..<max(chunksUpFront, min(ringSlots, chunks)) { fill(k) }
    }
    buffers = (0..<chunks).map(makeBuffer)
  }

  /// Hands the prepared buffers to [node], in order.
  func schedule(on node: AVAudioPlayerNode, completion: @escaping @Sendable () -> Void) {
    guard chunks > 0 else {
      DispatchQueue.main.async { completion() }
      return
    }
    let buffers = self.buffers
    self.buffers = []
    for k in 0..<chunks {
      let buffer = buffers[k]
      if k == chunks - 1 {
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion() }
      } else {
        // Consumed: the node has read the slot, so the chunk a ring later
        // may be decoded into it.
        node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [self] _ in
          queue.async { self.release(k) }
        }
      }
    }
  }

  private func frames(of k: Int) -> Int { min(chunkFrames, frameCount - k * chunkFrames) }

  private func makeBuffer(_ k: Int) -> AVAudioPCMBuffer {
    let n = frames(of: k)
    let slot = k % ringSlots
    let channels = ring.channels
    let list = AudioBufferList.allocate(maximumBuffers: channels)
    for c in 0..<channels {
      list[c] = AudioBuffer(
        mNumberChannels: 1, mDataByteSize: UInt32(n * MemoryLayout<Float>.size),
        mData: UnsafeMutableRawPointer(ring.channel(c, slot: slot)))
    }
    let ring = self.ring
    let buffer = AVAudioPCMBuffer(
      pcmFormat: format, bufferListNoCopy: list.unsafePointer,
      deallocator: { _ in
        withExtendedLifetime(ring) { free(list.unsafeMutablePointer) }
      })!
    buffer.frameLength = AVAudioFrameCount(n)
    return buffer
  }

  /// The node has consumed chunk [k]: clear its slot, so that if decoding
  /// ever falls behind the node plays silence there rather than audio a
  /// ring old, then decode the chunk a ring later into it.
  private func release(_ k: Int) {
    // A cancelled feed's buffers are stopped: nothing will read the slot.
    guard !isCancelled else { return }
    let slot = k % ringSlots
    for c in 0..<ring.channels {
      ring.channel(c, slot: slot).update(repeating: 0, count: chunkFrames)
    }
    fill(k + ringSlots)
  }

  /// Decodes chunk [k] on the queue, unless the feed was cancelled.
  private func fill(_ k: Int) {
    guard k < chunks, !isCancelled else { return }
    decode(k)
  }

  /// Decodes chunk [k] into its slot; whatever the stream cannot give
  /// (a damaged or truncated file) is silence, never a ring-old chunk.
  private func decode(_ k: Int) {
    if k != nextChunk { decoder.seek(to: start + Int64(k * chunkFrames)) }
    nextChunk = k + 1
    let n = frames(of: k)
    let slot = k % ringSlots
    let out = (0..<ring.channels).map { ring.channel($0, slot: slot) }
    var done = 0
    while done < n {
      let got = decoder.read(into: out, at: done, frames: n - done)
      if got <= 0 { break }
      done += got
    }
    if done < n {
      for p in out { (p + done).update(repeating: 0, count: n - done) }
    }
  }
}

// MARK: - The decoder

/// vorbisfile or opusfile on one open file. Used by one thread at a time.
final class OggDecoder: @unchecked Sendable {
  let sampleRate: Int
  let channels: Int
  let length: Int64
  let layout: AVAudioChannelLayout

  private enum Handle {
    case vorbis(UnsafeMutablePointer<OggVorbis_File>)
    case opus(OpaquePointer)
    case silent
  }

  private let handle: Handle
  /// Output channel of each decoded channel (Vorbis order to Core Audio's).
  private let map: [Int]
  /// opusfile returns interleaved samples.
  private var interleaved: [Float] = []
  /// A seek failed: the stream's position is unknown, so the rest reads as
  /// the end (silence), never as audio from the wrong place.
  private var exhausted = false

  /// What a header may claim and still be played: mono to 7.1, 8 kHz to
  /// 384 kHz. Anything else (a hostile or broken header can claim 255
  /// channels or a rate of 1 Hz) is reported unplayable, never allocated
  /// for.
  static let channelRange = 1...8
  static let rateRange = 8000...384_000

  static func failure(_ reason: String, url: URL) -> NSError {
    NSError(
      domain: "neupod_audio", code: 2,
      userInfo: [
        NSLocalizedDescriptionKey: "Cannot play \(url.lastPathComponent): \(reason)"
      ])
  }

  init(url: URL, codec: OggTrackSource.Codec) throws {
    let path = url.path
    switch codec {
    case .vorbis:
      let vf = UnsafeMutablePointer<OggVorbis_File>.allocate(capacity: 1)
      let result = ov_fopen(path, vf)
      guard result == 0 else {
        vf.deallocate()
        throw Self.failure("not a readable Ogg Vorbis file (vorbisfile \(result))", url: url)
      }
      let streams = ov_streams(vf)
      let first = ov_info(vf, 0)!.pointee
      for i in 0..<streams {
        let info = ov_info(vf, Int32(i))!.pointee
        guard info.rate == first.rate, info.channels == first.channels else {
          ov_clear(vf)
          vf.deallocate()
          throw Self.failure("its chained streams change format", url: url)
        }
      }
      guard Self.channelRange.contains(Int(first.channels)),
        Self.rateRange.contains(Int(first.rate))
      else {
        ov_clear(vf)
        vf.deallocate()
        throw Self.failure(
          "unsupported format (\(first.channels) channels at \(first.rate) Hz)", url: url)
      }
      let total = ov_pcm_total(vf, -1)
      guard ov_seekable(vf) != 0, total >= 0 else {
        ov_clear(vf)
        vf.deallocate()
        throw Self.failure("its length cannot be read", url: url)
      }
      handle = .vorbis(vf)
      sampleRate = Int(first.rate)
      channels = Int(first.channels)
      length = total
    case .opus:
      var error: Int32 = 0
      guard let of = op_open_file(path, &error) else {
        throw Self.failure("not a readable Ogg Opus file (opusfile \(error))", url: url)
      }
      let count = op_channel_count(of, 0)
      for i in 0..<op_link_count(of) where op_channel_count(of, i) != count {
        op_free(of)
        throw Self.failure("its chained streams change format", url: url)
      }
      guard Self.channelRange.contains(Int(count)) else {
        op_free(of)
        throw Self.failure("unsupported format (\(count) channels)", url: url)
      }
      let total = op_pcm_total(of, -1)
      guard op_seekable(of) != 0, total >= 0 else {
        op_free(of)
        throw Self.failure("its length cannot be read", url: url)
      }
      handle = .opus(of)
      sampleRate = 48000
      channels = Int(count)
      length = total
      // Mapping family 255 has no defined channel order.
      if op_head(of, 0)!.pointee.mapping_family == 255 {
        (map, layout) = Self.discrete(channels)
        return
      }
    }
    (map, layout) = Self.vorbisOrder(channels)
  }

  /// A stand-in that gives no audio, for a file that vanished after init.
  static func silent(channels: Int) -> OggDecoder { OggDecoder(silentChannels: channels) }

  private init(silentChannels: Int) {
    handle = .silent
    sampleRate = 48000
    channels = silentChannels
    length = 0
    (map, layout) = Self.discrete(silentChannels)
  }

  deinit {
    switch handle {
    case .vorbis(let vf):
      ov_clear(vf)
      vf.deallocate()
    case .opus(let of): op_free(of)
    case .silent: break
    }
  }

  /// Decodes the start, so that a file whose headers parse but whose audio
  /// does not fails when it is opened, as other unplayable files do.
  func check(url: URL) throws {
    guard length > 0 else { return }
    let probe = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 4096) }
    defer { probe.forEach { $0.deallocate() } }
    let got = read(into: probe, at: 0, frames: 4096)
    if got <= 0 { throw Self.failure("its audio does not decode", url: url) }
    if !seek(to: 0) { throw Self.failure("it cannot be read from the start again", url: url) }
  }

  /// Seeks to [frame]; false (and the decoder exhausted, so the rest is
  /// silence) if it failed.
  @discardableResult
  func seek(to frame: Int64) -> Bool {
    let ok: Bool
    switch handle {
    case .vorbis(let vf): ok = ov_pcm_seek(vf, frame) == 0
    case .opus(let of): ok = op_pcm_seek(of, frame) == 0
    case .silent: ok = true
    }
    exhausted = !ok
    return ok
  }

  /// Reads up to [frames] frames into channel runs [out] from offset [at].
  /// Returns the frames read: 0 at the end of the stream or on an error
  /// it cannot read past. A hole (a lost page) is skipped.
  func read(into out: [UnsafeMutablePointer<Float>], at offset: Int, frames: Int) -> Int {
    if exhausted { return 0 }
    switch handle {
    case .vorbis(let vf):
      var pcm: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>? = nil
      var section: Int32 = 0
      while true {
        let got = Int(ov_read_float(vf, &pcm, Int32(min(frames, 4096)), &section))
        if got == Int(OV_HOLE) { continue }
        guard got > 0, let pcm else { return 0 }
        for c in 0..<channels {
          (out[map[c]] + offset).update(from: pcm[c]!, count: got)
        }
        return got
      }
    case .opus(let of):
      let want = min(frames, 5760) * channels
      if interleaved.count < want { interleaved = [Float](repeating: 0, count: want) }
      return interleaved.withUnsafeMutableBufferPointer { buf in
        while true {
          let got = Int(op_read_float(of, buf.baseAddress, Int32(want), nil))
          if got == Int(OP_HOLE) { continue }
          guard got > 0 else { return 0 }
          for c in 0..<channels {
            let dest = out[map[c]] + offset
            var i = c
            for f in 0..<got {
              dest[f] = buf[i]
              i += channels
            }
          }
          return got
        }
      }
    case .silent:
      return 0
    }
  }

  // MARK: Channel order

  /// The Vorbis channel order (Vorbis I spec 4.3.9; Opus mapping family 1
  /// uses it too) mapped to a Core Audio layout. `map[i]` is the output
  /// channel of decoded channel `i`.
  private static func vorbisOrder(_ n: Int) -> ([Int], AVAudioChannelLayout) {
    let known: [Int: (AudioChannelLayoutTag, [Int])] = [
      1: (kAudioChannelLayoutTag_Mono, [0]),
      2: (kAudioChannelLayoutTag_Stereo, [0, 1]),
      // L C R -> MPEG 3.0 A: L R C
      3: (kAudioChannelLayoutTag_MPEG_3_0_A, [0, 2, 1]),
      // FL FR RL RR -> Quadraphonic: L R Ls Rs
      4: (kAudioChannelLayoutTag_Quadraphonic, [0, 1, 2, 3]),
      // FL C FR RL RR -> MPEG 5.0 A: L R C Ls Rs
      5: (kAudioChannelLayoutTag_MPEG_5_0_A, [0, 2, 1, 3, 4]),
      // FL C FR RL RR LFE -> MPEG 5.1 A: L R C LFE Ls Rs
      6: (kAudioChannelLayoutTag_MPEG_5_1_A, [0, 2, 1, 4, 5, 3]),
      // FL C FR SL SR RC LFE -> MPEG 6.1 A: L R C LFE Ls Rs Cs
      7: (kAudioChannelLayoutTag_MPEG_6_1_A, [0, 2, 1, 4, 5, 6, 3]),
      // FL C FR SL SR RL RR LFE -> MPEG 7.1 C: L R C LFE Ls Rs Rls Rrs
      8: (kAudioChannelLayoutTag_MPEG_7_1_C, [0, 2, 1, 4, 5, 6, 7, 3]),
    ]
    guard let (tag, map) = known[n] else { return discrete(n) }
    return (map, AVAudioChannelLayout(layoutTag: tag)!)
  }

  private static func discrete(_ n: Int) -> ([Int], AVAudioChannelLayout) {
    (
      Array(0..<n),
      AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(n))!
    )
  }
}

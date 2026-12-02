// SPDX-License-Identifier: MPL-2.0

import AVFoundation

/// One opened track, as [AudioEngine] plays it: PCM in a processing format,
/// scheduled on the engine's player node a stretch at a time.
///
/// The seam for decoders the system does not have (decision 0014):
/// [OggTrackSource] (OggTrackSource.swift) plays Ogg Vorbis and Ogg Opus
/// through the bundled Xiph decoders (owner decision 5, decision 0015);
/// [TrackSources.open] is the one place that picks a source. The engine
/// itself only ever sees this protocol.
///
/// The engine opens a new source for every load (a new track, a seek, a
/// reschedule) and lets go of it once its frames have played or the node
/// was stopped under them. Before the node is stopped under a schedule, or
/// when the system has stopped it, the engine calls [cancel], so a source
/// that decodes ahead (OggTrackSource) stops at once rather than when it is
/// released.
///
/// Threads: a source is opened, and may be [prepare]d, off the main thread
/// (the engine's prepare queue, for the entry that follows a gapless join),
/// then handed to the main actor, which alone uses it from then on: one
/// thread at a time, never two.
protocol TrackSource: AnyObject, Sendable {
  /// The PCM format the source schedules (the node is connected in it).
  /// Two tracks join gaplessly only when these match (sample rate,
  /// channels, layout).
  var processingFormat: AVAudioFormat { get }

  /// Length in frames of [processingFormat].
  var length: AVAudioFramePosition { get }

  /// The file's own format, for the Now Playing format line.
  var format: EngineFormat { get }

  /// Does the work [schedule] would do before touching the node (Ogg:
  /// seeking, decoding the first chunks, making the buffers), for the same
  /// range, so that the schedule that follows is quick. Called off the main
  /// thread, before the source is handed over; optional.
  func prepare(from start: AVAudioFramePosition, frameCount: AVAudioFrameCount)

  /// Schedules frames `start ..< start + frameCount` on [node], after
  /// anything already scheduled. [completion] runs (on any thread) once
  /// they have been played back, or when the node is stopped.
  func schedule(
    on node: AVAudioPlayerNode, from start: AVAudioFramePosition,
    frameCount: AVAudioFrameCount, completion: @escaping @Sendable () -> Void)

  /// The frames scheduled so far will not be played: stop any work for
  /// them. The source is not scheduled again afterwards.
  func cancel()
}

/// Opens the right [TrackSource] for a file, on any thread.
enum TrackSources {
  /// Opens [url], choosing the decoder by the file's content, not its
  /// name: an Ogg stream of Vorbis or Opus goes to the bundled decoders
  /// (even where AVAudioFile could open it: iOS 18 cannot, and later
  /// versions are not exact at the ends, decision 0015), anything else to
  /// AVAudioFile. A file neither can read throws, and the engine reports the
  /// entry as unplayable.
  static func open(_ url: URL) throws -> TrackSource {
    if let codec = OggTrackSource.codec(of: url) {
      return try OggTrackSource(url: url, codec: codec)
    }
    return try AVAudioFileSource(url: url)
  }
}

/// The system decoders through AVAudioFile: FLAC, ALAC, MP3, AAC, WAV.
/// AVAudioFile reads and converts on the engine's thread
/// (`scheduleSegment`), so no buffers are held here. Unchecked Sendable:
/// used by one thread at a time ([TrackSource]).
final class AVAudioFileSource: TrackSource, @unchecked Sendable {
  private let file: AVAudioFile

  init(url: URL) throws {
    file = try AVAudioFile(forReading: url)
    // AVAudioFile opens an ALAC file with damaged packets and plays it
    // (noise, then silence) without an error: decode its first packets
    // (AlacCheck.swift).
    if file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatAppleLossless {
      try AlacCheck.verify(url, length: file.length)
    }
  }

  var processingFormat: AVAudioFormat { file.processingFormat }

  var length: AVAudioFramePosition { file.length }

  var format: EngineFormat {
    let description = file.fileFormat.streamDescription.pointee
    let codec: String
    var bits: Int64? = nil
    switch description.mFormatID {
    case kAudioFormatFLAC, kAudioFormatAppleLossless:
      codec = description.mFormatID == kAudioFormatFLAC ? "flac" : "alac"
      // Both formats carry the source bit depth in the flags (kAppleLosslessFormatFlag_*).
      bits = [1: 16, 2: 20, 3: 24, 4: 32][description.mFormatFlags]
    case kAudioFormatMPEGLayer3: codec = "mp3"
    case kAudioFormatMPEG4AAC: codec = "aac"
    case kAudioFormatLinearPCM:
      codec = "pcm"
      bits = Int64(description.mBitsPerChannel)
    default: codec = fourCC(description.mFormatID)
    }
    return EngineFormat(
      codec: codec,
      sampleRate: Int64(file.fileFormat.sampleRate),
      channelCount: Int64(file.fileFormat.channelCount),
      bitsPerSample: bits)
  }

  func schedule(
    on node: AVAudioPlayerNode, from start: AVAudioFramePosition,
    frameCount: AVAudioFrameCount, completion: @escaping @Sendable () -> Void
  ) {
    node.scheduleSegment(
      file, startingFrame: start, frameCount: frameCount, at: nil,
      completionCallbackType: .dataPlayedBack
    ) { _ in completion() }
  }

  /// AVAudioFile is read by the node itself: nothing to decode ahead.
  func prepare(from start: AVAudioFramePosition, frameCount: AVAudioFrameCount) {}

  /// AVAudioFile is read by the node itself: nothing to stop.
  func cancel() {}
}

private func fourCC(_ code: AudioFormatID) -> String {
  let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
  return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(code)"
}

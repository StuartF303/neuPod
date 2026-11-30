// SPDX-License-Identifier: MPL-2.0

import AVFoundation

/// One opened track, as [AudioEngine] plays it: PCM in a processing format,
/// scheduled on the engine's player node a stretch at a time.
///
/// The seam for decoders the system does not have (decision 0014): a source
/// for Ogg Opus and Ogg Vorbis (the bundled Xiph decoders, owner decision 5)
/// goes in its own file, decodes to PCM buffers and schedules them with
/// `scheduleBuffer`; [TrackSources.open] is the one place that picks it.
/// The engine itself only ever sees this protocol.
@MainActor
protocol TrackSource: AnyObject {
  /// The PCM format the source schedules (the node is connected in it).
  /// Two tracks join gaplessly only when these match (sample rate,
  /// channels, layout).
  var processingFormat: AVAudioFormat { get }

  /// Length in frames of [processingFormat].
  var length: AVAudioFramePosition { get }

  /// The file's own format, for the Now Playing format line.
  var format: EngineFormat { get }

  /// Schedules frames `start ..< start + frameCount` on [node], after
  /// anything already scheduled. [completion] runs (on any thread) once
  /// they have been played back, or when the node is stopped.
  func schedule(
    on node: AVAudioPlayerNode, from start: AVAudioFramePosition,
    frameCount: AVAudioFrameCount, completion: @escaping @Sendable () -> Void)
}

/// Opens the right [TrackSource] for a file.
@MainActor
enum TrackSources {
  /// Opens [url]. A format the system cannot read throws, and the engine
  /// reports the entry as unplayable. To add a decoder (Ogg, phase 4), put
  /// its source in its own file and pick it here, ahead of AVAudioFile.
  static func open(_ url: URL) throws -> TrackSource {
    try AVAudioFileSource(url: url)
  }
}

/// The system decoders through AVAudioFile: FLAC, ALAC, MP3, AAC, WAV.
/// AVAudioFile reads and converts on the engine's thread
/// (`scheduleSegment`), so no buffers are held here.
@MainActor
final class AVAudioFileSource: TrackSource {
  private let file: AVAudioFile

  init(url: URL) throws {
    file = try AVAudioFile(forReading: url)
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
}

private func fourCC(_ code: AudioFormatID) -> String {
  let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
  return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(code)"
}

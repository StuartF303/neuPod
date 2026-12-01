// SPDX-License-Identifier: MPL-2.0

import AudioToolbox
import Foundation

/// The open-time check of an ALAC file (AVAudioFileSource).
///
/// AVAudioFile opens a file whose ALAC packets are damaged without an
/// error, and plays it to its end: the system decoder gives no frames for a
/// packet it cannot decode (its element header fails Apple's own checks,
/// as in the decoder Android uses, decision 0016), but reports no error, and
/// AVAudioFile's reader then carries on with the next packet that does
/// decode, often noise, and pads the rest of the file's length with
/// silence. Measured on macOS (2026-12-01): the phase 4 damaged fixture
/// (the 24-bit one with every 7th byte of its packets flipped) gives 0
/// frames for its first three packets, then 4096 frames of full-scale noise
/// (decision 0016).
///
/// So the first packets are decoded here, one at a time, with the same
/// system decoder (AudioConverter), and each must give the frames the
/// packet table says it holds (the frames up to the next packet); the
/// file's last packet may give fewer, down to what the file's length leaves
/// for it (an encoder's partial last frame). A packet that gives no frames
/// always fails. A file that fails is unplayable, as one AVAudioFile cannot
/// open: the engine reports it, or skips it when the queue reached it by
/// itself (decision 0014). Damage only later in the file is not seen here;
/// it plays as AVAudioFile plays it.
///
/// A file that passed is remembered by path, size and modification time,
/// so a seek or a reload of it does not decode its packets again.
enum AlacCheck {
  /// Packets decoded at open: about 0.75 s at 44.1 kHz. The whole check
  /// costs about 2 ms on an M-series Mac, most of it opening the file and
  /// the converter (decision 0016).
  static let packetsChecked = 8

  /// Throws if the ALAC file at [url] has no packet table that covers its
  /// [length], or one of its first packets does not decode in full. On any
  /// thread.
  static func verify(_ url: URL, length: Int64) throws {
    let key = Passed.key(url)
    if let key, Passed.contains(key) { return }
    try check(url, length: length)
    if let key { Passed.insert(key) }
  }

  private static func check(_ url: URL, length: Int64) throws {
    func failure(_ reason: String) -> NSError {
      NSError(
        domain: "neupod_audio", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Cannot play \(url.lastPathComponent): \(reason)"])
    }
    var fileId: AudioFileID?
    guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileId) == noErr, let file = fileId
    else { throw failure("it cannot be read") }
    defer { AudioFileClose(file) }

    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &format) == noErr,
      format.mFormatID == kAudioFormatAppleLossless, format.mChannelsPerFrame > 0
    else { throw failure("its ALAC format cannot be read") }

    var cookieSize: UInt32 = 0
    guard
      AudioFileGetPropertyInfo(file, kAudioFilePropertyMagicCookieData, &cookieSize, nil)
        == noErr, cookieSize > 0
    else { throw failure("it has no ALAC configuration") }
    var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
    guard
      AudioFileGetProperty(file, kAudioFilePropertyMagicCookieData, &cookieSize, &cookie) == noErr
    else { throw failure("it has no ALAC configuration") }

    var packetCount: UInt64 = 0
    size = UInt32(MemoryLayout<UInt64>.size)
    guard
      AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &size, &packetCount)
        == noErr
    else { throw failure("its packet table cannot be read") }
    let packets = Int64(packetCount)
    let perPacket = Int64(format.mFramesPerPacket)
    guard length <= 0 || (packets > 0 && (perPacket == 0 || packets * perPacket >= length))
    else { throw failure("its packet table does not cover its length") }
    guard packets > 0 else { return }

    var maxPacket: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    guard
      AudioFileGetProperty(file, kAudioFilePropertyMaximumPacketSize, &size, &maxPacket) == noErr,
      maxPacket > 0
    else { throw failure("its packet table cannot be read") }

    var table = AudioFilePacketTableInfo()
    size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
    if AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &size, &table) != noErr {
      table = AudioFilePacketTableInfo()
    }

    /// The first frame of packet [i] in the decoded stream (priming
    /// included), from the packet table; nil if the file cannot say.
    func frame(ofPacket i: Int64) -> Int64? {
      var t = AudioFramePacketTranslation(mFrame: 0, mPacket: i, mFrameOffsetInPacket: 0)
      var tsize = UInt32(MemoryLayout<AudioFramePacketTranslation>.size)
      if AudioFileGetProperty(file, kAudioFilePropertyPacketToFrame, &tsize, &t) == noErr {
        return t.mFrame
      }
      return perPacket > 0 ? i * perPacket : nil
    }

    // Interleaved float, any rate and depth: only the frame count matters.
    var pcm = AudioStreamBasicDescription(
      mSampleRate: format.mSampleRate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: 4 * format.mChannelsPerFrame, mFramesPerPacket: 1,
      mBytesPerFrame: 4 * format.mChannelsPerFrame, mChannelsPerFrame: format.mChannelsPerFrame,
      mBitsPerChannel: 32, mReserved: 0)
    var converterRef: AudioConverterRef?
    guard AudioConverterNew(&format, &pcm, &converterRef) == noErr, let converter = converterRef
    else { throw failure("its ALAC format is not supported") }
    defer { AudioConverterDispose(converter) }
    guard
      AudioConverterSetProperty(
        converter, kAudioConverterDecompressionMagicCookie, cookieSize, cookie) == noErr
    else { throw failure("its ALAC configuration is not valid") }

    // Room for the largest packet ALAC allows (frameLength 16384), plus one
    // to see a packet that gives more than it holds.
    let room = max(perPacket, 16384) + 1
    let feed = PacketFeed(capacity: Int(maxPacket))
    var out = [Float](repeating: 0, count: Int(room) * Int(format.mChannelsPerFrame))
    for i in 0..<min(packets, Int64(packetsChecked)) {
      guard feed.read(file, packet: i) else { throw failure("packet \(i) cannot be read") }
      AudioConverterReset(converter)
      var frames = UInt32(room)
      let status: OSStatus = out.withUnsafeMutableBytes { raw in
        var list = AudioBufferList(
          mNumberBuffers: 1,
          mBuffers: AudioBuffer(
            mNumberChannels: format.mChannelsPerFrame, mDataByteSize: UInt32(raw.count),
            mData: raw.baseAddress))
        return AudioConverterFillComplexBuffer(
          converter, PacketFeed.supply, Unmanaged.passUnretained(feed).toOpaque(), &frames, &list,
          nil)
      }
      // What the packet holds, from the packet table: the frames up to the
      // next packet. The last packet may give fewer (a partial last frame),
      // but at least what the file's length leaves for it.
      let got = Int64(frames)
      let first = frame(ofPacket: i)
      let last = i == packets - 1
      let next = last ? nil : frame(ofPacket: i + 1)
      let whole: Bool
      if let first, let next, next > first {
        whole = got == next - first
      } else if last, let first, length > 0 {
        let left = Int64(table.mPrimingFrames) + length - first
        whole = got >= max(1, left) && got < room
      } else {
        whole = got > 0 && got < room
      }
      guard status == noErr || status == PacketFeed.drained, whole else {
        throw failure("its audio does not decode (packet \(i): \(frames) frames, status \(status))")
      }
    }
  }
}

/// Files that passed [AlacCheck], by path, size and modification time (a
/// file rewritten in place is checked again). Bounded: cleared when full.
private enum Passed {
  private static let lock = NSLock()
  private static var keys: Set<String> = []
  private static let limit = 512

  static func key(_ url: URL) -> String? {
    guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
      let size = values.fileSize, let date = values.contentModificationDate
    else { return nil }
    return "\(url.path)\n\(size)\n\(date.timeIntervalSince1970)"
  }

  static func contains(_ key: String) -> Bool { lock.withLock { keys.contains(key) } }

  static func insert(_ key: String) {
    lock.withLock {
      if keys.count >= limit { keys.removeAll() }
      keys.insert(key)
    }
  }
}

/// Hands one packet to the converter, then says there is no more.
private final class PacketFeed {
  /// Returned by [supply] once its packet is given: not an error, the end
  /// of this packet's input.
  static let drained: OSStatus = 0x6e70_6b74  // 'npkt'

  private let capacity: Int
  private let bytes: UnsafeMutableRawPointer
  private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(
    capacity: 1)
  private var given = false

  init(capacity: Int) {
    self.capacity = capacity
    bytes = .allocate(byteCount: capacity, alignment: 16)
    description.initialize(to: AudioStreamPacketDescription())
  }

  deinit {
    bytes.deallocate()
    description.deallocate()
  }

  /// Reads [packet] from [file]; false if it could not be read whole.
  func read(_ file: AudioFileID, packet: Int64) -> Bool {
    var size = UInt32(capacity)
    var count: UInt32 = 1
    let status = AudioFileReadPacketData(
      file, false, &size, description, packet, &count, bytes)
    description.pointee.mStartOffset = 0
    given = false
    return status == noErr && count == 1 && size > 0
  }

  static let supply: AudioConverterComplexInputDataProc = { _, packets, data, descriptions, user in
    let feed = Unmanaged<PacketFeed>.fromOpaque(user!).takeUnretainedValue()
    guard !feed.given else {
      packets.pointee = 0
      return drained
    }
    feed.given = true
    packets.pointee = 1
    data.pointee.mNumberBuffers = 1
    data.pointee.mBuffers.mData = feed.bytes
    data.pointee.mBuffers.mDataByteSize = feed.description.pointee.mDataByteSize
    data.pointee.mBuffers.mNumberChannels = 0
    descriptions?.pointee = feed.description
    return noErr
  }
}

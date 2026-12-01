// SPDX-License-Identifier: MPL-2.0

#if DEBUG

  import AVFoundation

  /// The debug-only PCM capture (decision 0014, AudioHostApi.startPcmCapture):
  /// a tap on the engine's player node writes what the node renders (decoded,
  /// before the system mixer) to a float32 WAV file, with a mark where each
  /// entry's audio starts. Compiled out of release builds.
  ///
  /// The WAV is in the format of the first buffer the tap sees (the node's
  /// output format: the processing format of the track then loaded). A later
  /// track in another format (a mixed sample rate) is converted to it, so the
  /// file stays one stream.
  ///
  /// Marks. The entry current when the capture starts is marked at frame 0.
  /// Every segment the engine schedules is registered with its start in the
  /// node's player timeline (`timelineStart`), in the timeline's epoch (each
  /// flush of the node starts a new one). The tap records, for each buffer,
  /// its node (render) time and where it went in the file. The main thread,
  /// while the node plays, records each epoch's offset between node time and
  /// player time (`playerTime(forNodeTime:)`). The marks are worked out from
  /// these when the capture stops: a segment starts at node time offset +
  /// timelineStart, which falls in one recorded buffer. So a gapless join's
  /// mark is exact.
  ///
  /// Dropouts. An audio overload (the IO thread skipping a render cycle,
  /// common on a loaded simulator) loses a stretch of the entry: the tap
  /// then holds silence where it should have been, with the file's length
  /// and the marks unchanged. [OutputBreaks] sees each one as a break in the
  /// output unit's sample time; the capture reports where they fell
  /// (`dropouts`), placed in the file by host time.
  ///
  /// The tap block never calls the engine or the node: AVAudioEngine.stop()
  /// waits for a running tap block while holding the engine's lock, and
  /// `playerTime(forNodeTime:)` takes that lock (a deadlock, seen on the
  /// simulator).
  final class PcmRecorder: @unchecked Sendable {
    let path: String
    private let maxFrames: Int64?
    private let lock = NSLock()
    private let handle: FileHandle
    private let initialMark: PcmCaptureMark?

    /// One buffer the tap wrote: its node time and where it went in the file.
    private struct Written {
      let epoch: Int
      let nodeTime: AVAudioFramePosition
      let nodeFrames: AVAudioFramePosition
      let frame: Int64
      /// File frames per node frame (1 unless converted).
      let ratio: Double
      /// Host time of its render (0 if not valid), to place a dropout.
      let hostTime: UInt64
    }

    /// CAPDIAG (temporary): node-to-player offsets sampled on the main thread.
    private var offsetSamples: [(epoch: Int, nodeTime: AVAudioFramePosition, offset: AVAudioFramePosition)] = []
    private var sampler: DispatchSourceTimer?

    /// CAPDIAG (temporary). Main thread.
    func sample(node: AVAudioPlayerNode) {
      guard node.isPlaying, let nodeTime = node.lastRenderTime, nodeTime.isSampleTimeValid,
        let playerTime = node.playerTime(forNodeTime: nodeTime)
      else { return }
      lock.lock()
      defer { lock.unlock() }
      let offset = nodeTime.sampleTime - playerTime.sampleTime
      if let last = offsetSamples.last, last.epoch == epoch, last.offset == offset { return }
      offsetSamples.append((epoch, nodeTime.sampleTime, offset))
    }

    /// CAPDIAG (temporary): logs node-time gaps between tap buffers and offset changes. Under [lock].
    private func logTiming() {
      var gaps: [String] = []
      for i in 1..<max(written.count, 1) where written[i].epoch == written[i - 1].epoch {
        let expected = written[i - 1].nodeTime + written[i - 1].nodeFrames
        if written[i].nodeTime != expected {
          let hostGap = Self.seconds(written[i].hostTime &- written[i - 1].hostTime)
          gaps.append(
            "file \(written[i].frame): node \(written[i].nodeTime - expected) frames "
              + "(host step \(String(format: "%.4f", hostGap)) s for \(written[i - 1].nodeFrames) frames)")
        }
      }
      NSLog(
        "NEUPOD_CAPDIAG %@: %d buffers, %d node gaps: %@", (path as NSString).lastPathComponent,
        written.count, gaps.count, gaps.prefix(20).joined(separator: "; "))
      if let first = written.first, let last = written.last {
        NSLog(
          "NEUPOD_CAPDIAG %@: tap node %lld..%lld, file 0..%lld", (path as NSString).lastPathComponent,
          first.nodeTime, last.nodeTime + last.nodeFrames, frames)
      }
      NSLog("NEUPOD_CAPDIAG %@: zero runs %@", (path as NSString).lastPathComponent, zeroRuns())
      let changes = offsetSamples.map { "e\($0.epoch)@\($0.nodeTime):\($0.offset)" }
      NSLog(
        "NEUPOD_CAPDIAG %@: offsets %@", (path as NSString).lastPathComponent,
        changes.prefix(40).joined(separator: " "))
    }

    /// CAPDIAG2 (temporary): interior runs of >= 32 exact-zero frames, with the node time of each.
    private func zeroRuns() -> String {
      guard let format, let data = FileManager.default.contents(atPath: path), data.count > 44 else { return "?" }
      let ch = Int(format.channelCount)
      let n = (data.count - 44) / (4 * ch)
      var runs: [String] = []
      data.withUnsafeBytes { raw in
        let f = raw.baseAddress!.advanced(by: 44).assumingMemoryBound(to: Float32.self)
        func silent(_ i: Int) -> Bool { (0..<ch).allSatisfy { f[i * ch + $0] == 0 } }
        var first = 0
        while first < n, silent(first) { first += 1 }
        var last = n - 1
        while last > first, silent(last) { last -= 1 }
        var i = first
        while i <= last {
          if silent(i) {
            var j = i
            while j <= last, silent(j) { j += 1 }
            if j - i >= 32 {
              let w = written.last(where: { $0.frame <= Int64(i) })
              let node = w.map { $0.nodeTime + AVAudioFramePosition(Int64(i) - $0.frame) } ?? -1
              runs.append("file \(i) x\(j - i) (node \(node))")
            }
            i = j
          } else {
            i += 1
          }
        }
      }
      return runs.isEmpty ? "none" : runs.joined(separator: "; ")
    }

    // All below under [lock].
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var frames: Int64 = 0
    private var written: [Written] = []
    private var segments: [(epoch: Int, id: String, start: AVAudioFramePosition)] = []
    /// Node time minus player time, per epoch, once seen while playing.
    private var offsets: [Int: AVAudioFramePosition] = [:]
    private var epoch = 0
    /// Buffers the tap has delivered.
    private var buffers = 0
    private var finished = false
    private weak var node: AVAudioPlayerNode?
    /// The output unit's render cycles, for dropouts. Main thread.
    private var output: OutputBreaks?

    /// Creates the file at [path] (replacing any) and taps [node].
    /// [currentId] is the entry playing now, marked at frame 0.
    init(path: String, maxDurationMs: Int64, node: AVAudioPlayerNode, currentId: String?) throws {
      self.path = path
      // Only into the app's own temporary folder (a test's file), never
      // anywhere else, a music folder least of all (the read-only guard).
      // Symlinks resolved on both sides (/var is /private/var on iOS), so
      // neither a link out of the folder nor the system's own spelling of
      // it decides the check.
      let url = Self.resolved(URL(fileURLWithPath: path))
      let temp = Self.resolved(URL(fileURLWithPath: NSTemporaryDirectory()))
      guard url.path.hasPrefix(temp.path + "/") else {
        throw NSError(
          domain: "neupod_audio", code: 3,
          userInfo: [NSLocalizedDescriptionKey: "A capture goes in the temporary folder: \(path)"])
      }
      let folder = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      FileManager.default.createFile(atPath: url.path, contents: nil)
      handle = try FileHandle(forWritingTo: url)
      handle.write(Self.header(rate: 0, channels: 0, dataBytes: 0))
      let rate = node.outputFormat(forBus: 0).sampleRate
      maxFrames = maxDurationMs > 0 && rate > 0 ? maxDurationMs * Int64(rate) / 1000 : nil
      initialMark = currentId.map { PcmCaptureMark(itemId: $0, frame: 0) }
      install(on: node)
      output = OutputBreaks(unit: node.engine?.outputNode.audioUnit)
      // CAPDIAG (temporary)
      let timer = DispatchSource.makeTimerSource(queue: .main)
      timer.schedule(deadline: .now(), repeating: .milliseconds(10))
      timer.setEventHandler { [weak self, weak node] in
        guard let self, let node else { return }
        MainActor.assumeIsolated { self.sample(node: node) }
      }
      timer.resume()
      sampler = timer
    }

    /// A segment of entry [id] was scheduled at [timelineStart]. Main thread.
    func scheduled(id: String, timelineStart: AVAudioFramePosition) {
      lock.lock()
      defer { lock.unlock() }
      segments.append((epoch, id, timelineStart))
    }

    /// The engine is about to flush the node: a new timeline follows.
    /// Main thread.
    func timelineReset(node: AVAudioPlayerNode) {
      noteOffset(node: node)
      lock.lock()
      defer { lock.unlock() }
      epoch += 1
    }

    /// Records the epoch's node-to-player offset if the node is playing.
    /// Main thread only (it calls into the engine).
    func noteOffset(node: AVAudioPlayerNode) {
      guard node.isPlaying, let nodeTime = node.lastRenderTime, nodeTime.isSampleTimeValid,
        let playerTime = node.playerTime(forNodeTime: nodeTime)
      else { return }
      lock.lock()
      defer { lock.unlock() }
      if offsets[epoch] == nil { offsets[epoch] = nodeTime.sampleTime - playerTime.sampleTime }
    }

    /// The node is about to pause: player time stops while node time runs
    /// on, so the segments still to come move to a new epoch (with an offset
    /// of its own, noted once the node plays again). Main thread.
    func pausing(node: AVAudioPlayerNode) {
      noteOffset(node: node)
      var now: AVAudioFramePosition = 0
      if let nodeTime = node.lastRenderTime, let playerTime = node.playerTime(forNodeTime: nodeTime) {
        now = playerTime.sampleTime
      }
      lock.lock()
      defer { lock.unlock() }
      let old = epoch
      epoch += 1
      for i in segments.indices where segments[i].epoch == old && segments[i].start > now {
        segments[i].epoch = epoch
      }
    }

    /// The node was reconnected (another format): tap it again. Main thread.
    func reinstall(on node: AVAudioPlayerNode) {
      node.removeTap(onBus: 0)
      install(on: node)
    }

    /// Removes the tap, completes the WAV header and describes the file.
    /// [drain] (the engine is running): first waits, at most a second, for
    /// two more buffers, so that everything rendered before the call has
    /// reached the file (the tap delivers a little behind the render).
    /// Main thread.
    func finish(drain: Bool) -> PcmCapture {
      if drain {
        // A debug-only busy wait on the main thread, bounded at one second:
        // the tap's blocks run on the engine's own messenger queue, not the
        // main thread, so they keep arriving while this polls. Two more
        // buffers after the call means every buffer rendered before it has
        // been written (they are delivered in order).
        lock.lock()
        let target = buffers + 2
        lock.unlock()
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
          lock.lock()
          let seen = buffers
          lock.unlock()
          if seen >= target { break }
          usleep(10_000)
        }
      }
      sampler?.cancel()
      sampler = nil
      let diag = output?.diag ?? "no output unit"  // CAPDIAG (temporary)
      let seen = output?.stop()
      output = nil
      if let node {
        noteOffset(node: node)
        node.removeTap(onBus: 0)
      }
      lock.lock()
      defer { lock.unlock() }
      finished = true
      let dropouts = (seen?.breaks ?? []).map { frame(atHost: $0.before) }
      // CAPDIAG (temporary)
      NSLog(
        "NEUPOD_CAPDIAG %@: output %@; %d breaks: %@", (path as NSString).lastPathComponent, diag,
        seen?.count ?? 0,
        (seen?.breaks ?? []).map {
          String(
            format: "skip %.0f frames, host step %.4f s, file ~%lld", $0.frames,
            Self.seconds($0.after &- $0.before), frame(atHost: $0.before))
        }.joined(separator: "; "))
      logTiming()
      let rate = format?.sampleRate ?? 0
      let channels = Int(format?.channelCount ?? 0)
      handle.seek(toFileOffset: 0)
      handle.write(
        Self.header(rate: Int(rate), channels: channels, dataBytes: Int(frames) * channels * 4))
      try? handle.close()
      return PcmCapture(
        path: path, sampleRate: Int64(rate), channelCount: Int64(channels), bitsPerSample: 32,
        isFloat: true, frameCount: frames, marks: marks(), dropouts: dropouts)
    }

    /// The file frame rendered at host time [host]: the frame of the last
    /// buffer rendered at or before it, plus the time since. Under [lock].
    private func frame(atHost host: UInt64) -> Int64 {
      guard let rate = format?.sampleRate,
        let w = written.last(where: { $0.hostTime != 0 && $0.hostTime <= host })
      else { return 0 }
      return min(frames, w.frame + Int64(Self.seconds(host &- w.hostTime) * rate))
    }

    /// Host time ticks in seconds.
    private static func seconds(_ ticks: UInt64) -> Double {
      Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    private static let timebase: mach_timebase_info_data_t = {
      var info = mach_timebase_info_data_t()
      mach_timebase_info(&info)
      return info
    }()

    /// Each registered segment at the file frame where its first sample
    /// went, in file order. Under [lock].
    private func marks() -> [PcmCaptureMark] {
      var out: [PcmCaptureMark] = initialMark.map { [$0] } ?? []
      for segment in segments {
        guard let offset = offsets[segment.epoch] else { continue }
        let nodeTime = offset + segment.start
        guard
          let w = written.first(where: {
            $0.epoch >= segment.epoch && nodeTime >= $0.nodeTime
              && nodeTime < $0.nodeTime + $0.nodeFrames
          })
        else { continue }
        let frame = w.frame + Int64((Double(nodeTime - w.nodeTime) * w.ratio).rounded())
        out.append(PcmCaptureMark(itemId: segment.id, frame: frame))
      }
      return out.sorted { $0.frame < $1.frame }
    }

    private func install(on node: AVAudioPlayerNode) {
      self.node = node
      node.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, when in
        // No engine or node calls here: see the type's comment.
        self?.append(
          buffer, nodeTime: when.isSampleTimeValid ? when.sampleTime : nil,
          hostTime: when.isHostTimeValid ? when.hostTime : 0)
      }
    }

    private func append(
      _ buffer: AVAudioPCMBuffer, nodeTime: AVAudioFramePosition?, hostTime: UInt64
    ) {
      lock.lock()
      defer { lock.unlock() }
      guard !finished, buffer.frameLength > 0 else { return }
      buffers += 1
      if let maxFrames, frames >= maxFrames { return }
      if format == nil {
        format = AVAudioFormat(
          commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
          channels: buffer.format.channelCount, interleaved: false)
      }
      guard let format, let pcm = convert(buffer, to: format) else { return }
      if let nodeTime {
        written.append(
          Written(
            epoch: epoch, nodeTime: nodeTime,
            nodeFrames: AVAudioFramePosition(buffer.frameLength), frame: frames,
            ratio: format.sampleRate / buffer.format.sampleRate, hostTime: hostTime))
      }
      write(pcm)
    }

    /// [buffer] in [format]: as it is when it matches, else converted (a
    /// track at another rate or channel count than the first).
    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
      let f = buffer.format
      if f.sampleRate == format.sampleRate, f.channelCount == format.channelCount,
        f.commonFormat == .pcmFormatFloat32, !f.isInterleaved
      {
        return buffer
      }
      if converter == nil || converter?.inputFormat != f {
        converter = AVAudioConverter(from: f, to: format)
      }
      guard let converter else { return nil }
      let capacity = AVAudioFrameCount(
        (Double(buffer.frameLength) * format.sampleRate / f.sampleRate).rounded(.up) + 16)
      guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
      var given = false
      var error: NSError?
      converter.convert(to: out, error: &error) { _, status in
        if given {
          status.pointee = .noDataNow
          return nil
        }
        given = true
        status.pointee = .haveData
        return buffer
      }
      return error == nil ? out : nil
    }

    private func write(_ pcm: AVAudioPCMBuffer) {
      guard let channels = pcm.floatChannelData else { return }
      var count = Int64(pcm.frameLength)
      if let maxFrames { count = min(count, maxFrames - frames) }
      guard count > 0 else { return }
      let channelCount = Int(pcm.format.channelCount)
      var data = Data(count: Int(count) * channelCount * 4)
      data.withUnsafeMutableBytes { raw in
        let out = raw.bindMemory(to: Float32.self)
        for i in 0..<Int(count) {
          for c in 0..<channelCount { out[i * channelCount + c] = channels[c][i] }
        }
      }
      handle.write(data)
      frames += count
    }

    /// [url] standardized, with every symlink in the part of it that exists
    /// resolved (`resolvingSymlinksInPath` leaves a path that does not exist
    /// yet, such as a capture's new file, as it is).
    private static func resolved(_ url: URL) -> URL {
      var existing = url.standardizedFileURL
      var rest: [String] = []
      while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path) {
        rest.insert(existing.lastPathComponent, at: 0)
        existing.deleteLastPathComponent()
      }
      var out = existing.resolvingSymlinksInPath()
      for component in rest { out.appendPathComponent(component) }
      return out
    }

    /// A canonical 44-byte WAV header for IEEE float (format 3), 32 bits.
    private static func header(rate: Int, channels: Int, dataBytes: Int) -> Data {
      var d = Data()
      func u32(_ v: Int) {
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).littleEndian) { d.append(contentsOf: $0) }
      }
      func u16(_ v: Int) {
        withUnsafeBytes(of: UInt16(truncatingIfNeeded: v).littleEndian) { d.append(contentsOf: $0) }
      }
      d.append(contentsOf: Array("RIFF".utf8))
      u32(36 + dataBytes)
      d.append(contentsOf: Array("WAVEfmt ".utf8))
      u32(16)
      u16(3)
      u16(channels)
      u32(rate)
      u32(rate * channels * 4)
      u16(channels * 4)
      u16(32)
      d.append(contentsOf: Array("data".utf8))
      u32(dataBytes)
      return d
    }
  }

  /// Watches the output unit's render cycles for a dropout (PcmCapture.dropouts):
  /// an audio overload, where the system's IO thread skips a render cycle
  /// (the simulator logs "IOWorkLoop: skipping cycle due to overload"). The
  /// output's sample time then moves on past the skipped cycle; so does the
  /// player node's timeline, so that stretch of the entry is never rendered
  /// and the tap's buffers hold silence in its place. Each render cycle's
  /// timestamp is compared with the end of the one before; a break is a
  /// dropout. An output stopped and started again (the engine reconnecting
  /// for another format, or stopping at an error) is not one: the unit's
  /// running state is watched, and the cycle after a start begins afresh.
  ///
  /// The render notify runs on the IO thread: it only writes into memory
  /// allocated here, never locks or allocates. It is read once the notify
  /// is removed ([stop]). That memory (about 2 KB a capture) is never
  /// freed: removing a notify does not wait for a cycle the IO thread is
  /// rendering (the capture stops while the engine runs), and a notify that
  /// finished in freed memory would corrupt the heap. Debug builds only.
  final class OutputBreaks: @unchecked Sendable {
    struct Break {
      /// Host time of the cycle before the break, and of the one after it.
      var before: UInt64 = 0
      var after: UInt64 = 0
      /// Output frames skipped.
      var frames: Double = 0
    }

    struct State {
      var seen = false
      var lastSample: Double = 0
      var lastFrames: UInt32 = 0
      var lastHost: UInt64 = 0
      var count = 0
      var breaks: UnsafeMutablePointer<Break>
      /// CAPDIAG (temporary): cycles seen, and the first cycle's sample time.
      var cycles = 0
      var firstSample: Double = 0
    }

    /// Breaks kept (more are counted).
    static let capacity = 64
    private let unit: AudioUnit
    private let state: UnsafeMutablePointer<State>
    private let breaks: UnsafeMutablePointer<Break>

    init?(unit: AudioUnit?) {
      guard let unit else { return nil }
      self.unit = unit
      breaks = .allocate(capacity: Self.capacity)
      breaks.initialize(repeating: Break(), count: Self.capacity)
      state = .allocate(capacity: 1)
      state.initialize(to: State(breaks: breaks))
      AudioUnitAddPropertyListener(
        unit, kAudioOutputUnitProperty_IsRunning, outputRunningChanged, UnsafeMutableRawPointer(state))
      AudioUnitAddRenderNotify(unit, outputRendered, UnsafeMutableRawPointer(state))
    }

    /// Stops watching; the breaks seen (at most [capacity]) and how many
    /// there were in all.
    func stop() -> (breaks: [Break], count: Int) {
      AudioUnitRemoveRenderNotify(unit, outputRendered, UnsafeMutableRawPointer(state))
      AudioUnitRemovePropertyListenerWithUserData(
        unit, kAudioOutputUnitProperty_IsRunning, outputRunningChanged, UnsafeMutableRawPointer(state))
      let count = state.pointee.count
      return ((0..<min(count, Self.capacity)).map { breaks[$0] }, count)
    }

    /// CAPDIAG (temporary).
    var diag: String {
      let s = state.pointee
      return "\(s.cycles) cycles from \(Int(s.firstSample)) to \(Int(s.lastSample)), last \(s.lastFrames) frames"
    }
  }

  /// The output unit rendered a cycle (IO thread): see [OutputBreaks].
  private let outputRendered: AURenderCallback = { refCon, flags, timeStamp, _, frames, _ in
    guard flags.pointee.contains(.unitRenderAction_PostRender) else { return noErr }
    let s = refCon.assumingMemoryBound(to: OutputBreaks.State.self)
    let t = timeStamp.pointee
    guard t.mFlags.contains(.sampleTimeValid) else { return noErr }
    if s.pointee.seen {
      let expected = s.pointee.lastSample + Double(s.pointee.lastFrames)
      if t.mSampleTime != expected {
        if s.pointee.count < OutputBreaks.capacity {
          s.pointee.breaks[s.pointee.count] = OutputBreaks.Break(
            before: s.pointee.lastHost, after: t.mHostTime, frames: t.mSampleTime - expected)
        }
        s.pointee.count += 1
      }
    } else if s.pointee.cycles == 0 {
      s.pointee.firstSample = t.mSampleTime
    }
    s.pointee.seen = true
    s.pointee.cycles += 1
    s.pointee.lastSample = t.mSampleTime
    s.pointee.lastFrames = frames
    s.pointee.lastHost = t.mHostTime
    return noErr
  }

  /// The output unit started or stopped: the next cycle begins afresh (the
  /// unit renders no cycle while stopped, so this does not race the notify).
  private let outputRunningChanged: AudioUnitPropertyListenerProc = { refCon, _, _, _, _ in
    refCon.assumingMemoryBound(to: OutputBreaks.State.self).pointee.seen = false
  }

  extension AudioEngine {
    /// Starts a capture to [path], replacing one already running. The
    /// segments already scheduled after the current one are registered so
    /// a join that comes up is marked.
    func startPcmCapture(path: String, maxDurationMs: Int64) throws {
      _ = stopPcmCapture()
      let recorder = try PcmRecorder(
        path: path, maxDurationMs: maxDurationMs, node: playerNode, currentId: currentItem?.id)
      for segment in pendingSegments { recorder.scheduled(id: segment.id, timelineStart: segment.start) }
      self.recorder = recorder
    }

    /// Ends the capture; nil if none was running.
    func stopPcmCapture() -> PcmCapture? {
      guard let recorder else { return nil }
      self.recorder = nil
      let capture = recorder.finish(drain: engineRunning)
      stopEngineIfEnded()
      return capture
    }
  }

#endif

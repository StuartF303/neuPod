// SPDX-License-Identifier: MPL-2.0

import AVFoundation
import QuartzCore

/// The iOS player (decision 0001): one AVAudioEngine with one AVAudioPlayerNode.
///
/// The current track and the next are scheduled back to back on the node by
/// their track sources (TrackSource.swift), so the join between them is
/// sample-accurate when they share a processing format (sample rate and
/// channel count). When the next track's format differs, it is not
/// pre-scheduled: the engine is reconnected at the join, which can leave a
/// short gap (decision 0001, mixed sample rates; measured in phase 4).
///
/// Ogg Opus and Vorbis are not opened yet: they need the bundled Xiph
/// decoders (owner decision 5, phase 4), a [TrackSource] of their own. Today
/// such a file fails to open and is reported as unplayable.
///
/// The phase 4 contract (decision 0014): repeat, gapless and the next
/// round are stored and reported but not yet acted on, the route is
/// reported as unknown, and the start count moves on every track start.
/// What the engine package fills in is listed in the package README.
///
/// All state is main-actor isolated; the node's completion callbacks hop back
/// to the main actor and are matched by `generation` so callbacks from
/// segments flushed by `stop()` are ignored.
@MainActor
final class AudioEngine {
  /// Called after every change of state, on the main actor.
  var onChange: (() -> Void)?

  private(set) var items: [EngineItem] = []
  private(set) var status: EngineStatus = .idle
  private(set) var playWhenReady = false
  private(set) var errorMessage: String?
  private(set) var currentSource: TrackSource?

  /// Repeat (EngineRepeatMode). Stored and reported; not yet applied.
  private(set) var repeatMode: EngineRepeatMode = .off

  /// Gapless on or off. Stored; not yet applied (the next track is always
  /// pre-scheduled when it can be).
  private(set) var gapless = true

  /// The entry ids of the next repeat-all round; nil for the same order.
  /// Dropped by every queue change. Not yet applied (no wrap yet).
  private(set) var nextRound: [String]?

  /// Repeat-all wraps of the current queue (EngineEvent.round).
  private(set) var round = 0

  /// Track starts (EngineEvent.startCount): counted by every command or
  /// advance that starts an entry, never by `load` itself, which also
  /// serves seeks and reschedules.
  private(set) var startCount = 0

  /// The id of the setQueue call that made the queue; null after clear().
  private(set) var queueId: String?

  /// The id of the current queue entry (ids are unique within a queue).
  private var currentId: String?

  private let engine = AVAudioEngine()
  private let node = AVAudioPlayerNode()
  private var connectedFormat: AVAudioFormat?

  /// A scheduled stretch of one file, in the node's timeline.
  private struct Segment {
    let id: String
    let source: TrackSource
    let startFrame: AVAudioFramePosition
    let frameCount: AVAudioFrameCount
    let timelineStart: AVAudioFramePosition
  }

  /// The current segment first, then the pre-scheduled next one, if any.
  private var scheduled: [Segment] = []
  private var timelineEnd: AVAudioFramePosition = 0
  private var generation = 0
  /// Position reported while the node is not rendering (paused, loading).
  private var heldPositionMs: Int64 = 0

  /// Where playback was (ms) when rendering last started, and when
  /// (CACurrentMediaTime). Once the system stops the engine (a route or
  /// format change) the node has no render time, so the position is
  /// extrapolated from here instead of falling back to [heldPositionMs].
  private var anchorMs: Int64 = 0
  private var anchorTime: CFTimeInterval?

  /// The node's schedule no longer matches the engine (it was stopped by
  /// the system or an interruption): play must reload from
  /// [heldPositionMs] rather than just resume the node.
  private var needsReload = false

  /// The outputs in use when rendering started or the route last changed.
  private var lastOutputs: Set<AVAudioSession.Port> = []

  private var observers: [NSObjectProtocol] = []

  /// Outputs whose disappearance means "unplugged": pause, never carry on
  /// out of the speaker.
  private static let personalOutputs: Set<AVAudioSession.Port> = [
    .headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .usbAudio, .airPlay, .carAudio,
  ]

  init() {
    engine.attach(node)
    let center = NotificationCenter.default
    observers.append(
      center.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.engineConfigurationChanged() }
      })
    let session = AVAudioSession.sharedInstance()
    observers.append(
      center.addObserver(
        forName: AVAudioSession.interruptionNotification, object: session, queue: .main
      ) { [weak self] note in
        let began =
          (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
          .flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began
        MainActor.assumeIsolated { if began { self?.interrupted() } }
      })
    observers.append(
      center.addObserver(
        forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
      ) { [weak self] note in
        let reason =
          (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
          .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        let previous =
          (note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
          as? AVAudioSessionRouteDescription)
          .map { Set($0.outputs.map(\.portType)) } ?? []
        MainActor.assumeIsolated { self?.routeChanged(reason: reason, previous: previous) }
      })
  }

  /// Stops playback and lets go of every system hook (plugin detach).
  func shutdown() {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    onChange = nil
    flush()
    engine.stop()
    deactivateSession()
    playWhenReady = false
    needsReload = false
    anchorTime = nil
    status = .idle
  }

  // MARK: - Queries

  var index: Int? { currentId.flatMap { id in items.firstIndex { $0.id == id } } }

  var currentItem: EngineItem? { index.map { items[$0] } }

  var durationMs: Int64? {
    if let source = currentSource {
      return Int64(Double(source.length) * 1000 / source.processingFormat.sampleRate)
    }
    return currentItem?.durationMs
  }

  var isPlaying: Bool { playWhenReady && status == .ready }

  /// Sound is coming out now (not only asked for).
  var isSounding: Bool { isPlaying && !needsReload && engine.isRunning && node.isPlaying }

  var positionMs: Int64 {
    guard isPlaying else { return heldPositionMs }
    if engine.isRunning, node.isPlaying, let segment = scheduled.first,
      let renderTime = node.lastRenderTime,
      let playerTime = node.playerTime(forNodeTime: renderTime)
    {
      let played = min(
        max(playerTime.sampleTime - segment.timelineStart, 0),
        AVAudioFramePosition(segment.frameCount))
      let frame = segment.startFrame + played
      return Int64(Double(frame) * 1000 / segment.source.processingFormat.sampleRate)
    }
    if let anchorTime {
      let ms = anchorMs + Int64((CACurrentMediaTime() - anchorTime) * 1000)
      return min(ms, durationMs ?? ms)
    }
    return heldPositionMs
  }

  var format: EngineFormat? { currentSource?.format }

  // MARK: - Queue

  func setQueue(_ newItems: [EngineItem], queueId: String, startIndex: Int, startPositionMs: Int64) {
    items = newItems
    guard !items.isEmpty else {
      clear()
      self.queueId = queueId
      notify()
      return
    }
    self.queueId = queueId
    round = 0
    nextRound = nil
    startCount += 1
    load(min(max(startIndex, 0), items.count - 1), positionMs: startPositionMs)
  }

  func insert(_ newItems: [EngineItem], at index: Int) {
    items.insert(contentsOf: newItems, at: min(max(index, 0), items.count))
    nextRound = nil
    if currentId == nil, !items.isEmpty {
      startCount += 1
      load(0, positionMs: 0)
    } else {
      queueChanged()
    }
  }

  func remove(at index: Int) {
    guard items.indices.contains(index) else { return }
    let removingCurrent = items[index].id == currentId
    let oldIndex = self.index
    items.remove(at: index)
    nextRound = nil
    if removingCurrent, let oldIndex {
      if oldIndex < items.count {
        startCount += 1
        load(oldIndex, positionMs: 0)
      } else if let last = items.last {
        // The current track was the last: end on the new last track.
        currentId = last.id
        currentSource = nil
        clearPlayback(status: .ended)
      } else {
        clearPlayback(status: .idle)
      }
    } else {
      queueChanged()
    }
  }

  func move(from: Int, to: Int) {
    guard items.indices.contains(from), items.indices.contains(to) else { return }
    items.insert(items.remove(at: from), at: to)
    nextRound = nil
    queueChanged()
  }

  func clear() {
    items = []
    queueId = nil
    round = 0
    nextRound = nil
    clearPlayback(status: .idle)
  }

  // MARK: - Modes (phase 4 contract: stored, not yet applied)

  func setRepeatMode(_ mode: EngineRepeatMode) {
    guard mode != repeatMode else { return }
    repeatMode = mode
    notify()
  }

  func setGapless(_ on: Bool) { gapless = on }

  /// `PLAY_QUEUE_RESTART_S` (app/include/play_queue.h).
  static let restartAfterWholeSeconds: Int64 = 3

  enum RoundError: Error { case notThisQueue, stale }

  /// Keeps the next round's order: exactly the queue's entry ids, each once,
  /// for the wrap out of round [afterRound] only.
  func setNextRound(afterRound: Int, _ ids: [String]?) throws {
    guard afterRound == round else { throw RoundError.stale }
    guard let ids else {
      nextRound = nil
      return
    }
    guard ids.count == items.count, Set(ids) == Set(items.map(\.id)),
      Set(ids).count == ids.count
    else { throw RoundError.notThisQueue }
    nextRound = ids
  }

  // MARK: - Transport

  func play() {
    guard let index else { return }
    playWhenReady = true
    switch status {
    case .ended, .idle:
      // After the end, play starts the last track again; after an error it retries.
      startCount += 1
      load(index, positionMs: status == .ended ? 0 : heldPositionMs)
    case .ready where needsReload:
      // The engine was stopped under the node: reschedule from where it was.
      load(index, positionMs: heldPositionMs)
    case .ready:
      startRendering()
      notify()
    case .loading:
      notify()
    }
  }

  func pause() {
    guard playWhenReady else { return }
    heldPositionMs = positionMs
    playWhenReady = false
    anchorTime = nil
    node.pause()
    engine.pause()
    notify()
  }

  func seek(toMs positionMs: Int64) {
    guard let index else { return }
    load(index, positionMs: positionMs)
  }

  func skip(to index: Int) {
    guard items.indices.contains(index) else { return }
    startCount += 1
    load(index, positionMs: 0)
  }

  func skipToNext() {
    guard let index, index + 1 < items.count else { return }
    startCount += 1
    load(index + 1, positionMs: 0)
  }

  /// The skip-back rule, the firmware's `pq_prev`: whole seconds played
  /// count, so from 4.0 s (floor(position s) > 3) restart the track,
  /// otherwise go to the previous one. The first track restarts, and never
  /// wraps to the last, even under repeat all.
  func skipToPrevious() {
    guard let index else { return }
    // A restart is a new start too (the firmware's begin_track "restart").
    startCount += 1
    if positionMs / 1000 > Self.restartAfterWholeSeconds || index == 0 {
      load(index, positionMs: 0)
    } else {
      load(index - 1, positionMs: 0)
    }
  }

  // MARK: - Scheduling

  /// Opens items[index], schedules it from positionMs and pre-schedules the
  /// next item, then renders if the user asked to play.
  private func load(_ index: Int, positionMs: Int64) {
    flush()
    let item = items[index]
    currentId = item.id
    errorMessage = nil
    needsReload = false
    anchorTime = nil
    heldPositionMs = max(positionMs, 0)
    let source: TrackSource
    do {
      source = try open(item)
    } catch {
      currentSource = nil
      status = .idle
      errorMessage = error.localizedDescription
      notify()
      return
    }
    currentSource = source
    connect(source.processingFormat)
    let rate = source.processingFormat.sampleRate
    let start = min(AVAudioFramePosition(Double(heldPositionMs) * rate / 1000), source.length)
    heldPositionMs = Int64(Double(start) * 1000 / rate)
    schedule(id: item.id, source: source, from: start)
    scheduleNext()
    status = .ready
    if playWhenReady { startRendering() }
    notify()
  }

  private func open(_ item: EngineItem) throws -> TrackSource {
    guard let url = URL(string: item.uri), url.isFileURL else {
      throw NSError(
        domain: "neupod_audio", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Not a local file URL: \(item.uri)"])
    }
    // An iCloud file evicted since it was queued is never opened: opening it
    // would make iOS fetch it without a tap (owner decision 7). It fails as
    // unplayable, and the queue moves on.
    guard LocalFile.isOnDevice(url) else { throw LocalFile.notDownloadedError(url) }
    // The root is kept accessible by neupod_storage (decision 0004); the audio
    // engine never starts or stops security-scoped access itself.
    return try TrackSources.open(url)
  }

  private func schedule(id: String, source: TrackSource, from start: AVAudioFramePosition) {
    let count = AVAudioFrameCount(clamping: max(source.length - start, 0))
    let segment = Segment(
      id: id, source: source, startFrame: start, frameCount: count, timelineStart: timelineEnd)
    timelineEnd += AVAudioFramePosition(count)
    scheduled.append(segment)
    let generation = self.generation
    if count == 0 {
      // Seeked to the very end: finish at once, on the next turn of the run loop.
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated { self?.segmentFinished(generation: generation, id: id) }
      }
      return
    }
    source.schedule(on: node, from: start, frameCount: count) { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self?.segmentFinished(generation: generation, id: id) }
      }
    }
  }

  /// Pre-schedules the item after the current one when it can join gaplessly.
  private func scheduleNext() {
    guard scheduled.count == 1, let index, index + 1 < items.count,
      let connectedFormat
    else { return }
    let next = items[index + 1]
    guard let source = try? open(next) else { return }  // reported when it becomes current
    guard sameStream(source.processingFormat, connectedFormat) else { return }
    schedule(id: next.id, source: source, from: 0)
  }

  private func segmentFinished(generation: Int, id: String) {
    guard generation == self.generation, !needsReload, scheduled.first?.id == id else { return }
    scheduled.removeFirst()
    if let next = scheduled.first, items.contains(where: { $0.id == next.id }) {
      // The pre-scheduled next track is already playing: a gapless join.
      currentId = next.id
      currentSource = next.source
      startCount += 1
      heldPositionMs = 0
      setAnchor(0)
      scheduleNext()
      notify()
    } else if let index, index + 1 < items.count {
      // Not pre-scheduled (a different format, or the queue changed): load it.
      startCount += 1
      load(index + 1, positionMs: 0)
    } else {
      heldPositionMs = durationMs ?? heldPositionMs
      anchorTime = nil
      status = .ended
      node.stop()
      engine.stop()
      deactivateSession()
      notify()
    }
  }

  /// Keeps the pre-scheduled next segment in step with an edited queue. A
  /// scheduled segment cannot be withdrawn on its own, so if the wrong one is
  /// queued, the current track is rescheduled from where it is.
  private func queueChanged() {
    guard let index else {
      notify()
      return
    }
    let wanted = index + 1 < items.count ? items[index + 1].id : nil
    let queued = scheduled.count > 1 ? scheduled[1].id : nil
    if queued != nil && queued != wanted {
      load(index, positionMs: positionMs)
    } else {
      if queued == nil { scheduleNext() }
      notify()
    }
  }

  private func flush() {
    generation += 1
    node.stop()
    scheduled = []
    timelineEnd = 0
  }

  private func clearPlayback(status: EngineStatus) {
    flush()
    engine.stop()
    deactivateSession()
    anchorTime = nil
    needsReload = false
    currentId = status == .idle ? nil : currentId
    currentSource = status == .idle ? nil : currentSource
    heldPositionMs = status == .idle ? 0 : (durationMs ?? 0)
    errorMessage = nil
    self.status = status
    if status == .idle { playWhenReady = false }
    notify()
  }

  private func connect(_ format: AVAudioFormat) {
    if let connectedFormat, sameStream(connectedFormat, format) { return }
    engine.stop()
    engine.disconnectNodeOutput(node)
    engine.connect(node, to: engine.mainMixerNode, format: format)
    connectedFormat = format
    // A hint only (QA1631): ask the hardware for the file's rate so the
    // system need not resample. What was achieved is reported in phase 4.
    try? AVAudioSession.sharedInstance().setPreferredSampleRate(format.sampleRate)
  }

  private func sameStream(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
    a.sampleRate == b.sampleRate && a.channelCount == b.channelCount
      && a.commonFormat == b.commonFormat && a.isInterleaved == b.isInterleaved
  }

  private func startRendering() {
    do {
      try activateSession()
      if !engine.isRunning {
        engine.prepare()
        try engine.start()
      }
      node.play()
      setAnchor(heldPositionMs)
      lastOutputs = Set(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
    } catch {
      playWhenReady = false
      errorMessage = "Audio output unavailable: \(error.localizedDescription)"
    }
  }

  private var sessionConfigured = false

  private func activateSession() throws {
    let session = AVAudioSession.sharedInstance()
    if !sessionConfigured {
      // Long-form audio: background playback, AirPlay 2 routing (decision 0002).
      try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
      sessionConfigured = true
    }
    try session.setActive(true)
  }

  /// Lets other apps' audio resume once the queue is cleared or has ended.
  private func deactivateSession() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func setAnchor(_ ms: Int64) {
    anchorMs = ms
    anchorTime = CACurrentMediaTime()
  }

  // MARK: - System events

  /// The engine stops itself when the route or the hardware format changes;
  /// reschedule from where it was (decision 0001, risks).
  ///
  /// Unplugging headphones posts both a route change and a configuration
  /// change, in either order. So: if a personal output (headphones,
  /// Bluetooth, USB, AirPlay, car) in use has gone and none has taken over,
  /// pause; otherwise restart one run-loop turn later, unless the route
  /// change paused meanwhile. Both handlers use the same test
  /// ([unplugged(lost:now:)]), so the order does not change the outcome as
  /// long as `currentRoute` already shows the new route when the first one
  /// runs.
  private func engineConfigurationChanged() {
    guard status == .ready, index != nil else { return }
    heldPositionMs = positionMs
    anchorTime = nil
    connectedFormat = nil
    invalidateSchedule()
    let now = Set(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
    let lost = lastOutputs.subtracting(now)
    lastOutputs = now
    if playWhenReady, Self.unplugged(lost: lost, now: now) {
      playWhenReady = false
      notify()
      return
    }
    notify()
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.needsReload, self.playWhenReady, self.status == .ready,
          let index = self.index
        else { return }
        self.load(index, positionMs: self.heldPositionMs)
      }
    }
  }

  /// Headphones unplugged (a personal output went away): pause, as Android
  /// does on becoming noisy. Other route changes need nothing here; the
  /// engine's configuration change handles a restart.
  private func routeChanged(reason: AVAudioSession.RouteChangeReason?, previous: Set<AVAudioSession.Port>) {
    let now = Set(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
    defer { lastOutputs = now }
    guard reason == .oldDeviceUnavailable, playWhenReady,
      Self.unplugged(lost: previous.subtracting(now), now: now)
    else { return }
    heldPositionMs = positionMs
    anchorTime = nil
    playWhenReady = false
    invalidateSchedule()
    node.pause()
    if engine.isRunning { engine.pause() }
    notify()
  }

  /// A call or another app's audio. The system has stopped the engine, so
  /// the next play reloads from here. Resuming on its own when the
  /// interruption ends is phase 4.
  private func interrupted() {
    // Even when paused: the system stops the engine either way.
    heldPositionMs = positionMs
    anchorTime = nil
    playWhenReady = false
    invalidateSchedule()
    node.pause()
    notify()
  }

  /// A personal output went away and no personal output took over: the
  /// sound would otherwise move to the phone's speaker.
  private static func unplugged(lost: Set<AVAudioSession.Port>, now: Set<AVAudioSession.Port>)
    -> Bool
  {
    !lost.isDisjoint(with: personalOutputs) && now.isDisjoint(with: personalOutputs)
  }

  /// The node's schedule is no longer trusted (the system stopped the
  /// engine): the next play reloads, and completion callbacks the stop fires
  /// for the old segments are ignored, so they cannot advance or end the
  /// queue.
  private func invalidateSchedule() {
    needsReload = true
    generation += 1
  }

  private func notify() { onChange?() }
}

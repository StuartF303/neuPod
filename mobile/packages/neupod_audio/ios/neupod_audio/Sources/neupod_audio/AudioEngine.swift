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
/// Ogg Opus and Vorbis play through the bundled Xiph decoders, a
/// [TrackSource] of their own (OggTrackSource.swift; owner decision 5,
/// decision 0015); everything else through AVAudioFile.
///
/// The phase 4 contract (decision 0014, the package README): repeat one
/// and repeat all (with the next round handed over by Dart) are applied
/// here, gaplessly where the formats allow; gapless off moves on with an
/// ordinary stop and start; Next on the last entry with repeat off or one
/// stops (idle, the queue kept, [stopReason] `nextAtEnd`; iOS has no plain
/// Stop command); an entry the queue reached by itself that cannot
/// be opened is skipped with the firmware's rule (`service()` in
/// app/runtime/player.c); the output route and the achieved rate are
/// reported (RouteMonitor.swift); debug builds can capture the node's PCM
/// (PcmCapture.swift).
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

  /// Set by the command that stopped the engine with the queue kept
  /// ([stopAtEnd]: Next on the last entry), dropped by anything that loads
  /// or clears. Reported only while idle ([stopReason]). iOS registers no
  /// stop command, so it is never `.stop` here.
  private var stoppedBy: EngineStopReason? {
    didSet { endedQueueId = stoppedBy == .nextAtEnd ? queueId : nil }
  }

  /// EngineQueue.endedQueueId: the queue Next on its last entry ended, until
  /// anything loads or clears. Kept in UserDefaults, so a launch after the
  /// process died in between still learns that the saved record's queue was
  /// ended.
  private(set) var endedQueueId: String? = UserDefaults.standard.string(
    forKey: AudioEngine.endedQueueIdKey)
  {
    didSet {
      guard endedQueueId != oldValue else { return }
      if let id = endedQueueId {
        UserDefaults.standard.set(id, forKey: Self.endedQueueIdKey)
      } else {
        UserDefaults.standard.removeObject(forKey: Self.endedQueueIdKey)
      }
    }
  }

  private static let endedQueueIdKey = "net.stuartfraser.neupod.neupod_audio.endedQueueId"

  /// EngineEvent.stopReason: why a command stopped the engine, while it is
  /// idle with a queue and no error; nil otherwise.
  var stopReason: EngineStopReason? {
    status == .idle && index != nil && errorMessage == nil ? stoppedBy : nil
  }

  /// Repeat (EngineRepeatMode), the firmware's rules: repeat one restarts
  /// only an entry that ended by itself; repeat all wraps at the end.
  private(set) var repeatMode: EngineRepeatMode = .off

  /// Gapless on: what follows by itself is pre-scheduled on the node so
  /// the join is sample-accurate. Off: it is loaded when the current entry
  /// has finished (an ordinary stop and start).
  private(set) var gapless = true

  /// The entry ids of the next repeat-all round; nil for the same order.
  /// Dropped by every queue change, used up by the wrap.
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

  /// How the current entry was reached: by itself (the end of a track, a
  /// gapless or loaded advance, a wrap, a skip) rather than by a command
  /// (setQueue, skipTo, Next, Previous, play, an edit). The firmware's
  /// `g_auto`: only such an entry is skipped when it cannot be opened.
  private var automatic = false

  /// Unplayable entries skipped in a row (the firmware's `g_skips`): reset
  /// when an entry opens, and by every command.
  private var skips = 0

  /// The current entry could not be opened, and nothing has opened since
  /// (the firmware's PLAYER_ERROR state for it).
  private var openFailed = false

  /// The audio session is active (the achieved rate is reported only then).
  private(set) var sessionActive = false

  #if DEBUG
    /// The PCM capture running, if any (PcmCapture.swift).
    var recorder: PcmRecorder?

    /// How many starts of the output are made to fail (debugEngine
    /// `failNextStart`).
    private var failNextStarts = 0

    /// The node's sample time as [playback(of:)] reads it, pinned until the
    /// next flush (debugEngine `freezeNode`).
    private var pinnedSample: AVAudioFramePosition?

    /// debugEngine `delayPrepare:<ms>`, until clear(): every join takes the
    /// off-main path (short entries too), and the prepare queue sleeps this
    /// long before handing the source back.
    private var prepareDelayMs: Int?

    /// debugEngine `prepareStats`.
    private var prepareStats = PrepareStats()

    /// When each off-main prepare in flight started (CACurrentMediaTime),
    /// by the serial of the segment it follows, for `lastMs`.
    private var prepareStartedAt: [Int: CFTimeInterval] = [:]

    struct PrepareStats {
      var started = 0
      var scheduled = 0
      var dropped = 0
      /// Why each was dropped: `stale` (a flush), `changed` (the queue or
      /// mode wants something else, or it was already scheduled), `late`.
      var reasons: [String] = []
      /// Milliseconds from the last prepare's start to its return.
      var lastMs: Int?
    }
  #endif

  /// Rebuilt when the media services are reset (every AVAudioEngine object
  /// is invalid then), otherwise for the life of the engine.
  private var engine = AVAudioEngine()
  private var node = AVAudioPlayerNode()
  private var configurationObserver: NSObjectProtocol?
  private var connectedFormat: AVAudioFormat?

  /// How a scheduled segment came to be.
  private enum Kind: Equatable {
    /// The current entry (loaded, or reached by a join).
    case current
    /// The next entry of the queue.
    case advance
    /// The same entry again, from its top (repeat one).
    case restart
    /// The first entry of the next repeat-all round.
    case wrap
  }

  /// A scheduled stretch of one file, in the node's timeline.
  private struct Segment {
    let serial: Int
    let id: String
    let kind: Kind
    let source: TrackSource
    let startFrame: AVAudioFramePosition
    let frameCount: AVAudioFrameCount
    let timelineStart: AVAudioFramePosition
  }

  /// Where the queue goes from the current entry.
  private enum Follow {
    /// The same entry from its top (repeat one, pq_auto_next).
    case restart
    /// The entry at this index.
    case next(Int)
    /// A repeat-all wrap, opening with this entry id.
    case wrap(String)
  }

  /// The current segment first, then the pre-scheduled next one, if any.
  private var scheduled: [Segment] = []
  private var timelineEnd: AVAudioFramePosition = 0
  private var generation = 0 {
    didSet { liveGeneration.value = generation }
  }
  /// [generation], readable on the prepare queue, so that work for a
  /// schedule that has gone stops early ([scheduleNext] `offMain`).
  private let liveGeneration = SharedInt()
  private var serials = 0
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
    observeConfiguration()
    let center = NotificationCenter.default
    let session = AVAudioSession.sharedInstance()
    observers.append(
      center.addObserver(
        forName: AVAudioSession.mediaServicesWereResetNotification, object: session,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.mediaServicesReset() }
      })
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

  /// Watches the current engine's configuration changes (the observer
  /// names the engine object, so a rebuilt engine needs a new one).
  private func observeConfiguration() {
    if let configurationObserver {
      NotificationCenter.default.removeObserver(configurationObserver)
    }
    configurationObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.engineConfigurationChanged() }
    }
  }

  /// Stops playback and lets go of every system hook (plugin detach).
  func shutdown() {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    if let configurationObserver {
      NotificationCenter.default.removeObserver(configurationObserver)
    }
    configurationObserver = nil
    onChange = nil
    #if DEBUG
      _ = stopPcmCapture()
    #endif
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

  /// Where the sound goes, and the rate the session achieved while active.
  var output: EngineOutput { RouteMonitor.output(sessionActive: sessionActive) }

  #if DEBUG
    /// For the PCM capture (PcmCapture.swift): the node it taps, and the
    /// segments scheduled after the current one.
    var playerNode: AVAudioPlayerNode { node }

    var pendingSegments: [(id: String, start: AVAudioFramePosition)] {
      scheduled.dropFirst().map { ($0.id, $0.timelineStart) }
    }

    var engineRunning: Bool { engine.isRunning }

    /// After a capture: stops the engine an end left running for it.
    func stopEngineIfEnded() {
      guard status == .ended, engine.isRunning else { return }
      engine.stop()
      deactivateSession()
    }

    /// Test hooks (debug builds; AudioHostApi.debugEngine). Returns a line
    /// describing what was done.
    ///
    /// - `configurationChange`: what the system does on a route or
    ///   hardware-format change, in the order that races: the engine is
    ///   stopped under the node, the node's completions are posted to the
    ///   main queue, and the configuration change follows 100 ms later.
    /// - `stopOnly`: the engine stopped with no notification at all; the
    ///   fallback reload must resume playback.
    /// - `earlyCompletion`: delivers the current segment's completion while
    ///   the node is still playing it (as `.dataPlayedBack` can come before
    ///   the node's sample time catches up, with a large IO buffer); the
    ///   engine must look again later, not end or advance.
    /// - `mediaServicesReset`: posts the media services reset notification
    ///   (it cannot invalidate the objects as a real reset does).
    /// - `freezeNode`: the engine's reading of the node's time is pinned
    ///   (a fake of a node whose time stops while the engine runs and the
    ///   node says it plays; AVAudioEngine has no public way to make one),
    ///   then its completion comes early; the engine must take the standing
    ///   time for a stop.
    /// - `failNextStart`: the next start of the output throws.
    /// - `ioBuffer:<seconds>`: asks the session for that IO buffer duration
    ///   (iOS uses about 93 ms when locked in the background) and reports
    ///   what it gave and what was preferred before.
    /// - `delayPrepare:<ms>`: until clear(), every gapless join prepares
    ///   its follower off the main thread (short entries too) and the
    ///   prepare queue sleeps that long before handing the source back, so a
    ///   test can act while the result is in flight.
    /// - `prepareStats`: `offMain <n> scheduled <n> dropped <n> reasons
    ///   [..] lastMs <n>` since the last call: off-main prepares started,
    ///   scheduled on the node, and dropped (each drop's reason: stale,
    ///   changed or late), and how long the last one took to come back;
    ///   then zeroes them.
    /// - `liveOggFeeds`: how many Ogg feeds (OggTrackSource.swift) exist.
    /// - `interruptBegan`, `interruptEnded:<resume|noresume>`: post the
    ///   session's interruption notification as the system does for a call
    ///   or another app's audio (ended with or without `.shouldResume`).
    ///   The system's own stop of the engine is not faked: what is tested is
    ///   the engine's handling of the notification.
    /// - `routeLost`: headphones unplugged, through the route-change
    ///   handler (`.oldDeviceUnavailable`, the previous route holding
    ///   headphones). AVAudioSessionRouteDescription has no public way to
    ///   build one, so the handler is called with what the notification's
    ///   observer would read from it; the current route is the real one.
    func debugEngine(_ action: String) throws -> String {
      switch action {
      case let a where a.hasPrefix("delayPrepare:"):
        guard let ms = Int(a.dropFirst("delayPrepare:".count)), ms >= 0 else { break }
        prepareDelayMs = ms
        return "off-main prepare forced, handed back after \(ms) ms"
      case "prepareStats":
        defer { prepareStats = PrepareStats() }
        let s = prepareStats
        return "offMain \(s.started) scheduled \(s.scheduled) dropped \(s.dropped) "
          + "reasons [\(s.reasons.joined(separator: ","))] lastMs \(s.lastMs.map(String.init) ?? "-")"
      case "liveOggFeeds":
        return "\(OggTrackSource.liveFeeds)"
      case "configurationChange":
        engine.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [engine] in
          NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        }
        return "engine stopped; configuration change in 100 ms"
      case "stopOnly":
        engine.stop()
        return "engine stopped; no notification"
      case "earlyCompletion":
        // The current segment's completion, delivered while the node is
        // still playing it: what `.dataPlayedBack` arriving before the
        // node's sample time catches up looks like to the engine.
        guard let current = scheduled.first else { break }
        segmentFinished(generation: generation, serial: current.serial, rendered: true)
        return "completion of segment \(current.serial) delivered early"
      case "freezeNode":
        // A node whose time stops while the engine runs and the node still
        // says it plays. AVAudioEngine has no public way to make one (a
        // disconnected or paused node reports not playing), so the engine's
        // reading of the node's time is pinned where it is now, until the
        // next reload; the node itself plays on. Then its completion comes
        // early, as in `earlyCompletion`. The engine must find the time
        // standing still and take it for a stop.
        guard let current = scheduled.first, let renderTime = node.lastRenderTime,
          let playerTime = node.playerTime(forNodeTime: renderTime)
        else { break }
        pinnedSample = playerTime.sampleTime
        let seen = playback(of: current)
        segmentFinished(generation: generation, serial: current.serial, rendered: true)
        return "node time pinned at \(playerTime.sampleTime) (engine running "
          + "\(engine.isRunning), node playing \(node.isPlaying)); the engine saw \(seen); "
          + "completion of segment \(current.serial) delivered"
      case "failNextStart":
        failNextStarts += 1
        return "the next start of the output fails"
      case "interruptBegan":
        NotificationCenter.default.post(
          name: AVAudioSession.interruptionNotification,
          object: AVAudioSession.sharedInstance(),
          userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
          ])
        return "interruption began posted"
      case "interruptEnded:resume", "interruptEnded:noresume":
        let resume = action == "interruptEnded:resume"
        let options: AVAudioSession.InterruptionOptions = resume ? .shouldResume : []
        NotificationCenter.default.post(
          name: AVAudioSession.interruptionNotification,
          object: AVAudioSession.sharedInstance(),
          userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: options.rawValue,
          ])
        return "interruption ended posted (\(resume ? "shouldResume" : "no options"))"
      case "routeLost":
        let now = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
        routeChanged(reason: .oldDeviceUnavailable, previous: [.headphones])
        return "headphones lost (route now [\(now.joined(separator: ","))]); "
          + "playWhenReady \(playWhenReady)"
      case "mediaServicesReset":
        NotificationCenter.default.post(
          name: AVAudioSession.mediaServicesWereResetNotification,
          object: AVAudioSession.sharedInstance())
        return "media services reset posted"
      case let a where a.hasPrefix("ioBuffer:"):
        guard let seconds = Double(a.dropFirst("ioBuffer:".count)) else { break }
        let session = AVAudioSession.sharedInstance()
        let was = session.preferredIOBufferDuration
        try session.setPreferredIOBufferDuration(seconds)
        return "ioBufferDuration \(session.ioBufferDuration) s (asked \(seconds)), "
          + "was preferring \(was) s, rate \(session.sampleRate)"
      default:
        break
      }
      throw NSError(
        domain: "neupod_audio", code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Unknown debug action: \(action)"])
    }
  #endif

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
    load(min(max(startIndex, 0), items.count - 1), positionMs: startPositionMs, automatic: false)
  }

  func insert(_ newItems: [EngineItem], at index: Int) {
    settle()
    items.insert(contentsOf: newItems, at: min(max(index, 0), items.count))
    nextRound = nil
    if currentId == nil, !items.isEmpty {
      startCount += 1
      load(0, positionMs: 0, automatic: false)
    } else {
      queueChanged()
    }
  }

  func remove(at index: Int) {
    settle()
    guard items.indices.contains(index) else { return }
    let removingCurrent = items[index].id == currentId
    let oldIndex = self.index
    items.remove(at: index)
    nextRound = nil
    if removingCurrent, let oldIndex {
      if oldIndex < items.count {
        startCount += 1
        load(oldIndex, positionMs: 0, automatic: false)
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
    settle()
    guard items.indices.contains(from), items.indices.contains(to) else { return }
    items.insert(items.remove(at: from), at: to)
    nextRound = nil
    queueChanged()
  }

  /// Removes entries [start] up to, not including, [end] at once (Clear
  /// Queue). The current entry, if outside the range, plays on; if inside,
  /// as [remove] of it: the entry that takes its place loads, or the queue
  /// ends on the new last one.
  func removeRange(_ start: Int, _ end: Int) {
    settle()
    guard start >= 0, start < end, end <= items.count else { return }
    let oldIndex = self.index
    items.removeSubrange(start..<end)
    nextRound = nil
    if let oldIndex, oldIndex >= start, oldIndex < end {
      if start < items.count {
        startCount += 1
        load(start, positionMs: 0, automatic: false)
      } else if let last = items.last {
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

  /// The guard of the queue edits (the contract's `expectedItemId`): true
  /// when [id] is null, or is the current entry in round [round], once a
  /// gapless join that has already happened is taken in.
  func isCurrent(_ id: String?, round expected: Int?) -> Bool {
    settle()
    guard let id else { return true }
    return currentId == id && (expected == nil || expected == round)
  }

  func clear() {
    items = []
    queueId = nil
    round = 0
    nextRound = nil
    #if DEBUG
      // A start armed to fail that one test never used must not fail the
      // next one. Here rather than in flush(): the fallback reload's own
      // flush comes just before the start the hook means to fail.
      failNextStarts = 0
      prepareDelayMs = nil
      prepareStartedAt = [:]
    #endif
    clearPlayback(status: .idle)
  }

  // MARK: - Modes

  /// Takes effect at once: what is pre-scheduled to follow is brought in
  /// step, and an entry that failed after the queue reached it by itself
  /// may now be skipped (repeat all), as the firmware's next poll would.
  func setRepeatMode(_ mode: EngineRepeatMode) {
    settle()
    guard mode != repeatMode else { return }
    repeatMode = mode
    queueChanged()
  }

  func setGapless(_ on: Bool) {
    settle()
    guard on != gapless else { return }
    gapless = on
    queueChanged()
  }

  /// `PLAY_QUEUE_RESTART_S` (app/include/play_queue.h).
  static let restartAfterWholeSeconds: Int64 = 3

  enum RoundError: Error { case notThisQueue, stale }

  /// Keeps the next round's order: exactly the queue's entry ids, each once,
  /// for the wrap out of round [afterRound] only.
  func setNextRound(afterRound: Int, _ ids: [String]?) throws {
    settle()
    guard afterRound == round else { throw RoundError.stale }
    guard let ids else {
      nextRound = nil
      queueChanged()
      return
    }
    guard ids.count == items.count, Set(ids) == Set(items.map(\.id)),
      Set(ids).count == ids.count
    else { throw RoundError.notThisQueue }
    nextRound = ids
    // On the last entry under repeat all, the wrap's opener may change.
    queueChanged()
  }

  // MARK: - Transport

  func play() {
    settle()
    guard let index else { return }
    playWhenReady = true
    switch status {
    case .ended, .idle:
      // After the end, play starts the last track again; after an error it
      // retries (a command: if it fails again, the error stays).
      startCount += 1
      load(index, positionMs: status == .ended ? 0 : heldPositionMs, automatic: false)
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
    settle()
    guard playWhenReady else { return }
    heldPositionMs = positionMs
    playWhenReady = false
    anchorTime = nil
    #if DEBUG
      recorder?.pausing(node: node)
    #endif
    node.pause()
    engine.pause()
    notify()
  }

  func seek(toMs positionMs: Int64) {
    settle()
    // A failed entry refuses the seek, as `player_seek` does.
    guard let index, !openFailed else { return }
    load(index, positionMs: positionMs)
  }

  func skip(to index: Int) {
    settle()
    guard items.indices.contains(index) else { return }
    startCount += 1
    load(index, positionMs: 0, automatic: false)
  }

  /// The firmware's `player_next` (pq_next): the next entry; on the last,
  /// under repeat all the wrap, otherwise stop ([stopAtEnd]: idle, the
  /// queue and the index kept, no error, the play intent dropped). The same
  /// from every state, idle or ended included.
  func skipToNext() {
    settle()
    guard let index else { return }
    guard let follow = nextMove(from: index) else {
      stopAtEnd()
      return
    }
    startCount += 1
    load(take(follow), positionMs: 0, automatic: false)
  }

  /// The skip-back rule, the firmware's `pq_prev`: whole seconds played
  /// count, so from 4.0 s (floor(position s) > 3) restart the track,
  /// otherwise go to the previous one. The first track restarts, and never
  /// wraps to the last, even under repeat all.
  func skipToPrevious() {
    settle()
    guard let index else { return }
    // A restart is a new start too (the firmware's begin_track "restart").
    startCount += 1
    if positionMs / 1000 > Self.restartAfterWholeSeconds || index == 0 {
      load(index, positionMs: 0, automatic: false)
    } else {
      load(index - 1, positionMs: 0, automatic: false)
    }
  }

  // MARK: - Queue moves (play_queue.c)

  /// Next's move from [index] (pq_next): the following entry, or under
  /// repeat all the wrap; nil at the end.
  private func nextMove(from index: Int) -> Follow? {
    if index + 1 < items.count { return .next(index + 1) }
    if repeatMode == .all, let first = nextRound?.first ?? items.first?.id {
      return .wrap(first)
    }
    return nil
  }

  /// What follows when the current entry ends by itself (pq_auto_next):
  /// repeat one restarts it, otherwise Next's move.
  private func autoMove() -> Follow? {
    guard let index else { return nil }
    if repeatMode == .one { return .restart }
    return nextMove(from: index)
  }

  /// The skip of an unplayable entry (`service()` in player.c): Next's
  /// move, never repeat one's; without repeat all only while a later entry
  /// follows, under repeat all at most the queue's length in a row.
  private func skipMove() -> Follow? {
    guard let index, !items.isEmpty else { return nil }
    if repeatMode == .all {
      return skips < items.count ? nextMove(from: index) : nil
    }
    return index + 1 < items.count ? .next(index + 1) : nil
  }

  private func entryId(_ follow: Follow) -> String? {
    switch follow {
    case .restart: return currentId
    case .next(let i): return items[i].id
    case .wrap(let id): return id
    }
  }

  private func kind(_ follow: Follow) -> Kind {
    switch follow {
    case .restart: return .restart
    case .next: return .advance
    case .wrap: return .wrap
    }
  }

  /// Makes the move and returns the index to start. A wrap reorders the
  /// queue to the next round (if one was given), uses it up and counts the
  /// round.
  private func take(_ follow: Follow) -> Int {
    switch follow {
    case .restart: return index ?? 0
    case .next(let i): return i
    case .wrap:
      if let order = nextRound {
        var byId: [String: EngineItem] = [:]
        for item in items { byId[item.id] = item }
        let reordered = order.compactMap { byId[$0] }
        if reordered.count == items.count { items = reordered }
      }
      nextRound = nil
      round += 1
      return 0
    }
  }

  /// Next on the last entry with repeat off (or one): the firmware's
  /// `go_idle`, except that the engine keeps the queue and the index and
  /// says why ([stopReason] `nextAtEnd`); the Dart side ends the queue.
  private func stopAtEnd() {
    stoppedBy = .nextAtEnd
    flush()
    engine.stop()
    deactivateSession()
    anchorTime = nil
    needsReload = false
    heldPositionMs = 0
    errorMessage = nil
    openFailed = false
    playWhenReady = false
    status = .idle
    notify()
  }

  // MARK: - Scheduling

  /// Opens items[index], schedules it from positionMs and pre-schedules
  /// what follows, then renders if the user asked to play. [automatic] says
  /// how the entry was reached (nil: as the current one was, for a seek or
  /// a reschedule). An entry reached by itself that cannot be opened is
  /// skipped with [skipMove], each skip counting a start; one reached by a
  /// command stays failed, with the error.
  ///
  /// [quietStart]: a reload the engine makes by itself after a stop
  /// (stoppedUnderNode's fallback). If the output cannot start, the play
  /// intent and `needsReload` are kept and no error is reported, so a later
  /// retry, configuration change or play still reloads.
  private func load(
    _ index: Int, positionMs: Int64, automatic: Bool? = nil, quietStart: Bool = false
  ) {
    if let automatic {
      self.automatic = automatic
      if !automatic { skips = 0 }
    }
    stoppedBy = nil
    var index = index
    var positionMs = positionMs
    var opened: TrackSource?
    while opened == nil {
      flush()
      let item = items[index]
      currentId = item.id
      errorMessage = nil
      needsReload = false
      anchorTime = nil
      heldPositionMs = max(positionMs, 0)
      do {
        opened = try open(item)
      } catch {
        currentSource = nil
        if self.automatic, let follow = skipMove() {
          skips += 1
          startCount += 1
          index = take(follow)
          positionMs = 0
          continue
        }
        openFailed = true
        status = .idle
        errorMessage = error.localizedDescription
        // Nothing to play: stop, as the firmware does on an error. A retry
        // or a skip starts the engine and activates the session again
        // (startRendering).
        anchorTime = nil
        engine.stop()
        deactivateSession()
        notify()
        return
      }
    }
    guard let source = opened else { return }
    openFailed = false
    skips = 0
    currentSource = source
    connect(source.processingFormat)
    let rate = source.processingFormat.sampleRate
    let start = min(AVAudioFramePosition(Double(heldPositionMs) * rate / 1000), source.length)
    heldPositionMs = Int64(Double(start) * 1000 / rate)
    schedule(id: items[index].id, kind: .current, source: source, from: start)
    scheduleNext()
    status = .ready
    if playWhenReady { startRendering(quiet: quietStart) }
    notify()
  }

  private func open(_ item: EngineItem) throws -> TrackSource {
    try Self.openSource(uri: item.uri)
  }

  /// Opens the file at [uri] as a [TrackSource]; on any thread.
  nonisolated private static func openSource(uri: String) throws -> TrackSource {
    guard let url = URL(string: uri), url.isFileURL else {
      throw NSError(
        domain: "neupod_audio", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Not a local file URL: \(uri)"])
    }
    // An iCloud file evicted since it was queued is never opened: opening it
    // would make iOS fetch it without a tap (owner decision 7). It fails as
    // unplayable, and the queue moves on.
    guard LocalFile.isOnDevice(url) else { throw LocalFile.notDownloadedError(url) }
    // The root is kept accessible by neupod_storage (decision 0004); the audio
    // engine never starts or stops security-scoped access itself.
    return try TrackSources.open(url)
  }

  private func schedule(
    id: String, kind: Kind, source: TrackSource, from start: AVAudioFramePosition
  ) {
    let count = AVAudioFrameCount(clamping: max(source.length - start, 0))
    serials += 1
    let serial = serials
    let segment = Segment(
      serial: serial, id: id, kind: kind, source: source, startFrame: start, frameCount: count,
      timelineStart: timelineEnd)
    timelineEnd += AVAudioFramePosition(count)
    scheduled.append(segment)
    #if DEBUG
      recorder?.scheduled(id: id, timelineStart: segment.timelineStart)
    #endif
    let generation = self.generation
    if count == 0 {
      // Seeked to the very end: finish at once, on the next turn of the run loop.
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated {
          self?.segmentFinished(generation: generation, serial: serial, rendered: false)
        }
      }
      return
    }
    // A long stretch goes to the node in two parts, the second the last
    // [lineUpWindow] seconds: the entry that follows is lined up only once
    // the first has played (owner, 2026-12-17), so a queue edit before then
    // changes what will be lined up, and never touches the song playing.
    if let first = Self.firstPart(count, rate: source.processingFormat.sampleRate) {
      windowPending.insert(serial)
      source.schedule(on: node, from: start, frameCount: first) { [weak self] in
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            self?.windowOpened(generation: generation, serial: serial)
          }
        }
      }
      source.schedule(
        on: node, from: start + AVAudioFramePosition(first), frameCount: count - first
      ) { [weak self] in
        DispatchQueue.main.async {
          MainActor.assumeIsolated { self?.segmentFinished(generation: generation, serial: serial) }
        }
      }
      return
    }
    source.schedule(on: node, from: start, frameCount: count) { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self?.segmentFinished(generation: generation, serial: serial) }
      }
    }
  }

  /// How long before the current entry's end the one that follows is lined
  /// up on the node (owner, 2026-12-17): long enough that a main thread
  /// stalled for a second or two still lines it up in time, with the
  /// largest IO buffer (a locked screen's 4096 frames) and an off-main
  /// prepare; short enough that a queue edit almost always comes before it.
  static let lineUpWindow: Double = 10

  /// The first part of a stretch of [count] frames scheduled in two
  /// ([schedule]): all but the last [lineUpWindow] seconds; nil for one
  /// shorter than the window and a second, scheduled whole with what
  /// follows lined up at once, as before.
  nonisolated static func firstPart(_ count: AVAudioFrameCount, rate: Double) -> AVAudioFrameCount? {
    let window = AVAudioFrameCount(lineUpWindow * rate)
    guard count > window + AVAudioFrameCount(rate) else { return nil }
    return count - window
  }

  /// Segments (by serial) whose first part has not played yet: what
  /// follows them is not lined up until it has.
  private var windowPending: Set<Int> = []

  /// The first part of segment [serial] has played: the window is open. If
  /// it is the current segment, line up what follows now.
  private func windowOpened(generation: Int, serial: Int) {
    guard generation == self.generation, windowPending.remove(serial) != nil else { return }
    if scheduled.first?.serial == serial { scheduleNext(offMain: true) }
  }

  /// What should be pre-scheduled after the current segment: the entry
  /// that follows by itself ([autoMove]), with gapless on.
  private func wantedNext() -> (id: String, kind: Kind)? {
    guard gapless, let follow = autoMove(), let id = entryId(follow) else { return nil }
    return (id, kind(follow))
  }

  /// Pre-schedules what follows the current entry (the next entry, the
  /// same one again under repeat one, or the next round's first under
  /// repeat all) when it can join gaplessly. Always a source of its own,
  /// even for a repeat: one source serves one schedule at a time.
  ///
  /// [offMain] (a gapless join, which no command waits for), when the new
  /// current entry is at least [offMainShortest] long: the source is opened
  /// and prepared (Ogg's first chunks decoded, its buffers made) on
  /// [prepareQueue], then scheduled back on the main actor, only if nothing
  /// has changed meanwhile: the same generation (no flush), the same
  /// current segment with nothing after it, and the same entry still
  /// wanted. Otherwise it is dropped; whatever changed has scheduled (or
  /// will schedule) what follows itself. It is also dropped when it comes
  /// back with the current segment within [lateMargin] of its end: the node
  /// may already have played out, and a follower scheduled then would start
  /// after a gap. The end then finds nothing pre-scheduled and loads what
  /// follows (an ordinary stop and start), whose flush drops anything still
  /// in flight. Work for a schedule that has gone stops early: the queue
  /// reads the generation ([liveGeneration]) before opening and before
  /// preparing. Measured (decision 0015): up to 13.5 ms of the main thread
  /// at a join before (an hour of Opus on an M-series Mac), several times
  /// that on an older iPhone.
  private func scheduleNext(offMain: Bool = false) {
    guard scheduled.count == 1, !windowPending.contains(scheduled[0].serial),
      let wanted = wantedNext(), let connectedFormat,
      let item = items.first(where: { $0.id == wanted.id })
    else { return }
    let currentSegment = scheduled[0]
    var forced = false
    #if DEBUG
      forced = prepareDelayMs != nil
    #endif
    let seconds =
      Double(currentSegment.frameCount) / currentSegment.source.processingFormat.sampleRate
    guard offMain, forced || seconds >= Self.offMainShortest else {
      guard let source = try? open(item) else { return }  // reported when it becomes current
      guard Self.sameStream(source.processingFormat, connectedFormat) else { return }
      schedule(id: item.id, kind: wanted.kind, source: source, from: 0)
      return
    }
    let generation = self.generation
    let live = liveGeneration
    let uri = item.uri
    preparing = Preparing(serial: currentSegment.serial, id: wanted.id, kind: wanted.kind)
    var delayMs = 0
    #if DEBUG
      delayMs = prepareDelayMs ?? 0
      prepareStats.started += 1
      prepareStartedAt[currentSegment.serial] = CACurrentMediaTime()
    #endif
    prepareQueue.async { [weak self] in
      // Failures are reported when the entry becomes current.
      var source: TrackSource?
      if live.value == generation {
        source = try? Self.openSource(uri: uri)
      }
      if let source, live.value == generation,
        Self.sameStream(source.processingFormat, connectedFormat)
      {
        let whole = AVAudioFrameCount(clamping: max(source.length, 0))
        source.prepare(
          from: 0,
          frameCount: Self.firstPart(whole, rate: source.processingFormat.sampleRate) ?? whole)
      }
      if delayMs > 0 { Thread.sleep(forTimeInterval: Double(delayMs) / 1000) }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self?.prepared(
            source, generation: generation, serial: currentSegment.serial, id: wanted.id,
            kind: wanted.kind)
        }
      }
    }
  }

  /// The off-main prepare of [scheduleNext] is back: schedule its source if
  /// nothing changed and the current segment is not about to end, else
  /// drop it.
  private func prepared(
    _ source: TrackSource?, generation: Int, serial: Int, id: String, kind: Kind
  ) {
    if preparing?.serial == serial { preparing = nil }
    #if DEBUG
      let startedAt = prepareStartedAt.removeValue(forKey: serial)
    #endif
    guard let source else {
      // Not opened: unplayable (reported when it becomes current), or the
      // queue saw the schedule had gone and stopped early.
      #if DEBUG
        if generation != self.generation {
          prepareStats.dropped += 1
          prepareStats.reasons.append("stale")
        }
      #endif
      return
    }
    #if DEBUG
      if let startedAt {
        prepareStats.lastMs = Int((CACurrentMediaTime() - startedAt) * 1000)
      }
    #endif
    var why: String?
    if self.generation != generation {
      why = "stale"
    } else if scheduled.count != 1 || scheduled[0].serial != serial {
      why = "changed"
    } else if let now = wantedNext(), now.id == id, now.kind == kind, let format = connectedFormat,
      Self.sameStream(source.processingFormat, format)
    {
      if nearEnd(scheduled[0]) { why = "late" }
    } else {
      why = "changed"
    }
    if let why {
      source.cancel()
      #if DEBUG
        prepareStats.dropped += 1
        prepareStats.reasons.append(why)
      #endif
      return
    }
    schedule(id: id, kind: kind, source: source, from: 0)
    #if DEBUG
      prepareStats.scheduled += 1
    #endif
  }

  /// The node is rendering [segment] and is within [lateMargin] of its end
  /// (or past it).
  private func nearEnd(_ segment: Segment) -> Bool {
    guard engine.isRunning, node.isPlaying, let renderTime = node.lastRenderTime,
      let playerTime = node.playerTime(forNodeTime: renderTime)
    else { return false }
    let end = segment.timelineStart + AVAudioFramePosition(segment.frameCount)
    let margin = AVAudioFramePosition(Self.lateMargin * segment.source.processingFormat.sampleRate)
    return end - playerTime.sampleTime < margin
  }

  /// A current entry shorter than this prepares its follower on the main
  /// thread, as before, so a short track (CI's 0.3 to 0.75 s fixtures, a
  /// real short track) never risks its join on the queue's latency.
  private static let offMainShortest: TimeInterval = 1.0

  /// How close to the current segment's end an off-main result may come
  /// back and still be scheduled: two render cycles of the largest IO
  /// buffer iOS uses (93 ms), rounded.
  private static let lateMargin: TimeInterval = 0.1

  /// The off-main prepare in flight, if any: for the current segment
  /// [serial], of entry [id] as [kind].
  private struct Preparing {
    let serial: Int
    let id: String
    let kind: Kind
  }

  private var preparing: Preparing?

  /// An off-main prepare is in flight for what should follow now: a queue
  /// change that wants the same need not open it again.
  private var preparingWanted: Bool {
    guard let preparing, scheduled.count == 1, scheduled[0].serial == preparing.serial,
      let wanted = wantedNext()
    else { return false }
    return wanted.id == preparing.id && wanted.kind == preparing.kind
  }

  /// Where the source for the entry after a gapless join is opened and
  /// prepared ([scheduleNext] `offMain`). Serial: one at a time, in order.
  private let prepareQueue = DispatchQueue(label: "neupod_audio.prepare", qos: .userInitiated)

  /// The completion of the current segment ([serial]) reached the main
  /// actor. [rendered] is false only for an empty segment (a seek to the
  /// very end), which finishes without the node playing anything.
  private func segmentFinished(
    generation: Int, serial: Int, rendered: Bool = true, lastLook: SampleLook? = nil
  ) {
    guard generation == self.generation, !needsReload, let current = scheduled.first,
      current.serial == serial
    else {
      return
    }
    // The node also calls a segment's completion when it is stopped under
    // it: the system stops the engine for a route or hardware-format change
    // (session reactivation, a rate change, an overload) and posts the
    // configuration change after, so the callback can arrive first, with
    // the generation still current. That stop is the only thing taken for
    // one: the engine no longer running (or the node with no render time).
    // A running node whose sample time is still short of the end has played
    // the data but not yet counted it: its time moves once per render
    // cycle, and a cycle is about 93 ms (4096 frames) when iOS is locked in
    // the background. Look again once the rest should have rendered, but
    // at least every [recheckAtMost]: a node whose time has stopped moving
    // (a stall the engine was not told of) is a stop, found within a
    // fraction of a second rather than after the rest of the track, and
    // never looked at forever.
    if rendered {
      switch playback(of: current) {
      case .playedOut:
        break
      case .stopped:
        stoppedUnderNode()
        return
      case .short(let seconds, let sample):
        let now = CACurrentMediaTime()
        if let lastLook, sample <= lastLook.sample,
          now - lastLook.time >= Self.frozenAfter
        {
          stoppedUnderNode()
          return
        }
        // Keep the first look at this time, so "not moved" is measured
        // from when it was first seen.
        let look: SampleLook
        if let lastLook, sample <= lastLook.sample {
          look = lastLook
        } else {
          look = SampleLook(sample: sample, time: now)
        }
        let wait = min(seconds + 0.01, Self.recheckAtMost)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
          MainActor.assumeIsolated {
            self?.segmentFinished(
              generation: generation, serial: serial, rendered: true, lastLook: look)
          }
        }
        return
      }
    }
    #if DEBUG
      recorder?.noteOffset(node: node)
    #endif
    scheduled.removeFirst()
    if let next = scheduled.first, items.contains(where: { $0.id == next.id }) {
      completeJoin(to: next)
      notify()
    } else if let follow = autoMove() {
      // Not pre-scheduled (gapless off, a different format, or the queue
      // changed): an ordinary stop and start.
      startCount += 1
      load(take(follow), positionMs: 0, automatic: true)
    } else {
      heldPositionMs = durationMs ?? heldPositionMs
      anchorTime = nil
      status = .ended
      node.stop()
      #if DEBUG
        // Debug builds, while a PCM capture runs: the engine is left
        // running (rendering silence) at the end of the queue, because the
        // tap delivers its buffers a little after they are rendered and
        // stopping the engine now would lose the last of them. The capture
        // stops it once it has drained (stopPcmCapture, stopEngineIfEnded).
        // A capture kept only for its dropouts (holdAtEnd false) takes the
        // normal end path, so a test times the real stop.
        if recorder?.holdAtEnd == true {
          notify()
          return
        }
      #endif
      engine.stop()
      deactivateSession()
      notify()
    }
  }

  private enum SegmentPlayback {
    /// The node's sample time has reached the segment's end.
    case playedOut
    /// The engine is not running, or the node is not playing or has no
    /// render time: the node was stopped under the segment.
    case stopped
    /// Running, but the node's time ([sample]) is short of the end by this
    /// long.
    case short(TimeInterval, sample: AVAudioFramePosition)
  }

  /// The node's sample time when a short segment was first seen at it.
  private struct SampleLook {
    let sample: AVAudioFramePosition
    let time: CFTimeInterval
  }

  /// The longest wait between two looks at a short segment.
  private static let recheckAtMost: TimeInterval = 0.25

  /// How long the node's time may stand still, while the engine runs and
  /// the node plays, before it counts as stopped: over two render cycles
  /// of the largest IO buffer iOS uses (93 ms).
  private static let frozenAfter: TimeInterval = 0.2

  /// Where the node is in [segment], to tell a completion that comes with
  /// the end of its audio from one a stop caused.
  private func playback(of segment: Segment) -> SegmentPlayback {
    guard engine.isRunning, node.isPlaying, let renderTime = node.lastRenderTime,
      let playerTime = node.playerTime(forNodeTime: renderTime)
    else { return .stopped }
    var sample = playerTime.sampleTime
    #if DEBUG
      if let pinnedSample { sample = pinnedSample }
    #endif
    let end = segment.timelineStart + AVAudioFramePosition(segment.frameCount)
    let missing = end - sample
    guard missing > 0 else { return .playedOut }
    return .short(Double(missing) / segment.source.processingFormat.sampleRate, sample: sample)
  }

  /// A segment's completion came from the node being stopped under it, not
  /// from the end of its audio: keep the entry, hold where it was, and
  /// leave the reload to the configuration change (or to play), as for any
  /// stop the system makes. Its other callbacks are ignored (the
  /// generation moves on). A pause that lands between the true end and
  /// its callback comes here too: the position held is the end, so the next
  /// play finishes the entry at once, as the end would have.
  ///
  /// If nothing reloads within [fallbackReload] (a stop with no
  /// configuration change after it), the engine reloads by itself, as the
  /// configuration change would; a configuration change, a command or a
  /// pause meanwhile moves the generation on or drops the intent, and the
  /// fallback does nothing.
  private func stoppedUnderNode() {
    heldPositionMs = positionMs
    anchorTime = nil
    invalidateSchedule()
    notify()
    reloadLater(after: Self.fallbackReload, retry: true)
  }

  /// Reloads the current entry from [heldPositionMs] after [delay], unless
  /// something else has reloaded, been commanded or paused meanwhile (the
  /// generation moved on, or the intent or `needsReload` went). The output
  /// may refuse to start this soon after the system stopped it: the first
  /// attempt then fails quietly (the intent and `needsReload` kept, no
  /// error) and, with [retry], one more is made after [fallbackRetry]; that
  /// one reports a failure as any start does. A configuration change or an
  /// interruption in between still reloads or pauses as usual.
  private func reloadLater(after delay: TimeInterval, retry: Bool) {
    let generation = self.generation
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == generation, self.needsReload, self.playWhenReady,
          self.status == .ready, let index = self.index
        else { return }
        self.load(index, positionMs: self.heldPositionMs, quietStart: retry)
        if retry, self.needsReload, self.playWhenReady {
          self.reloadLater(after: Self.fallbackRetry, retry: false)
        }
      }
    }
  }

  /// How long a stop under the node waits for a configuration change before
  /// reloading by itself.
  private static let fallbackReload: TimeInterval = 0.5

  /// How long after a fallback reload whose start failed the one retry is
  /// made.
  private static let fallbackRetry: TimeInterval = 1.5

  /// The pre-scheduled entry [next] is already playing: a gapless join (an
  /// advance, a repeat-one restart, or a wrap). The finished segment has
  /// been removed from [scheduled].
  private func completeJoin(to next: Segment) {
    if next.kind == .wrap { _ = take(.wrap(next.id)) }
    currentId = next.id
    currentSource = next.source
    automatic = true
    skips = 0
    startCount += 1
    heldPositionMs = 0
    setAnchor(0)
    scheduleNext(offMain: true)
  }

  /// Settles a gapless join the node has already made before a command acts,
  /// as the firmware's `service()` does first in `player_next`, `player_prev`
  /// and `player_seek` (app/runtime/player.c). The completion callback
  /// (`.dataPlayedBack`) reaches the main actor a little after the next
  /// segment is sounding; without this, a command in that gap would act on
  /// the entry that has just ended (Next restarting the new one, a seek
  /// landing in the old one, repeat one reloading the old one). The late
  /// callback then finds its segment gone and is ignored.
  private func settle() {
    guard status == .ready, !needsReload, scheduled.count > 1, engine.isRunning, node.isPlaying,
      let renderTime = node.lastRenderTime,
      let playerTime = node.playerTime(forNodeTime: renderTime)
    else { return }
    let current = scheduled[0]
    guard playerTime.sampleTime >= current.timelineStart + AVAudioFramePosition(current.frameCount)
    else { return }
    #if DEBUG
      recorder?.noteOffset(node: node)
    #endif
    scheduled.removeFirst()
    let next = scheduled[0]
    guard items.contains(where: { $0.id == next.id }) else { return }
    completeJoin(to: next)
  }

  /// Keeps the pre-scheduled segment in step with an edited queue or a
  /// changed mode. A scheduled segment cannot be withdrawn on its own, so
  /// if the wrong one is queued, the current track is rescheduled from
  /// where it is. An entry that failed after the queue reached it by
  /// itself is skipped now if the change allows it (the firmware's
  /// `service()` runs on every poll while the error shows).
  private func queueChanged() {
    guard let index else {
      notify()
      return
    }
    if openFailed, automatic, let follow = skipMove() {
      skips += 1
      startCount += 1
      load(take(follow), positionMs: 0)
      return
    }
    let wanted = wantedNext()
    let queued = scheduled.count > 1 ? scheduled[1] : nil
    if let queued, queued.id != wanted?.id || queued.kind != wanted?.kind {
      rescheduleCurrent(index)
    } else {
      // An off-main prepare already in flight for the same entry schedules
      // it when it is back.
      if queued == nil, !preparingWanted { scheduleNext() }
      notify()
    }
  }

  /// The wrong entry is pre-scheduled after the current one (a queue edit
  /// or a mode change changed what follows), and a scheduled segment cannot
  /// be withdrawn on its own: the current track is scheduled again from the
  /// frame it has reached, so nothing of it is played twice or skipped. The
  /// node renders a cycle at a time and keeps no more: once a new render
  /// cycle has started (its start is `lastRenderTime`), the frames rendered
  /// are those up to its start plus one cycle, the cycle's length being the
  /// distance between two cycle starts. The track goes on from there; a
  /// position in milliseconds (all a load takes otherwise) would repeat or
  /// skip a little, and one read before the node reports its time would
  /// start the track again (#215's review).
  private func rescheduleCurrent(_ index: Int) {
    // Everything slow first, while the node still plays: the new source is
    // opened and a render cycle's start observed; then the node is stopped
    // and the track goes on, at once, from the frame it had rendered (the
    // node renders silence while it is stopped; a load, which opens the file
    // in between, left 3 to 6 render cycles of it on a CI simulator).
    let item = items[index]
    guard let connectedFormat, let fresh = try? open(item),
      Self.sameStream(fresh.processingFormat, connectedFormat),
      let segment = scheduled.first, let clock = renderClock()
    else {
      load(index, positionMs: positionMs)
      return
    }
    // The cycles the node has rendered, by sample time, read just before the
    // stop: the main thread may lose a cycle after the one observed (a cycle
    // of the song played twice on CI when that was not counted), and a
    // cycle's render runs a little after its nominal host time, so the host
    // clock would count one not rendered yet (#215's re-review).
    guard let last = node.lastRenderTime, last.isSampleTimeValid,
      last.sampleTime >= clock.start.sampleTime
    else {
      load(index, positionMs: positionMs)
      return
    }
    flush()
    // To the nearest cycle: a cycle need not be a whole number of frames
    // (941, 940, 941 ...), and dividing down could count one short.
    let cycles =
      AVAudioFramePosition(
        (Double(last.sampleTime - clock.start.sampleTime) / Double(clock.nodeCycle)).rounded())
      + 1
    let rendered = clock.playerFrames(cycles: cycles)
    let end = segment.startFrame + AVAudioFramePosition(segment.frameCount)
    let start = min(
      segment.startFrame + max(rendered - segment.timelineStart, 0), min(end, fresh.length))
    currentSource = fresh
    schedule(id: item.id, kind: .current, source: fresh, from: start)
    // At the next render cycle, not "as soon as possible": play() starts a
    // few cycles later (silence, 33 to 44 ms on a CI simulator): the next
    // one after the last rendered, by sample time.
    if playWhenReady, engine.isRunning {
      // A main thread slower than a cycle has missed it (a start in the past
      // makes the node start "as soon as possible", 3 cycles of silence):
      // by the host clock from the last render, the next cycle after now.
      // The output node's render time is on another timeline (CI), so it
      // cannot say.
      let late =
        last.isHostTimeValid
        ? max(
          AVAudioFramePosition(
            ((AVAudioTime.seconds(forHostTime: mach_absolute_time())
              - AVAudioTime.seconds(forHostTime: last.hostTime))
              / (Double(clock.nodeCycle) / clock.start.sampleRate)).rounded(.down)), 0)
        : 0
      // Two cycles on, not the next: by the time play(at:) lands, the next
      // cycle's render has as a rule begun (the node renders silence there,
      // stopped), and a start in the past makes the node drop that cycle's
      // frames of the song (CI: about 470 frames skipped, hidden by as much
      // silence; #215's final review). So one cycle of silence, nothing
      // skipped.
      let target = last.sampleTime + (late + 2) * clock.nodeCycle
      node.play(at: AVAudioTime(sampleTime: target, atRate: clock.start.sampleRate))
      #if DEBUG
        NSLog(
          "neupod reschedule: rendered \(cycles) cycles, last render \(last.sampleTime), "
            + "\(late) cycles late, play at \(target)")
      #endif
    }
    heldPositionMs = Int64(Double(start) * 1000 / fresh.processingFormat.sampleRate)
    if playWhenReady { setAnchor(heldPositionMs) }
    scheduleNext(offMain: true)
    notify()
  }

  /// A render cycle's start as observed, and the cycle's length, to count
  /// the cycles rendered after it by sample time ([rescheduleCurrent]).
  private struct RenderClock {
    /// The observed cycle's start, in node time.
    let start: AVAudioTime
    /// The player's time at it (the frames scheduled up to it).
    let playerStart: AVAudioFramePosition
    /// A cycle, in node frames and in the player's frames.
    let nodeCycle: AVAudioFramePosition
    let playerCycle: AVAudioFramePosition

    /// The player's time [cycles] cycles after the observed start.
    func playerFrames(cycles: AVAudioFramePosition) -> AVAudioFramePosition {
      playerStart + cycles * playerCycle
    }
  }

  /// Waits on the main thread for the next render cycle to start (at most
  /// [renderWaitLimit], looking every 2 ms) and gives it with the cycle's
  /// length; nil when the node is not rendering.
  private func renderClock() -> RenderClock? {
    guard status == .ready, !needsReload, engine.isRunning, node.isPlaying,
      let first = node.lastRenderTime, first.isSampleTimeValid
    else { return nil }
    let deadline = CACurrentMediaTime() + Self.renderWaitLimit
    var next = first
    while next.sampleTime == first.sampleTime {
      guard CACurrentMediaTime() < deadline else { return nil }
      // Not tighter: reading the node's render time takes the engine's
      // lock, which the render thread needs (polled every 0.2 ms it made
      // the output drop out on a CI simulator). A cycle is at least about
      // 11 ms (512 frames at 44.1 kHz), so 2 ms still sees it start.
      usleep(2000)
      guard let now = node.lastRenderTime, now.isSampleTimeValid else { return nil }
      next = now
    }
    guard next.isHostTimeValid, let start = node.playerTime(forNodeTime: next) else {
      return nil
    }
    // One observed gap can be several cycles (the 2 ms poll overslept): it
    // is a whole number of the session's IO buffers, so it is divided by
    // that number.
    let gap = next.sampleTime - first.sampleTime
    let io = AVAudioSession.sharedInstance().ioBufferDuration * next.sampleRate
    let k = io > 0 ? max((Double(gap) / io).rounded(), 1) : 1
    let nodeCycle = AVAudioFramePosition((Double(gap) / k).rounded())
    // The cycle in the player's frames (node time runs at the output's rate).
    let playerCycle = AVAudioFramePosition(
      (Double(nodeCycle) * start.sampleRate / next.sampleRate).rounded())
    guard nodeCycle > 0, playerCycle > 0 else { return nil }
    #if DEBUG
      NSLog("neupod reschedule: player time \(start.sampleTime), cycle \(playerCycle)")
    #endif
    return RenderClock(
      start: next, playerStart: start.sampleTime, nodeCycle: nodeCycle,
      playerCycle: playerCycle)
  }

  /// How long [renderClock] waits for a render cycle to start (a locked
  /// screen's cycle is 4096 frames, about 93 ms at 44.1 kHz).
  static let renderWaitLimit: CFTimeInterval = 0.15

  private func flush() {
    #if DEBUG
      recorder?.timelineReset(node: node)
      pinnedSample = nil
    #endif
    generation += 1
    cancelScheduled()
    node.stop()
    scheduled = []
    windowPending = []
    timelineEnd = 0
  }

  /// Tells every scheduled segment's source that its schedule is over, so
  /// it stops decoding for it (OggTrackSource's background fills). Before
  /// the node is stopped, which runs the segments' callbacks.
  private func cancelScheduled() {
    for segment in scheduled { segment.source.cancel() }
  }

  private func clearPlayback(status: EngineStatus) {
    stoppedBy = nil
    flush()
    engine.stop()
    deactivateSession()
    anchorTime = nil
    needsReload = false
    currentId = status == .idle ? nil : currentId
    currentSource = status == .idle ? nil : currentSource
    heldPositionMs = status == .idle ? 0 : (durationMs ?? 0)
    errorMessage = nil
    openFailed = false
    self.status = status
    if status == .idle { playWhenReady = false }
    notify()
  }

  private func connect(_ format: AVAudioFormat) {
    if let connectedFormat, Self.sameStream(connectedFormat, format) { return }
    engine.stop()
    engine.disconnectNodeOutput(node)
    engine.connect(node, to: engine.mainMixerNode, format: format)
    connectedFormat = format
    #if DEBUG
      recorder?.reinstall(on: node)
    #endif
    // A hint only (QA1631): ask the hardware for the file's rate so the
    // system need not resample. What was achieved is reported as
    // EngineOutput.sampleRate (RouteMonitor.swift).
    try? AVAudioSession.sharedInstance().setPreferredSampleRate(format.sampleRate)
  }

  nonisolated private static func sameStream(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
    a.sampleRate == b.sampleRate && a.channelCount == b.channelCount
      && a.commonFormat == b.commonFormat && a.isInterleaved == b.isInterleaved
  }

  /// Starts the session, the engine and the node. On failure: normally the
  /// play intent is dropped and the error reported; [quiet] (a reload the
  /// engine made by itself) keeps the intent, reports nothing and leaves
  /// the schedule to be reloaded (`needsReload`).
  private func startRendering(quiet: Bool = false) {
    do {
      #if DEBUG
        if failNextStarts > 0 {
          failNextStarts -= 1
          throw NSError(
            domain: "neupod_audio", code: 4,
            userInfo: [NSLocalizedDescriptionKey: "start failed on purpose (debugEngine)"])
        }
      #endif
      try activateSession()
      if !engine.isRunning {
        engine.prepare()
        try engine.start()
      }
      node.play()
      setAnchor(heldPositionMs)
      lastOutputs = Set(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
    } catch {
      if quiet {
        anchorTime = nil
        invalidateSchedule()
      } else {
        playWhenReady = false
        errorMessage = "Audio output unavailable: \(error.localizedDescription)"
      }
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
    sessionActive = true
  }

  /// Lets other apps' audio resume once the queue is cleared or has ended.
  private func deactivateSession() {
    sessionActive = false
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
    // The session's rate may have changed: an event carries the new one
    // (RouteMonitor reads it afresh), even with nothing playing.
    guard status == .ready, index != nil else {
      notify()
      return
    }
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
  /// does on becoming noisy. Any other route change only sends an event
  /// with the new output (EngineEvent.output); the engine's configuration
  /// change handles a restart.
  private func routeChanged(reason: AVAudioSession.RouteChangeReason?, previous: Set<AVAudioSession.Port>) {
    let now = Set(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
    defer { lastOutputs = now }
    guard reason == .oldDeviceUnavailable, playWhenReady,
      Self.unplugged(lost: previous.subtracting(now), now: now)
    else {
      notify()
      return
    }
    heldPositionMs = positionMs
    anchorTime = nil
    playWhenReady = false
    invalidateSchedule()
    node.pause()
    if engine.isRunning { engine.pause() }
    notify()
  }

  /// A call or another app's audio. The system has stopped the engine, so
  /// the next play reloads from here. The interruption's end is ignored:
  /// it never resumes on its own (an open owner question; pinned in
  /// engine_interrupt_ios_test.dart).
  private func interrupted() {
    // Even when paused: the system stops the engine either way, and the
    // session is no longer active (no achieved rate is reported).
    sessionActive = false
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
    cancelScheduled()
  }

  /// The media services were reset (mediaserverd restarted): every
  /// AVAudioEngine object and the session's settings are gone. Build a new
  /// engine and node, set the session up again on the next activation, and
  /// reload the current entry where it was: playing on if it was playing,
  /// paused (and loaded on the next play) if it was paused.
  private func mediaServicesReset() {
    let wasPlaying = playWhenReady
    // Not from the node: after a real reset its objects are invalid. From
    // the render anchor while playing, or where it was held.
    if isPlaying, let anchorTime {
      let ms = anchorMs + Int64((CACurrentMediaTime() - anchorTime) * 1000)
      heldPositionMs = min(ms, durationMs ?? ms)
    }
    anchorTime = nil
    #if DEBUG
      _ = stopPcmCapture()
    #endif
    generation += 1
    cancelScheduled()
    scheduled = []
    windowPending = []
    timelineEnd = 0
    engine.stop()  // a no-op on an engine the reset already invalidated
    engine = AVAudioEngine()
    node = AVAudioPlayerNode()
    engine.attach(node)
    observeConfiguration()
    connectedFormat = nil
    sessionConfigured = false
    sessionActive = false
    guard status == .ready, let index else {
      notify()
      return
    }
    needsReload = true
    if wasPlaying {
      load(index, positionMs: heldPositionMs)
    } else {
      notify()
    }
  }

  private func notify() { onChange?() }
}

/// An Int one thread writes and another reads ([AudioEngine.liveGeneration]).
final class SharedInt: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = 0

  var value: Int {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}

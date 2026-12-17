// SPDX-License-Identifier: MPL-2.0

import Flutter
import UIKit

/// The Flutter side of the iOS engine: Pigeon's host API onto [AudioEngine],
/// with [NowPlaying] kept in step and every change sent to Dart.
public class NeupodAudioPlugin: NSObject, FlutterPlugin, AudioHostApi {
  private let engine: AudioEngine
  private let nowPlaying: NowPlaying
  private var flutterApi: AudioFlutterApi?

  @MainActor
  init(messenger: FlutterBinaryMessenger) {
    engine = AudioEngine()
    nowPlaying = NowPlaying(engine: engine)
    flutterApi = AudioFlutterApi(binaryMessenger: messenger)
    super.init()
    engine.onChange = { [weak self] in self?.changed() }
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    MainActor.assumeIsolated {
      let instance = NeupodAudioPlugin(messenger: registrar.messenger())
      AudioHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: instance)
      registrar.publish(instance)
    }
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    AudioHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: nil)
    flutterApi = nil
    MainActor.assumeIsolated {
      nowPlaying.shutdown()
      engine.shutdown()
    }
  }

  @MainActor
  private func changed() {
    nowPlaying.update()
    guard let flutterApi else { return }
    let event = snapshot()
    Task { @MainActor in
      // No Dart listener yet (or any more): the next event catches up.
      try? await flutterApi.onEvent(event: event)
    }
  }

  @MainActor
  private func snapshot() -> EngineEvent {
    EngineEvent(
      queueId: engine.queueId,
      status: engine.status,
      playWhenReady: engine.playWhenReady,
      isPlaying: engine.isSounding,
      index: engine.index.map(Int64.init),
      itemId: engine.currentItem?.id,
      positionMs: engine.positionMs,
      durationMs: engine.durationMs,
      queueLength: Int64(engine.items.count),
      format: engine.format,
      errorMessage: engine.errorMessage,
      // The engine skips unplayable entries itself (AudioEngine.load).
      skipsUnplayable: true,
      startCount: Int64(engine.startCount),
      round: Int64(engine.round),
      repeatMode: engine.repeatMode,
      stopReason: engine.stopReason,
      output: engine.output)
  }

  // MARK: - AudioHostApi

  @MainActor
  func setQueue(
    queueId: String, items: [EngineItem], startIndex: Int64, startPositionMs: Int64
  ) async throws {
    engine.setQueue(
      items, queueId: queueId, startIndex: Int(startIndex), startPositionMs: startPositionMs)
  }

  /// The queue edits' guard: `stale-queue` when the engine has moved on.
  @MainActor
  private func expect(_ id: String?, _ round: Int64?) throws {
    guard engine.isCurrent(id, round: round.map(Int.init)) else {
      throw PigeonError(
        code: "stale-queue", message: "The current entry or round has moved on", details: nil)
    }
  }

  @MainActor
  func insert(index: Int64, items: [EngineItem], expectedItemId: String?, expectedRound: Int64?)
    async throws
  {
    try expect(expectedItemId, expectedRound)
    engine.insert(items, at: Int(index))
  }

  @MainActor
  func remove(index: Int64, expectedItemId: String?, expectedRound: Int64?) async throws {
    try expect(expectedItemId, expectedRound)
    engine.remove(at: Int(index))
  }

  @MainActor
  func removeRange(start: Int64, end: Int64, expectedItemId: String?, expectedRound: Int64?)
    async throws
  {
    try expect(expectedItemId, expectedRound)
    engine.removeRange(Int(start), Int(end))
  }

  @MainActor
  func move(from: Int64, to: Int64, expectedItemId: String?, expectedRound: Int64?) async throws {
    try expect(expectedItemId, expectedRound)
    engine.move(from: Int(from), to: Int(to))
  }

  @MainActor
  func clear() async throws { engine.clear() }

  @MainActor
  func getQueue() async throws -> EngineQueue {
    EngineQueue(
      queueId: engine.queueId,
      items: engine.items,
      index: engine.index.map(Int64.init),
      round: Int64(engine.round),
      repeatMode: engine.repeatMode,
      gapless: engine.gapless,
      endedQueueId: engine.endedQueueId)
  }

  @MainActor
  func setRepeatMode(mode: EngineRepeatMode) async throws { engine.setRepeatMode(mode) }

  @MainActor
  func setNextRound(afterRound: Int64, itemIds: [String]?) async throws {
    do {
      try engine.setNextRound(afterRound: Int(afterRound), itemIds)
    } catch AudioEngine.RoundError.stale {
      throw PigeonError(
        code: "stale-round", message: "The round has moved on; give the next one", details: nil)
    } catch {
      throw PigeonError(
        code: "bad-round", message: "The next round must list every entry of the queue once",
        details: nil)
    }
  }

  @MainActor
  func setGapless(on: Bool) async throws { engine.setGapless(on) }

  @MainActor
  func play() async throws { engine.play() }

  @MainActor
  func pause() async throws { engine.pause() }

  @MainActor
  func seekTo(positionMs: Int64) async throws { engine.seek(toMs: positionMs) }

  @MainActor
  func skipTo(index: Int64) async throws { engine.skip(to: Int(index)) }

  @MainActor
  func skipToNext() async throws { engine.skipToNext() }

  @MainActor
  func skipToPrevious() async throws { engine.skipToPrevious() }

  @MainActor
  func getState() async throws -> EngineEvent { snapshot() }

  @MainActor
  func getSessionInfo() async throws -> SessionInfo { nowPlaying.sessionInfo() }

  // MARK: - PCM capture (debug builds only)

  #if DEBUG
    // A tap on the player node (PcmCapture.swift).
    @MainActor
    func startPcmCapture(path: String, maxDurationMs: Int64, holdAtEnd: Bool) async throws {
      do {
        try engine.startPcmCapture(path: path, maxDurationMs: maxDurationMs, holdAtEnd: holdAtEnd)
      } catch {
        throw PigeonError(
          code: "capture-failed", message: error.localizedDescription, details: nil)
      }
    }

    @MainActor
    func stopPcmCapture() async throws -> PcmCapture? { engine.stopPcmCapture() }

    @MainActor
    func debugEngine(action: String) async throws -> String {
      // `remote:<command>`: the lock screen's, a headset's or Bluetooth's
      // command, through the handler NowPlaying registered.
      if action.hasPrefix("remote:") {
        return nowPlaying.debugRemote(String(action.dropFirst("remote:".count)))
      }
      // `xctest`: whether this run was launched by `xcodebuild test` and has
      // loaded its test bundle yet: `none`, `pending` or `loaded`. XCTest
      // loads it inside the app, on the main thread, some seconds after
      // launch, and the main thread stands still meanwhile (up to about 2 s
      // on CI), so a timed test waits for it first.
      if action == "xctest" {
        let env = ProcessInfo.processInfo.environment
        let launched =
          env.keys.contains { $0.hasPrefix("XCTest") || $0.hasPrefix("XCInject") }
          || (env["DYLD_INSERT_LIBRARIES"] ?? "").contains("XCTest")
        if Bundle.allBundles.contains(where: { $0.bundlePath.hasSuffix(".xctest") }) {
          return "loaded"
        }
        return launched ? "pending" : "none"
      }
      do {
        return try engine.debugEngine(action)
      } catch {
        throw PigeonError(code: "debug-failed", message: error.localizedDescription, details: nil)
      }
    }
  #else
    func debugEngine(action: String) async throws -> String {
      throw PigeonError(code: "unavailable", message: "A debug-only test hook", details: nil)
    }

    func startPcmCapture(path: String, maxDurationMs: Int64, holdAtEnd: Bool) async throws {
      throw PigeonError(code: "unavailable", message: "PCM capture is debug-only", details: nil)
    }

    func stopPcmCapture() async throws -> PcmCapture? { nil }
  #endif
}

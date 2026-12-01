// SPDX-License-Identifier: MPL-2.0

import AVFoundation

/// The output as iOS reports it (EngineEvent.output, decision 0014): the
/// route from `AVAudioSession.currentRoute`, and the rate the session runs
/// at once it is active. The engine sends an event on every
/// `routeChangeNotification` (AudioEngine.routeChanged), so the snapshot is
/// read afresh each time.
///
/// The bit depth is never reported: iOS does not say what depth the output
/// runs at (the mixer is float32; the hardware's depth is not exposed).
enum RouteMonitor {
  /// The first output of the current route. [sessionActive]: the session
  /// is active, so `AVAudioSession.sampleRate` is the rate achieved, not a
  /// leftover; it is reported only then.
  @MainActor
  static func output(sessionActive: Bool) -> EngineOutput {
    let session = AVAudioSession.sharedInstance()
    guard let port = session.currentRoute.outputs.first else {
      return EngineOutput(route: .unknown)
    }
    let rate = session.sampleRate
    return EngineOutput(
      route: route(port.portType),
      name: port.portName,
      sampleRate: sessionActive && rate > 0 ? Int64(rate.rounded()) : nil,
      bitDepth: nil)
  }

  static func route(_ port: AVAudioSession.Port) -> EngineRoute {
    switch port {
    case .builtInSpeaker, .builtInReceiver: return .speaker
    case .headphones: return .wiredHeadphones
    case .lineOut: return .lineOut
    case .usbAudio: return .usb
    case .HDMI, .displayPort: return .hdmi
    case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return .bluetooth
    case .airPlay: return .wireless
    case .carAudio: return .car
    default: return .other
    }
  }
}

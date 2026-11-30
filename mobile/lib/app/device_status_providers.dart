// SPDX-License-Identifier: MPL-2.0

/// Which status bar icons the output route in use shows (spec, Playback: "the
/// output in use is shown by an icon, as on the device"; owner decision 13).
/// `deviceStatusProvider` (shell_style.dart) reads the player's output route
/// through [routeIcons].
library;

import 'package:flutter/foundation.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/ui/components/status_bar.dart';

/// The icons a route shows: the output icon and the Bluetooth icon.
@immutable
class RouteIcons {
  const RouteIcons({
    this.output = OutputIcon.none,
    this.bluetooth = BluetoothIcon.none,
  });

  final OutputIcon output;
  final BluetoothIcon bluetooth;

  @override
  bool operator ==(Object other) =>
      other is RouteIcons &&
      other.output == output &&
      other.bluetooth == bluetooth;

  @override
  int get hashCode => Object.hash(output, bluetooth);

  @override
  String toString() => 'RouteIcons($output, $bluetooth)';
}

/// The one map from route to icons. Each OWNER QUESTION below is a one-line
/// change when answered. Never Apple's AirPlay glyph.
const Map<OutputRoute, RouteIcons> routeIconMap = {
  // Not reported yet (today's engines): no icon.
  OutputRoute.unknown: RouteIcons(),
  // The phone's own speaker shows none.
  OutputRoute.speaker: RouteIcons(),
  // OWNER QUESTION (phase 4): the firmware shows the headphones glyph for
  // wired headphones; decision 13 says wired shows the jack plug. Built as
  // decision 13 stands (jack plug) until the owner settles it.
  OutputRoute.wiredHeadphones: RouteIcons(output: OutputIcon.line),
  OutputRoute.lineOut: RouteIcons(output: OutputIcon.line),
  OutputRoute.usb: RouteIcons(output: OutputIcon.line),
  // OWNER QUESTION (phase 4): what HDMI shows. No icon for now.
  OutputRoute.hdmi: RouteIcons(),
  // The Bluetooth glyph, in use (blue, with its bar either side).
  OutputRoute.bluetooth: RouteIcons(bluetooth: BluetoothIcon.active),
  // AirPlay and other wireless: the generic external speaker.
  OutputRoute.wireless: RouteIcons(output: OutputIcon.external),
  // OWNER QUESTION (phase 4): what a car (CarPlay, Android Auto) shows. No
  // icon for now.
  OutputRoute.car: RouteIcons(),
  // OWNER QUESTION (phase 4): what a hearing aid shows. No icon for now.
  OutputRoute.hearingAid: RouteIcons(),
  // OWNER QUESTION (phase 4): what an unclassified output shows. No icon for
  // now.
  OutputRoute.other: RouteIcons(),
};

/// The icons for [route].
RouteIcons routeIcons(OutputRoute route) => routeIconMap[route]!;

// SPDX-License-Identifier: MPL-2.0

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/ui/device/device_finish.dart';

/// The device view's switchable choices. Several are the design gate's
/// candidates, switchable at run time so the owner can compare them on real
/// screens; the defaults are what the design drew or recommended. None of
/// the design's Open questions is settled here.
@immutable
class DeviceViewOptions {
  /// The defaults.
  const DeviceViewOptions({
    this.showStatusBar = true,
    this.showWordmark = true,
    this.leftEdgeSwipeIsMenu = true,
    this.haptics = true,
    this.clickSound = false,
  });

  /// The phone's status bar above the device (design section 10): shown, as
  /// recommended, or hidden.
  final bool showStatusBar;

  /// The `neuPod` wordmark on the body (Open question 8). Default on, as
  /// drawn.
  final bool showWordmark;

  /// iOS: a swipe from the left edge is Menu (Open question 9). Default on,
  /// as specified.
  final bool leftEdgeSwipeIsMenu;

  /// The in-app Haptics setting (On by default, the device view design's
  /// section 5). Haptics play only while it is on and the phone's own
  /// setting is on: the platform APIs obey the phone's (decision 0007).
  final bool haptics;

  /// The Click sound setting (Off by default): a system sound, so it follows
  /// the ringer switch (owner decision 13).
  final bool clickSound;

  /// The body finish follows the mode: silver in Light, black in Dark
  /// (owner decision 13).
  DeviceFinish finishFor(Brightness brightness) =>
      DeviceFinish.forBrightness(brightness);

  /// A copy with other values.
  DeviceViewOptions copyWith({
    bool? showStatusBar,
    bool? showWordmark,
    bool? leftEdgeSwipeIsMenu,
    bool? haptics,
    bool? clickSound,
  }) => DeviceViewOptions(
    showStatusBar: showStatusBar ?? this.showStatusBar,
    showWordmark: showWordmark ?? this.showWordmark,
    leftEdgeSwipeIsMenu: leftEdgeSwipeIsMenu ?? this.leftEdgeSwipeIsMenu,
    haptics: haptics ?? this.haptics,
    clickSound: clickSound ?? this.clickSound,
  );

  @override
  bool operator ==(Object other) =>
      other is DeviceViewOptions &&
      other.showStatusBar == showStatusBar &&
      other.showWordmark == showWordmark &&
      other.leftEdgeSwipeIsMenu == leftEdgeSwipeIsMenu &&
      other.haptics == haptics &&
      other.clickSound == clickSound;

  @override
  int get hashCode => Object.hash(
    showStatusBar,
    showWordmark,
    leftEdgeSwipeIsMenu,
    haptics,
    clickSound,
  );
}

/// The settings-file key for Haptics (`true` or `false`).
const String hapticsSettingKey = 'device.haptics';

/// The settings-file key for Click sound (`true` or `false`).
const String clickSoundSettingKey = 'device.clickSound';

/// Holds the device view's options. Haptics and Click sound are Settings
/// rows and are kept in the settings file; the rest are the design gate's
/// switches, in memory.
class DeviceViewOptionsNotifier extends Notifier<DeviceViewOptions> {
  bool _hapticsSet = false;
  bool _clickSoundSet = false;

  /// Completes when the stored values have been read (each applied unless
  /// it was changed meanwhile). Never completes with an error.
  Future<void> loaded = Future<void>.value();

  @override
  DeviceViewOptions build() {
    loaded = _load();
    return const DeviceViewOptions();
  }

  Future<void> _load() async {
    try {
      final stored = await ref.read(settingsStoreProvider).read();
      if (!ref.mounted) return;
      final haptics = stored[hapticsSettingKey];
      final click = stored[clickSoundSettingKey];
      state = state.copyWith(
        haptics: !_hapticsSet && haptics is bool ? haptics : null,
        clickSound: !_clickSoundSet && click is bool ? click : null,
      );
    } on Object catch (e) {
      debugPrint('neupod: device options not loaded: $e');
    }
  }

  /// Replaces the options.
  void set(DeviceViewOptions value) {
    final was = state;
    state = value;
    _save(was, value);
  }

  /// Changes some options.
  void update(DeviceViewOptions Function(DeviceViewOptions) change) =>
      set(change(state));

  void _save(DeviceViewOptions was, DeviceViewOptions now) {
    if (now.haptics != was.haptics) {
      _hapticsSet = true;
      unawaited(_put(hapticsSettingKey, now.haptics));
    }
    if (now.clickSound != was.clickSound) {
      _clickSoundSet = true;
      unawaited(_put(clickSoundSettingKey, now.clickSound));
    }
  }

  Future<void> _put(String key, bool value) async {
    try {
      await ref.read(settingsStoreProvider).put(key, value);
    } on Object catch (e) {
      debugPrint('neupod: $key not saved: $e');
    }
  }
}

/// The device view's options.
final deviceViewOptionsProvider =
    NotifierProvider<DeviceViewOptionsNotifier, DeviceViewOptions>(
      DeviceViewOptionsNotifier.new,
    );

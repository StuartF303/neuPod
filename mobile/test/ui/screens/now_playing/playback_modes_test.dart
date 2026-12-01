// SPDX-License-Identifier: MPL-2.0

// Shuffle and repeat on Now Playing's page 2, through the queue controller:
// the device's repeat cycle (Off, One, All: app/ui/ui_nowplaying.c), the
// status bar's glyphs (shuffle, repeat, repeat-1), the saved settings, and
// the end of the queue showing "Nothing playing".

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/playback_providers.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/domain/playback/queue_item.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/status_bar.dart';
import 'package:neupod/ui/device/system_volume.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_options.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_screen.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/style/icons/neupod_glyphs.dart';

import '../../../fakes/memory_resume_store.dart';
import '../../../fakes/memory_settings_store.dart';
import '../screens_harness.dart';
import '../screens_test_support.dart';

const _a = QueueItem(
  id: 't1',
  uri: 'file:///a.flac',
  title: 'Harbour Lights',
  duration: Duration(seconds: 240),
);
const _b = QueueItem(
  id: 't2',
  uri: 'file:///b.flac',
  title: 'Low Tide',
  duration: Duration(seconds: 200),
);

class _Rig {
  _Rig(this.tester, this.shell, this.settings, this.resume);

  final WidgetTester tester;
  final ShellRig shell;
  final MemorySettingsStore settings;
  final MemoryResumeStore resume;

  ProviderContainer get container => shell.container;

  Future<void> press(WheelButton b) async {
    shell.bus.emit(WheelButtonDown(b));
    await tester.pump();
    shell.bus.emit(WheelButtonUp(b));
    shell.bus.emit(WheelPress(b));
    await tester.pump();
    await tester.pump();
  }

  Future<void> turn(int steps) async {
    shell.bus.emit(WheelStep(steps, 1));
    await tester.pump();
  }

  Finder glyph(NeupodGlyph g) => find.byWidgetPredicate(
    (w) => w is NeupodIcon && w.glyph == g,
    description: 'the ${g.name} glyph',
  );

  /// The value shown on page 2's [row].
  Finder row(String title, String value) => find.byWidgetPredicate(
    (w) => w is Text && w.data == value,
    description: '$title: $value',
  );
}

Future<_Rig> _pump(
  WidgetTester tester, {
  Map<String, Object?>? saved,
  PlayerState? state,
}) async {
  final settings = MemorySettingsStore(saved);
  final resume = MemoryResumeStore();
  final shell = await pumpShell(
    tester,
    home: (_) => const SizedBox(),
    playing:
        state ??
        const PlayerState(
          status: PlaybackStatus.ready,
          playWhenReady: true,
          queue: [_a, _b],
          index: 0,
          duration: Duration(seconds: 240),
        ),
    overrides: [systemVolumeProvider.overrideWithValue(RecordingVolume())],
    playbackSettings: settings,
    resume: resume,
  );
  shell.container
      .read(shellProvider.notifier)
      .push(ShellPage(name: 'np', builder: (_) => const NowPlayingScreen()));
  await settle(tester);
  return _Rig(tester, shell, settings, resume);
}

void main() {
  testWidgets('repeat cycles Off, One, All, Off with the device glyphs, '
      'saved', (tester) async {
    final rig = await _pump(tester);
    await rig.press(WheelButton.centre); // page 2
    await rig.turn(2); // Repeat
    expect(rig.glyph(NeupodGlyph.repeat), findsNothing);
    expect(rig.glyph(NeupodGlyph.repeatOne), findsNothing);

    await rig.press(WheelButton.centre);
    expect(rig.container.read(playbackChoicesProvider).repeat, RepeatState.one);
    expect(rig.glyph(NeupodGlyph.repeatOne), findsOneWidget);
    expect(rig.row('Repeat', 'One'), findsOneWidget);
    expect(rig.settings.values['playback.repeat'], 'one');

    await rig.press(WheelButton.centre);
    expect(rig.container.read(playbackChoicesProvider).repeat, RepeatState.all);
    expect(rig.glyph(NeupodGlyph.repeat), findsOneWidget);
    expect(rig.glyph(NeupodGlyph.repeatOne), findsNothing);
    expect(rig.row('Repeat', 'All'), findsOneWidget);
    expect(rig.settings.values['playback.repeat'], 'all');

    await rig.press(WheelButton.centre);
    expect(rig.container.read(playbackChoicesProvider).repeat, RepeatState.off);
    expect(rig.glyph(NeupodGlyph.repeat), findsNothing);
    expect(rig.glyph(NeupodGlyph.repeatOne), findsNothing);
    expect(rig.settings.values['playback.repeat'], 'off');
  });

  testWidgets('shuffle on and off, with its glyph, saved', (tester) async {
    final rig = await _pump(tester);
    await rig.press(WheelButton.centre);
    await rig.turn(1); // Shuffle
    expect(rig.glyph(NeupodGlyph.shuffle), findsNothing);
    await rig.press(WheelButton.centre);
    expect(rig.container.read(playbackChoicesProvider).shuffle, isTrue);
    expect(rig.glyph(NeupodGlyph.shuffle), findsOneWidget);
    expect(rig.settings.values['playback.shuffle'], true);
    await rig.press(WheelButton.centre);
    expect(rig.glyph(NeupodGlyph.shuffle), findsNothing);
    expect(rig.settings.values['playback.shuffle'], false);
  });

  testWidgets('the saved modes show when Now Playing opens', (tester) async {
    final rig = await _pump(
      tester,
      saved: {'playback.shuffle': true, 'playback.repeat': 'one'},
    );
    expect(rig.glyph(NeupodGlyph.shuffle), findsOneWidget);
    expect(rig.glyph(NeupodGlyph.repeatOne), findsOneWidget);
  });

  testWidgets('Next on the last song ends the queue: Nothing playing, and '
      'no resume record', (tester) async {
    final rig = await _pump(tester);
    await rig.container.read(queueControllerProvider).play(const [_a, _b], 1);
    await tester.pump();
    expect(find.text('Low Tide'), findsOneWidget);
    expect(rig.resume.queue, isNotNull);

    await rig.press(WheelButton.next);
    await settle(tester);
    expect(rig.shell.player.calls, contains('clear'));
    expect(find.text('Nothing playing'), findsOneWidget);
    expect(rig.resume.queue, isNull);
    expect(rig.resume.place, isNull);
  });
}

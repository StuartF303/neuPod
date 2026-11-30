// SPDX-License-Identifier: MPL-2.0

// The status bar's output icon follows the engine's reported route (owner
// decision 13), tested with a fake player.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/app/device_status_providers.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/domain/playback/player_state.dart';
import 'package:neupod/ui/components/status_bar.dart';
import 'package:neupod/ui/screens/shell/shell_style.dart';
import 'package:neupod/ui/style/neupod_style.dart';
import 'package:neupod/ui/style/text_tier.dart';

import '../fakes/fake_player.dart';
import '../ui/components/golden_harness.dart';

PlayerState _on(OutputRoute route) =>
    PlayerState.empty.copyWith(output: AudioOutput(route: route));

/// What each route shows (owner decision 13); the OWNER QUESTION routes show
/// none for now.
const _expected = <OutputRoute, RouteIcons>{
  OutputRoute.unknown: RouteIcons(),
  OutputRoute.speaker: RouteIcons(),
  OutputRoute.wiredHeadphones: RouteIcons(output: OutputIcon.line),
  OutputRoute.lineOut: RouteIcons(output: OutputIcon.line),
  OutputRoute.usb: RouteIcons(output: OutputIcon.line),
  OutputRoute.hdmi: RouteIcons(),
  OutputRoute.bluetooth: RouteIcons(bluetooth: BluetoothIcon.active),
  OutputRoute.wireless: RouteIcons(output: OutputIcon.external),
  OutputRoute.car: RouteIcons(),
  OutputRoute.hearingAid: RouteIcons(),
  OutputRoute.other: RouteIcons(),
};

void main() {
  test('the map covers every route', () {
    expect(_expected.keys.toSet(), OutputRoute.values.toSet());
    expect(routeIconMap.keys.toSet(), OutputRoute.values.toSet());
  });

  for (final route in OutputRoute.values) {
    testWidgets('${route.name}: the provider and the status bar', (
      tester,
    ) async {
      final player = FakePlayer(_on(route));
      final container = ProviderContainer(
        overrides: [playerProvider.overrideWithValue(player)],
      );
      addTearDown(container.dispose);
      container.listen(playerStateProvider, (_, _) {});
      await tester.pump();

      final status = container.read(deviceStatusProvider);
      final want = _expected[route]!;
      expect(status.output, want.output, reason: route.name);
      expect(status.bluetooth, want.bluetooth, reason: route.name);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: NeupodTheme(
            style: designedStyles['classic_light']!,
            tier: TextTier.standard,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 600,
                height: 45,
                child: StatusBar(
                  title: 'Songs',
                  output: status.output,
                  bluetooth: status.bluetooth,
                ),
              ),
            ),
          ),
        ),
      );
      final label = tester
          .widget<StatusBar>(find.byType(StatusBar))
          .semanticsLabel;
      expect(label.contains('line out'), want.output == OutputIcon.line);
      expect(
        label.contains('external speaker'),
        want.output == OutputIcon.external,
      );
      expect(
        label.contains('Bluetooth connected'),
        want.bluetooth == BluetoothIcon.active,
      );
    });
  }

  testWidgets('the icon follows the route as it changes', (tester) async {
    final player = FakePlayer();
    final container = ProviderContainer(
      overrides: [playerProvider.overrideWithValue(player)],
    );
    addTearDown(container.dispose);
    container.listen(playerStateProvider, (_, _) {});
    await tester.pump();
    expect(container.read(deviceStatusProvider).output, OutputIcon.none);

    player.state = _on(OutputRoute.usb);
    await tester.pump();
    expect(container.read(deviceStatusProvider).output, OutputIcon.line);

    player.state = _on(OutputRoute.speaker);
    await tester.pump();
    expect(container.read(deviceStatusProvider).output, OutputIcon.none);
  });
}

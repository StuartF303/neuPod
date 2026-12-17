// SPDX-License-Identifier: MPL-2.0

// The device's ticker on Now Playing (`ui_label_ticker()` in
// app/ui/ui_frame.c, LVGL's circular scroll): a 1 s pause, then the text
// moves left by its width plus three spaces at 70 px/s, then the pause again
// before every loop; text that fits does not move; list rows keep their
// ellipsis.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/screens/now_playing/now_playing_view.dart';
import 'package:neupod/ui/components/ticker_text.dart';
import 'package:neupod/ui/style/text_tier.dart';

import '../screens_test_support.dart';
import '../../components/golden_harness.dart' show designedStyles;

const _long =
    'Ministry of Sound - the Annual IV - [Disc 1 of 2] (Judge Jules) (Disc 1)';

const _twenty = 'Harbour Lights Again';

Future<void> _pumpTicker(
  WidgetTester tester,
  String text, {
  bool reduceMotion = false,
}) => tester.pumpWidget(
  MediaQuery(
    data: MediaQueryData(disableAnimations: reduceMotion),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 200,
          child: TickerText(text, const TextStyle(fontSize: 20)),
        ),
      ),
    ),
  ),
);

/// [ms] of time in 16 ms frames, as the screen draws (the pause runs on a
/// timer and the scroll on frames, so the time must pass frame by frame).
Future<void> _frames(WidgetTester tester, int ms) async {
  for (var left = ms; left > 0; left -= 16) {
    await tester.pump(Duration(milliseconds: left < 16 ? left : 16));
  }
}

/// The ticker's text offset now (0 when it is not scrolling).
double _offset(WidgetTester tester) {
  final t = find.descendant(
    of: find.byType(TickerText),
    matching: find.byType(Transform),
  );
  if (t.evaluate().isEmpty) return 0;
  return tester.widget<Transform>(t.first).transform.getTranslation().x;
}

void main() {
  group('the firmware numbers', () {
    test('ticker_px_s is S15(35) = 65, kept by LVGL as 7 tens: 70 px/s', () {
      expect(tickerPauseMs, 1000);
      expect(tickerPxPerSecond, 65);
      expect(tickerSpeedTensPxS, 7);
    });

    test('a scroll takes distance / 70 px/s, between 300 ms and 10 s', () {
      expect(tickerScrollMs(700), 10000);
      expect(tickerScrollMs(350), 5000);
      expect(tickerScrollMs(100), 1428); // 100 * 100 / 7, as C divides
      expect(tickerScrollMs(10), 300);
      expect(tickerScrollMs(5000), 10000);
    });
  });

  group('the clock (LVGL act_time)', () {
    test('a pause, then the scroll, then the pause before every loop', () {
      final c = TickerClock(350); // a 5 s scroll
      expect(c.offset, 0);
      c.advance(999);
      expect(c.offset, 0, reason: 'still in the first pause');
      c.advance(1);
      expect(c.offset, 0);
      c.advance(2500); // half way
      expect(c.offset, -175);
      c.advance(2499);
      expect(c.offset, lessThan(-349));
      c.advance(1); // the end: the next loop waits first
      expect(c.act, -tickerPauseMs);
      expect(c.offset, 0);
      c.advance(1000 + 1000); // the pause, then 1 s of scrolling
      expect(c.offset, -70);
    });

    test('the offset is the C linear path: lv_map then >> 10', () {
      final c = TickerClock(100)..advance(tickerPauseMs + 500);
      // step = 500 * 1024 ~/ 1428 = 358; (358 * -100) >> 10 = -35 (floor)
      expect(c.offset, (358 * -100) >> 10);
      expect(c.offset, -35);
    });

    test('new text keeps a running scroll, but not one past its end', () {
      final c = TickerClock(350)..advance(tickerPauseMs + 1000);
      expect(c.retext(350).act, 1000);
      expect(c.retext(10).act, -tickerPauseMs); // 300 ms scroll: past it
      final paused = TickerClock(350)..advance(500);
      expect(paused.retext(400).act, -tickerPauseMs);
    });
  });

  group('the widget', () {
    testWidgets('long text waits a second, scrolls left, and loops', (
      tester,
    ) async {
      // 20 test-font glyphs of 20 px in a 200 px box: 400 px of text and
      // 60 of gap, a 6.6 s scroll (under the 10 s cap, so at 70 px/s).
      await _pumpTicker(tester, _twenty);
      await tester.pump(); // the loop starts after the first frame
      expect(_offset(tester), 0);
      await _frames(tester, 900);
      expect(_offset(tester), 0, reason: 'the pause');
      await _frames(tester, 600);
      final moving = _offset(tester);
      expect(moving, lessThan(0));
      // About 70 px/s: 500 ms past the pause is about 35 px.
      expect(moving, inInclusiveRange(-45, -25));
      await _frames(tester, 500);
      expect(_offset(tester), lessThan(moving));
      // To the end of the loop: back at the start, pausing again.
      final state = tester.state(find.byType(TickerText));
      expect(state, isNotNull);
      var guard = 0;
      while (_offset(tester) != 0 && guard++ < 200) {
        await _frames(tester, 100);
      }
      expect(_offset(tester), 0);
      await _frames(tester, 800);
      expect(_offset(tester), 0, reason: 'the pause before the next loop');
      await _frames(tester, 500);
      expect(_offset(tester), lessThan(0), reason: 'and it scrolls again');
      // Two copies, three spaces apart: the end looks like the start.
      expect(find.text(_twenty), findsNWidgets(2));
    });

    testWidgets('text that fits does not move', (tester) async {
      await _pumpTicker(tester, 'Low Light');
      await _frames(tester, 3000);
      expect(_offset(tester), 0);
      expect(find.text('Low Light'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('under Reduce Motion long text ends in an ellipsis', (
      tester,
    ) async {
      await _pumpTicker(tester, _long, reduceMotion: true);
      await _frames(tester, 3000);
      final text = tester.widget<Text>(find.text(_long));
      expect(text.overflow, TextOverflow.ellipsis);
      expect(_offset(tester), 0);
    });
  });

  testWidgets("Now Playing's title, artist and album are tickers", (
    tester,
  ) async {
    addTearDown(() => debugDisableShadows = true);
    await pumpScreenCanvas(
      tester,
      designedStyles.values.first,
      TextTier.standard,
      const NowPlayingView(
        data: NowPlayingData(title: _long, artist: _long, album: _long),
      ),
    );
    expect(
      find.byWidgetPredicate((w) => w is TickerText && w.text == _long),
      findsNWidgets(3),
    );
    await tester.pump(); // the loops start after the first frame
    await _frames(tester, 1500);
    expect(_offset(tester), lessThan(0));
  });

  Future<void> pumpRows(WidgetTester tester, {bool reduce = false}) async {
    addTearDown(() => debugDisableShadows = true);
    await pumpScreenCanvas(
      tester,
      designedStyles.values.first,
      TextTier.standard,
      MediaQuery(
        data: MediaQueryData(disableAnimations: reduce),
        child: const Align(
          alignment: Alignment.topLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              NeupodRow(
                title: _long,
                subtitle: _long,
                selection: RowSelection.selected,
              ),
              NeupodRow(title: 'Other $_long', subtitle: 'Second $_long'),
            ],
          ),
        ),
      ),
    );
  }

  testWidgets("the focused row's two lines are tickers; the other rows keep "
      'their ellipsis', (tester) async {
    await pumpRows(tester);
    expect(
      find.byWidgetPredicate((w) => w is TickerText && w.text == _long),
      findsNWidgets(2),
    );
    for (final t in ['Other $_long', 'Second $_long']) {
      final text = tester.widget<Text>(find.text(t));
      expect(text.overflow, TextOverflow.ellipsis);
      expect(text.maxLines, 1);
    }
    await tester.pump();
    await _frames(tester, 1500);
    expect(_offset(tester), lessThan(0), reason: 'the focused row scrolls');
  });

  testWidgets('nothing is drawn while a ticker pauses: the screen settles', (
    tester,
  ) async {
    await pumpRows(tester);
    await tester.pump(); // the loop starts, with its pause
    expect(tester.binding.hasScheduledFrame, isFalse);
    // Through a whole scroll and into the next pause, the screen settles.
    await tester.pumpAndSettle();
    expect(_offset(tester), 0);
  });

  testWidgets('under Reduce Motion the focused row keeps its ellipsis too', (
    tester,
  ) async {
    await pumpRows(tester, reduce: true);
    await _frames(tester, 3000);
    expect(_offset(tester), 0);
    expect(find.text(_long), findsNWidgets(2));
    for (final t in tester.widgetList<Text>(find.text(_long))) {
      expect(t.overflow, TextOverflow.ellipsis);
    }
  });

  testWidgets('new text of the same width during the pause waits the whole '
      'pause again', (tester) async {
    await _pumpTicker(tester, _twenty);
    await tester.pump(); // the loop starts
    await _frames(tester, 800);
    // Same width in the test font (every glyph is as wide).
    await _pumpTicker(tester, 'Harbour Lights Again'.toUpperCase());
    await tester.pump(); // the new text's clock
    await _frames(tester, 900);
    expect(_offset(tester), 0, reason: 'a full second from the new text');
    await _frames(tester, 300);
    expect(_offset(tester), lessThan(0));
  });
}

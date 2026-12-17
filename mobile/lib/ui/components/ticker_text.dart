// SPDX-License-Identifier: MPL-2.0

/// One line of text that scrolls round when it is wider than its box: the
/// device's ticker (`ui_label_ticker()` in `app/ui/ui_frame.c`, used by Now
/// Playing's title, artist and album, `line_label()` in
/// `app/ui/ui_nowplaying.c`, and page 2's two header lines).
///
/// The firmware gives the label LVGL's `LV_LABEL_LONG_SCROLL_CIRCULAR` with
/// one shared animation template. Ported exactly (LVGL at the firmware's
/// submodule commit, `lv_label.c` `lv_label_refr_text`, `lv_anim.c`):
///
/// - Text that fits is drawn as is: no animation.
/// - Text that does not fit is drawn twice, the second copy three spaces
///   (`LV_LABEL_WAIT_CHAR_COUNT`) after the first, and moves left by the
///   text's width plus that gap, linearly (`lv_anim_path_linear`), so the end
///   looks the same as the start.
/// - It first waits [tickerPauseMs] (`TICKER_PAUSE_MS`, the template's
///   delay), then scrolls, then waits [tickerPauseMs] again (the repeat
///   delay) before every loop.
/// - The speed is `ticker_px_s`, `S15(35)` = 65 px/s in the 600x450 profile
///   the app draws, given to LVGL as `lv_anim_speed_clamped(65, 300, 10000)`:
///   LVGL keeps speeds in tens of px/s, `(65 + 5) / 10`, so the text moves at
///   [tickerSpeedTensPxS] x 10 = 70 px/s, and a loop takes between 300 ms and
///   10 s whatever its length (`lv_anim_resolve_speed`).
/// - New text keeps the running loop's time when that time is inside the new
///   scroll; otherwise (or during a pause) it starts again with the pause.
///
/// List rows keep their ellipsis (the specification's Browsing section and
/// PROGRESS: "ellipsis in lists; ticker for the focused title on Now
/// Playing"). Under Reduce Motion nothing scrolls: the text ends in an
/// ellipsis.
library;

import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:neupod/ui/components/neupod_screen.dart';

/// The pause before each loop (`TICKER_PAUSE_MS` in `ui_frame.c`).
const int tickerPauseMs = 1000;

/// `ticker_px_s` in the 600x450 profile: `S15(35)` (`ui_metrics_600.h`).
const int tickerPxPerSecond = 35 * 15 ~/ 8;

/// The speed as LVGL keeps it, in tens of px/s (`lv_anim_speed_clamped`).
const int tickerSpeedTensPxS = (tickerPxPerSecond + 5) ~/ 10;

/// The shortest and longest loop (`lv_anim_speed_clamped(..., 300, 10000)`,
/// kept in tens of ms).
const int tickerMinMs = (300 + 5) ~/ 10 * 10;

/// See [tickerMinMs].
const int tickerMaxMs = (10000 + 5) ~/ 10 * 10;

/// Spaces between the end of the text and its repeat
/// (`LV_LABEL_WAIT_CHAR_COUNT`, `app/ui/lv_conf.h`).
const int tickerGapChars = 3;

/// How long one scroll over [distance] px takes (`lv_anim_resolve_speed`).
int tickerScrollMs(int distance) =>
    (distance * 100 ~/ tickerSpeedTensPxS).clamp(tickerMinMs, tickerMaxMs);

/// The ticker's clock: LVGL's `act_time` for one label. Negative while
/// pausing; 0 to [duration] while scrolling.
class TickerClock {
  /// A loop over [distance] px, started now (with its first pause).
  TickerClock(this.distance)
    : duration = tickerScrollMs(distance),
      _act = -tickerPauseMs;

  /// How far one loop moves: the text's width plus the gap.
  final int distance;

  /// The scroll's length in ms.
  final int duration;

  int _act;

  /// LVGL's `act_time` now.
  int get act => _act;

  /// The text changed to one that scrolls [distance] px: LVGL keeps the
  /// running time when it is inside the new scroll, otherwise the new loop
  /// waits the pause first (`lv_label_refr_text`, `overwrite_anim_property`).
  TickerClock retext(int distance) {
    final next = TickerClock(distance);
    if (_act > 0 && _act < next.duration) next._act = _act;
    return next;
  }

  /// Moves the clock on by [ms] (`anim_timer`, `anim_completed_handler`):
  /// at the end of a scroll the next one waits the pause first.
  void advance(int ms) {
    _act += ms;
    while (_act >= duration) {
      _act = (_act - duration) - tickerPauseMs;
    }
  }

  /// The text's offset in px: 0 while pausing (the end of a loop looks the
  /// same as its start), then towards `-distance`
  /// (`lv_anim_path_linear`, `lv_map`, integer maths as in C).
  int get offset {
    if (_act <= 0) return 0;
    final step = _act * 1024 ~/ duration;
    return (step * -distance) >> 10;
  }
}

/// One line of [text] in [style] that ticks round when it does not fit.
class TickerText extends StatefulWidget {
  /// A ticker of [text].
  const TickerText(this.text, this.style, {super.key});

  /// The text.
  final String text;

  /// Its style.
  final TextStyle style;

  @override
  State<TickerText> createState() => _TickerTextState();
}

class _TickerTextState extends State<TickerText>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  TickerClock? _clock;
  String? _clockText;
  Duration _last = Duration.zero;
  int _offset = 0;

  /// The pause runs on a timer, not on frames: nothing is drawn while the
  /// text waits, as on the device, where only a moving label invalidates.
  Timer? _pause;

  @override
  void dispose() {
    _pause?.cancel();
    _ticker?.dispose();
    super.dispose();
  }

  void _onTick(Duration elapsed) {
    final clock = _clock;
    if (clock == null) return;
    final ms = (elapsed - _last).inMilliseconds;
    if (ms <= 0) return;
    _last += Duration(milliseconds: ms);
    clock.advance(ms);
    if (clock.offset != _offset) setState(() => _offset = clock.offset);
    if (clock.act < 0) _run(); // the scroll ended: the next pause
  }

  /// Runs [_clock]: a timer for a pause, the frame ticker for a scroll.
  void _run() {
    _pause?.cancel();
    _pause = null;
    final clock = _clock;
    if (clock == null) {
      if (_ticker?.isActive ?? false) _ticker!.stop();
      return;
    }
    if (clock.act < 0) {
      if (_ticker?.isActive ?? false) _ticker!.stop();
      final wait = -clock.act;
      _pause = Timer(Duration(milliseconds: wait), () {
        _pause = null;
        if (!mounted || _clock != clock) return;
        clock.advance(wait);
        _run();
      });
      return;
    }
    _ticker ??= createTicker(_onTick);
    if (!_ticker!.isActive) {
      _last = Duration.zero;
      _ticker!.start();
    }
  }

  /// Starts, keeps or stops the loop for [text], which scrolls [distance]
  /// px (null: it fits). New text goes through [TickerClock.retext], even of
  /// the same width: during a pause it waits the whole pause again, as
  /// LVGL's `overwrite_anim_property` does.
  void _sync(int? distance, String text) {
    if (distance == null) {
      _clock = null;
      _clockText = null;
      _offset = 0;
      _run();
      return;
    }
    final clock = _clock;
    if (clock != null && clock.distance == distance && _clockText == text) {
      return;
    }
    _clock = clock == null ? TickerClock(distance) : clock.retext(distance);
    _clockText = text;
    _offset = _clock!.offset;
    _run();
  }

  @override
  Widget build(BuildContext context) {
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return LayoutBuilder(
      builder: (context, c) {
        final scaler =
            MediaQuery.maybeTextScalerOf(context) ?? TextScaler.noScaling;
        // Measured in the style the Text draws with (merged with the
        // default text style), so the two agree.
        final style = DefaultTextStyle.of(context).style.merge(widget.style);
        final size = _measure(widget.text, style, scaler);
        final width = size.width;
        final fits = width <= c.maxWidth + 0.01 || !c.hasBoundedWidth;
        if (fits || reduce) {
          // Not during build: the ticker is changed after the frame.
          _schedule(null);
          return NeupodText(widget.text, widget.style);
        }
        final gap = _measure(' ', style, scaler).width.round() * tickerGapChars;
        final distance = width.ceil() + gap;
        _schedule(distance);
        final line = Text(
          widget.text,
          style: widget.style,
          maxLines: 1,
          softWrap: false,
        );
        return ClipRect(
          child: SizedBox(
            width: c.maxWidth,
            height: size.height,
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: 0,
              maxWidth: double.infinity,
              child: Transform.translate(
                offset: Offset(_offset.toDouble(), 0),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(width: width.ceil().toDouble(), child: line),
                    SizedBox(width: gap.toDouble()),
                    ExcludeSemantics(
                      child: SizedBox(
                        width: width.ceil().toDouble(),
                        child: line,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  int? _wanted;
  bool _queued = false;

  void _schedule(int? distance) {
    _wanted = distance;
    final same = distance == null
        ? _clock == null
        : _clock?.distance == distance && _clockText == widget.text;
    if (same || _queued) return;
    _queued = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (!mounted) return;
      setState(() => _sync(_wanted, widget.text));
    });
  }

  Size _measure(String text, TextStyle style, TextScaler scaler) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final size = painter.size;
    painter.dispose();
    return size;
  }
}

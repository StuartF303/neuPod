// SPDX-License-Identifier: MPL-2.0

/// A playlist's name, typed with the wheel: the device's text entry
/// (`WI_K_TEXT` in docs/ui-input.md, model `WheelTextEntry`), the letter
/// ring and the six mode chips, as Search and Custom mode's look names type.
/// The device names no playlists itself; this is the entry it offers for a
/// name (`.title = "Network name"` in docs/ui-input.md's example).
///
/// | | |
/// | --- | --- |
/// | wheel | turns the ring |
/// | centre | types the glyph |
/// | Previous, Next | along the mode chips |
/// | Menu | deletes one; on an empty field leaves, and nothing is saved |
/// | Menu held | clears the field |
/// | Play/Pause | done: saves the name and leaves |
///
/// A name the playlists refuse (empty, or another playlist's) stays on the
/// entry: the end haptic, and the reason in the status bar.
///
/// The length is the text entry's own limit (`WI_TEXT_MAX`, 64 bytes) until
/// the lead settles a rule for playlist names.
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/domain/playlists/playlist.dart';
import 'package:neupod/domain/text_entry/wheel_text_entry.dart' as entry;
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_parts.dart';
import 'package:neupod/ui/components/search_entry.dart';
import 'package:neupod/ui/components/small_parts.dart';
import 'package:neupod/ui/device/device_feedback.dart';
import 'package:neupod/ui/device/wheel_bus.dart';
import 'package:neupod/ui/screens/custom/name_screen.dart' show nameHint;
import 'package:neupod/ui/screens/custom/wheel_screen.dart';
import 'package:neupod/ui/screens/search/search_session.dart';
import 'package:neupod/ui/screens/shell/shell_frame.dart';
import 'package:neupod/ui/screens/shell/shell_state.dart';
import 'package:neupod/ui/screens/shell/status_message.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// The name entry.
class PlaylistNameScreen extends ConsumerStatefulWidget {
  /// An entry titled [title] starting from [initial]; Play/Pause gives the
  /// text to [onDone], and the screen goes when it answers
  /// [PlaylistStatus.ok] (after which [onSaved] is called).
  const PlaylistNameScreen({
    required this.title,
    required this.onDone,
    this.initial = '',
    this.onSaved,
    super.key,
  });

  final String title;
  final String initial;
  final Future<PlaylistStatus> Function(String name) onDone;
  final VoidCallback? onSaved;

  @override
  ConsumerState<PlaylistNameScreen> createState() => _PlaylistNameState();
}

class _PlaylistNameState extends ConsumerState<PlaylistNameScreen>
    with WheelScreenState<PlaylistNameScreen> {
  late final entry.WheelTextEntry _entry = entry.WheelTextEntry(
    initial: widget.initial,
    maxChars: entry.kTextMaxBytes,
  );
  int? _savedMenuHold;
  bool _claimed = false;
  bool _saving = false;

  List<String> get _ring {
    final n = _entry.stripLength();
    return [
      for (var o = -4; o <= 4; o++)
        if (n <= 1)
          (o == 0 ? _entry.stripKey(0).$2 : '')
        else
          _entry.stripKey(((_entry.sel + o) % n + n) % n).$2,
    ];
  }

  @override
  void becameTop() {
    if (_claimed) return;
    _claimed = true;
    _savedMenuHold = wheelBus.holdMs[WheelButton.menu];
    wheelBus.holdMs[WheelButton.menu] = entry.kClearHoldTime.inMilliseconds;
  }

  @override
  void leftTop() {
    if (!_claimed) return;
    _claimed = false;
    final saved = _savedMenuHold;
    if (saved == null) {
      wheelBus.holdMs.remove(WheelButton.menu);
    } else {
      wheelBus.holdMs[WheelButton.menu] = saved;
    }
  }

  @override
  void describe() {
    if (!mounted || !isTop) return;
    if (ref.read(shellProvider).panel != null) return;
    final glyph = _entry.stripKey(_entry.sel).$2;
    wheelBus.semantics.value = WheelSemantics(
      label: 'Letter ring',
      value:
          '${_entry.text.isEmpty ? 'empty' : _entry.text}, '
          '${SearchSession.chipLabel(_entry.chip)}, '
          '${glyph == ' ' ? 'space' : glyph}',
    );
  }

  void _changed() {
    setState(() {});
    describe();
  }

  @override
  bool onWheel(WheelEvent e) {
    final feedback = ref.read(deviceFeedbackProvider);
    switch (e) {
      case WheelStep(:final steps):
        _entry.event(entry.WheelEvent.scroll, steps);
        feedback.detent();
        _changed();
        return true;
      case WheelHoldStart(button: WheelButton.menu):
        _entry.clear();
        _changed();
        return true;
      case WheelPress(:final button):
        switch (button) {
          case WheelButton.centre:
            final before = _entry.text;
            _entry.event(entry.WheelEvent.select);
            if (_entry.text == before &&
                _entry.chars >= _entry.maxChars &&
                _entry.chip != entry.TextChip.delete) {
              feedback.endReached();
            }
            _changed();
            return true;
          case WheelButton.previous:
            _entry.event(entry.WheelEvent.left);
            _changed();
            return true;
          case WheelButton.next:
            _entry.event(entry.WheelEvent.right);
            _changed();
            return true;
          case WheelButton.menu:
            if (_entry.text.isEmpty) return false; // leaves, nothing saved
            _entry.event(entry.WheelEvent.menu);
            _changed();
            return true;
          case WheelButton.playPause:
            _done();
            return true;
        }
      case _:
        return true;
    }
  }

  Future<void> _done() async {
    if (_saving) return;
    _saving = true;
    final PlaylistStatus status;
    try {
      status = await widget.onDone(_entry.text);
    } finally {
      _saving = false;
    }
    if (!mounted) return;
    if (status == PlaylistStatus.ok) {
      ref.read(shellProvider.notifier).pop();
      widget.onSaved?.call();
      return;
    }
    ref.read(deviceFeedbackProvider).endReached();
    if (status == PlaylistStatus.error) {
      await ref
          .read(shellProvider.notifier)
          .showPanel(title: "Can't save", message: status.text);
    } else {
      ref.read(statusMessageProvider.notifier).say(status.text);
    }
  }

  void _chip(int i) {
    final all = _entry.chips();
    if (i < 0 || i >= all.length) return;
    _entry
      ..chip = all[i]
      ..sel = 0;
    _changed();
  }

  @override
  Widget build(BuildContext context) => ShellFrame(
    title: widget.title,
    body: Builder(
      builder: (context) {
        final k = NeupodTheme.of(context).tier.k;
        final chips = _entry.chips();
        return ListGround(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SearchFieldBox(text: _entry.text, glyph: false),
              const Spacer(),
              LetterRing(glyphs: _ring),
              ModeChips(
                labels: [for (final c in chips) SearchSession.chipLabel(c)],
                active: chips.indexOf(_entry.chip),
                onTap: _chip,
              ),
              SizedBox(height: 6 * k),
              const SearchHint(nameHint),
              SizedBox(height: 6 * k),
            ],
          ),
        );
      },
    ),
  );
}

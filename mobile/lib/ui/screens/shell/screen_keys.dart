// SPDX-License-Identifier: MPL-2.0

/// Lets a screen take some wheel events itself before the widget that owns
/// its wheel (a `NeupodList`) sees them, as a firmware screen's
/// `on_button` takes a key before its list does: the Albums list's Right,
/// which opens Cover Flow (`lib_button` in `app/ui/ui_library.c`).
///
/// [ScreenKeys] gives [child] a [ScreenScope] of its own, whose wheel
/// handler it calls for every event [onWheel] does not use, and whose
/// `isTop` follows the screen's.
library;

import 'package:flutter/widgets.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/screens/shell/screen_scope.dart';

/// [onWheel] first, then [child]'s own handler.
class ScreenKeys extends StatefulWidget {
  /// Takes what [onWheel] returns true for; the rest goes to [child].
  const ScreenKeys({required this.onWheel, required this.child, super.key});

  final WheelHandler onWheel;
  final Widget child;

  @override
  State<ScreenKeys> createState() => _ScreenKeysState();
}

class _ScreenKeysState extends State<ScreenKeys> {
  final ScreenHandle _inner = ScreenHandle();
  ScreenHandle? _outer;

  bool _wheel(WheelEvent e) {
    if (widget.onWheel(e)) return true;
    return _inner.wheel?.call(e) ?? false;
  }

  void _followTop() => _inner.isTop.value = _outer?.isTop.value ?? true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final outer = ScreenScope.maybeOf(context);
    if (outer != _outer) {
      _outer?.isTop.removeListener(_followTop);
      if (_outer?.wheel == _wheel) _outer?.wheel = null;
      _outer = outer;
      outer?.wheel = _wheel;
      outer?.isTop.addListener(_followTop);
      _followTop();
    }
  }

  @override
  void dispose() {
    _outer?.isTop.removeListener(_followTop);
    if (_outer?.wheel == _wheel) _outer?.wheel = null;
    _inner.isTop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      ScreenScope(handle: _inner, child: widget.child);
}

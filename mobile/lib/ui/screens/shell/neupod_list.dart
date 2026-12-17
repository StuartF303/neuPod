// SPDX-License-Identifier: MPL-2.0

/// The list every browsing screen is made of: rows of any height, one sliding
/// selection bar, the wheel, direct touch, the scroll bar and the fast-scroll
/// letter tile.
///
/// - **Wheel.** `WheelStep` moves the selection that many selectable rows
///   (the steps are already accelerated); Select activates; the detent haptic
///   plays for a step that moved, the end haptic once when pushed past an end.
///   Menu, Previous, Next and Play/Pause are left to the shell.
/// - **Bar.** Slides to an adjacent row in 80 ms; a move of more than three
///   rows jumps; nothing animates under Reduce Motion (device view section
///   5 and 9).
/// - **Window.** Whole rows only, as on the device: the list shows as many
///   whole rows as fit (7 one-line or 5 two-line at the standard tier), so a
///   partly visible row is never drawn.
/// - **Touch.** A tap selects the row and activates it, with
///   the pressed tint from touch-down; a drag scrolls and keeps the selection
///   on the nearest visible row.
/// - **Fast scroll.** `LetterJump`, the firmware's rule, shows the tile and
///   rail on long lists and hides them after 250 ms at rest with a 150 ms
///   fade.
/// - **Screen reader.** Each row is one element (`NeupodRow` does it); the
///   wheel's value is the selected row, `Albums, 4 of 7`.
/// - **Held Select** (owner decision 22). While the row on the bar has a
///   `menu` or an `onHold`, Select gets the firmware's hold time
///   (`UI_SELHOLD_MS`, 500 ms) on the wheel bus; on any other row it stays a
///   plain press. The hold opens the row menu (`RowMenu`) over the list: the
///   wheel moves its bar, Select chooses, Menu cancels; Play/Pause,
///   Previous and Next still reach the player. A choice that worked flashes
///   the row with a tick for [rowFlashHold].
///   The screen reader reaches the same menu through the row's `More
///   options` action.
/// - **Move mode** ([NeupodListController.startMove], or a `Move` choice):
///   the picked row is drawn lifted ([RowSelection.lifted]) and announced;
///   the wheel moves it among the movable rows next to it, Select drops it
///   (`onMove`), Menu puts it back. A drop the owner does not apply comes
///   back to the owner's order.
library;

import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:neupod/app/providers.dart';
import 'package:neupod/domain/wheel/firmware_constants.dart';
import 'package:neupod/domain/wheel/letter_jump.dart';
import 'package:neupod/domain/wheel/wheel_events.dart';
import 'package:neupod/ui/components/list_parts.dart';
import 'package:neupod/ui/components/list_row.dart';
import 'package:neupod/ui/components/row_menu.dart';
import 'package:neupod/ui/components/small_parts.dart';
import 'package:neupod/ui/device/device_feedback.dart';
import 'package:neupod/ui/device/wheel_bus.dart';
import 'package:neupod/ui/screens/shell/screen_scope.dart';
import 'package:neupod/ui/style/icons/neupod_glyphs.dart';
import 'package:neupod/ui/style/neupod_style.dart';

/// What a row's builder is told.
class ItemState {
  /// The state of one item.
  const ItemState({
    required this.selection,
    required this.pressed,
    required this.onTap,
    required this.position,
    this.moving = false,
    this.moreOptions,
  });

  /// [RowSelection.selected] on the selected row.
  final RowSelection selection;

  /// Under a finger.
  final bool pressed;

  /// Selects the row and activates it; give it to the row's `onTap`.
  final VoidCallback? onTap;

  /// `4 of 7` among the selectable rows, for the screen reader; null on a
  /// row that cannot be selected.
  final String? position;

  /// The row is picked up in move mode: the wheel moves it.
  final bool moving;

  /// Opens the row's menu: give it to the row's `moreOptions` (the screen
  /// reader's `More options` action). Null when the row has none.
  final VoidCallback? moreOptions;
}

/// One item of a [NeupodList]: a row, or a heading or header that the wheel
/// skips.
class NeupodListItem {
  /// An item of [height] design px drawn by [builder].
  const NeupodListItem({
    required this.height,
    required this.builder,
    this.selectable = true,
    this.twoLine = false,
    this.initial,
    this.label = '',
    this.onActivate,
    this.onHold,
    this.menu,
    this.movable = false,
    this.id,
  });

  /// A row of the list's text tier, from the common parts.
  factory NeupodListItem.row({
    required double height,
    required String title,
    String? subtitle,
    String? number,
    String? value,
    bool chevron = false,
    Widget Function(bool selected)? thumbnail,
    Widget? leading,
    bool tick = false,
    String? disabledReason,
    NeupodGlyph? reasonGlyph,
    int? rating,
    String? greyedAction,
    String? initial,
    VoidCallback? onActivate,
    VoidCallback? onHold,
    RowMenuSpec? menu,
    bool movable = false,
    Object? id,
  }) {
    // A greyed row is selectable, as on the device (`ui_list.c` never skips
    // a dim row), but Select on it opens nothing: its reason is already on
    // the row (the UI styles design moves the device's "Can't play" notice
    // there). The one exception is a row with a [greyedAction]: an iCloud
    // song not on the phone, where Select asks iOS to download it (owner
    // decision 7).
    final greyed = disabledReason != null;
    return NeupodListItem(
      id: id,
      height: height,
      twoLine: subtitle != null,
      initial: initial,
      label: [
        ?number,
        title,
        ?subtitle,
        ?value,
        if (tick) 'in use',
        if (greyed && disabledReason.isNotEmpty) disabledReason,
      ].join(', '),
      onActivate: greyed && greyedAction == null ? null : onActivate,
      onHold: onHold,
      menu: menu,
      movable: movable,
      builder: (context, s) => NeupodRow(
        title: title,
        subtitle: subtitle,
        number: number,
        value: value,
        chevron: chevron,
        thumbnail: thumbnail?.call(s.selection != RowSelection.none),
        leading: leading,
        tick: tick,
        disabledReason: disabledReason,
        reasonGlyph: reasonGlyph,
        rating: rating,
        action: greyedAction,
        selection: s.selection,
        pressed: s.pressed,
        position: s.position,
        paintsBar: false,
        onTap: s.onTap,
        moreOptions: s.moreOptions,
      ),
    );
  }

  final double height;
  final bool selectable;
  final bool twoLine;

  /// The first letter of the row's sort key, for the fast-scroll tile.
  final String? initial;

  /// What the screen reader's wheel says for this row.
  final String label;
  final VoidCallback? onActivate;

  /// Select held [uiSelHoldMs] on this row (`UI_SELHOLD_MS`, the hold with
  /// which the firmware's On-The-Go list takes a song off), when it has no
  /// [menu]. A short Select still activates.
  final VoidCallback? onHold;

  /// What a held Select opens over the list (owner decision 22): the row
  /// menu. A short Select still activates.
  final RowMenuSpec? menu;

  /// The row can be picked up in move mode
  /// ([NeupodListController.startMove]); it moves only among the movable
  /// rows next to it.
  final bool movable;

  final Widget Function(BuildContext context, ItemState state) builder;

  /// Whether a held Select does something on this row.
  bool get holds => selectable && (menu != null || onHold != null);

  /// What the row stands for (a song's id), or null. When the list's items
  /// change (a finished scan reloads it), the bar stays on the item with the
  /// same id, at the same place on the screen, rather than at the same
  /// index.
  final Object? id;
}

/// A band as an item: [child] is drawn at the item's height.
NeupodListItem bandItem({required double height, required Widget child}) =>
    NeupodListItem(height: height, selectable: false, builder: (_, _) => child);

/// How long a row's flash with a tick stays, confirming an action on it (UI
/// styles design, "Feedback: three places": success as a flash of the bar
/// with a tick). The design gives no time; this is the firmware's hold for
/// a passing confirmation (`HUD_HOLD_MS` in `app/ui/ui_strips.c`). Moving
/// the selection ends it at once.
const Duration rowFlashHold = Duration(milliseconds: 1200);

/// A row dropped in move mode.
@immutable
class NeupodMove {
  /// The item at [from] of the list's items went to [to] (as
  /// `list.insert(to, list.removeAt(from))` would put it).
  const NeupodMove({
    required this.from,
    required this.to,
    required this.id,
    required this.afterId,
  });

  /// Where it was, and where it went.
  final int from;
  final int to;

  /// The moved item's id.
  final Object? id;

  /// The id of the item now right above it, or null at the top: for Up
  /// Next, the entry to move it after (`QueueActions.move`), where null or
  /// the song playing means "plays next".
  final Object? afterId;

  @override
  String toString() => 'NeupodMove($from -> $to, $id after $afterId)';
}

/// Drives a [NeupodList] from outside: the row flash and move mode.
class NeupodListController {
  _NeupodListState? _state;

  /// Flashes item [index] with a tick ([rowFlashHold]).
  void flash(int index) => _state?._flashRow(index);

  /// Picks item [index] up (it must be `movable`): the wheel moves it among
  /// the movable rows next to it, Select drops it (the list's `onMove`),
  /// Menu puts it back.
  void startMove(int index) => _state?._startMove(index);

  /// A row is picked up.
  bool get moving => _state?._order != null && _state!._moving;

  /// The row menu is open.
  bool get menuOpen => _state?._menu.isOpen ?? false;
}

/// The list.
class NeupodList extends ConsumerStatefulWidget {
  /// A list of [items].
  const NeupodList({
    required this.items,
    this.initialSelection,
    this.onSelectionChanged,
    this.indexed = true,
    this.rightInset = 0,
    this.showScrollBar = true,
    this.controller,
    this.onMove,
    super.key,
  });

  final List<NeupodListItem> items;

  /// Flash and move mode from outside.
  final NeupodListController? controller;

  /// A picked-up row was dropped ([NeupodMove]: where it went, and the id
  /// of the row above it, the anchor `QueueActions.move(afterEntryId:)`
  /// takes). Called only when it moved. The owner rebuilds the list with
  /// the new order.
  ///
  /// The owner may answer later (a queue edit): the new order shows until
  /// it rebuilds the list, and comes back to the owner's own one if it has
  /// not by the frame after the answer (an ignored or failed move).
  final FutureOr<void> Function(NeupodMove move)? onMove;

  /// The item selected first; the first selectable one if null.
  final int? initialSelection;

  /// Called when the selection moves, with the item's index.
  final ValueChanged<int>? onSelectionChanged;

  /// Whether this list shows the fast-scroll tile and rail.
  final bool indexed;

  /// Space kept free at the right (a pane beside the list needs none).
  final double rightInset;

  /// Whether a list longer than its space draws the scroll bar. Custom mode's
  /// screens draw none (design owner decision 2); the wheel still moves them.
  final bool showScrollBar;

  @override
  ConsumerState<NeupodList> createState() => _NeupodListState();
}

class _NeupodListState extends ConsumerState<NeupodList>
    with SingleTickerProviderStateMixin {
  static const _slide = Duration(milliseconds: 80);

  late final WheelBus _bus = ref.read(wheelBusProvider);
  ScreenHandle? _handle;

  int _sel = -1;
  double _scroll = 0;
  bool _animate = false;
  int _pressed = -1;
  bool _atEnd = false;
  bool _placed = false;

  final LetterJump _jump = LetterJump();
  Ticker? _ticker;
  bool _tileOn = false;

  // Layout, rebuilt with the items.
  List<double> _tops = const [];
  double _total = 0;
  double _viewport = 0;

  /// The items as shown: [NeupodList.items], or their order while a row is
  /// being moved ([_order]).
  List<NeupodListItem> _items = const [];

  /// Move mode: the shown order, as indices into the widget's items; null
  /// when not moving. Kept after a drop until the owner rebuilds the list.
  List<int>? _order;
  bool _moving = false;

  /// Where the picked row was when it was picked up.
  int _moveFrom = -1;

  /// The row menu over the list, for the row at [_menuRow].
  late final RowMenuDriver _menu = RowMenuDriver(changed: _menuChanged);
  int _menuRow = -1;
  Object? _menuRowId;

  /// Counts drops and moves, so an owner's late answer to an old drop
  /// changes nothing.
  int _settling = 0;

  /// The row flashing with a tick, or -1.
  int _flash = -1;
  Timer? _flashTimer;

  /// The centre's hold time is ours on the wheel bus.
  bool _holdSet = false;

  void _showItems() {
    final order = _order;
    _items = order == null
        ? widget.items
        : [for (final i in order) widget.items[i]];
  }

  @override
  void initState() {
    super.initState();
    widget.controller?._state = this;
    _showItems();
    _sel = _firstSelectable(widget.initialSelection ?? 0);
    _layout();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final handle = ScreenScope.maybeOf(context);
    if (handle != _handle) {
      _handle?.isTop.removeListener(_describe);
      _handle?.isTop.removeListener(_onTopChanged);
      if (_handle?.wheel == _onWheel) _handle?.wheel = null;
      _handle = handle;
      handle?.wheel = _onWheel;
      handle?.isTop.addListener(_describe);
      handle?.isTop.addListener(_onTopChanged);
    }
    _scheduleDescribe();
    _syncHold();
  }

  @override
  void didUpdateWidget(NeupodList old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      if (old.controller?._state == this) old.controller?._state = null;
      widget.controller?._state = this;
    }
    final before = _items;
    final was = _sel >= 0 && _sel < before.length ? before[_sel].id : null;
    final flashId = _flash >= 0 && _flash < before.length
        ? before[_flash].id
        : null;
    if (!identical(old.items, widget.items)) {
      // New items: a drop is settled by them, and a row picked up from the
      // old ones is put back (its place may be gone); the menu goes with
      // the row it was about.
      _order = null;
      _moving = false;
      if (_menu.isOpen && !_menu.busy) _closeMenu();
    }
    _showItems();
    if (flashId != null) {
      _flash = _items.indexWhere((item) => item.id == flashId);
    } else if (_flash >= _items.length) {
      _flash = -1;
    }
    final oldTops = _tops;
    _layout();
    if (was != null && _sel < oldTops.length) {
      final i = _items.indexWhere((item) => item.id == was);
      if (i >= 0 && i != _sel) {
        _scroll += _tops[i] - oldTops[_sel];
        _sel = i;
        _animate = false;
        if (_placed) _scroll = _scrollFor(i, _scroll);
      }
    }
    if (_sel < 0 || _sel >= _items.length || !_items[_sel].selectable) {
      _sel = _firstSelectable(_sel < 0 ? 0 : _sel);
    }
    _scheduleDescribe();
    _syncHold();
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _flashTimer?.cancel();
    _handle?.isTop.removeListener(_describe);
    _handle?.isTop.removeListener(_onTopChanged);
    if (_handle?.wheel == _onWheel) _handle?.wheel = null;
    _dropHold();
    if (widget.controller?._state == this) widget.controller?._state = null;
    super.dispose();
  }

  // -- the hold, the row menu, move mode and the flash ----------------

  bool get _isTop => _handle?.isTop.value ?? true;

  void _onTopChanged() {
    if (!_isTop) {
      // Another screen came over this one: the menu goes, a picked-up row
      // goes back (nothing is applied unseen), and the hold is given back.
      if (_menu.isOpen) _closeMenu();
      if (_moving) _cancelMove();
    }
    _syncHold();
  }

  /// Select gets the firmware's hold time ([uiSelHoldMs]) while the row on
  /// the bar has something to do on a hold, and no hold anywhere else, so
  /// a press on any other row stays a plain press however long it is. Only
  /// the centre's entry is touched (Search holds Menu).
  void _syncHold() {
    final want =
        mounted &&
        _isTop &&
        !_menu.isOpen &&
        !_moving &&
        _sel >= 0 &&
        _sel < _items.length &&
        _items[_sel].holds;
    if (want) {
      _bus.holdMs[WheelButton.centre] = uiSelHoldMs;
      _holdSet = true;
    } else {
      _dropHold();
    }
  }

  void _dropHold() {
    if (!_holdSet) return;
    _holdSet = false;
    if (_bus.holdMs[WheelButton.centre] == uiSelHoldMs) {
      _bus.holdMs.remove(WheelButton.centre);
    }
  }

  /// Select was held on the row on the bar.
  Future<void> _hold() => _openMenuFor(_sel);

  /// Opens row [i]'s menu (a held Select on it, or the screen reader's
  /// `More options`), or runs its plain hold.
  Future<void> _openMenuFor(int i) async {
    if (_menu.isOpen || _moving) return;
    if (i < 0 || i >= _items.length) return;
    final item = _items[i];
    if (!item.holds) return;
    if (i != _sel) _select(i, animate: false);
    final menu = item.menu;
    if (menu == null) {
      item.onHold?.call();
      return;
    }
    _endFlash();
    _menuRow = i;
    _menuRowId = item.id;
    if (!await _menu.open(menu)) {
      _menuRow = -1;
      return;
    }
    if (!mounted) return;
    _atEnd = false;
    _syncHold();
    _describeMenu();
  }

  void _menuChanged() {
    if (!mounted) return;
    setState(() {});
    if (_menu.isOpen) {
      _describeMenu();
    } else {
      _scheduleDescribe();
    }
    _syncHold();
  }

  void _closeMenu() {
    _menu.close();
    _menuRow = -1;
  }

  bool _onMenuWheel(WheelEvent e) {
    final feedback = ref.read(deviceFeedbackProvider);
    return _menu.onWheel(
      e,
      detent: feedback.detent,
      endReached: feedback.endReached,
      chosen: _afterChoice,
    );
  }

  /// What a choice came to: a flash with a tick on the row if it worked, or
  /// the row picked up for a `Move`.
  void _afterChoice(RowMenuOutcome outcome) {
    if (!mounted) return;
    final row = _menuRow;
    final id = _menuRowId;
    _menuRow = -1;
    final at = id == null ? row : _items.indexWhere((item) => item.id == id);
    switch (outcome) {
      case RowMenuOutcome.worked:
        _flashRow(at);
      case RowMenuOutcome.move:
        _startMove(at);
      case RowMenuOutcome.failed || RowMenuOutcome.nothing:
        break;
    }
  }

  void _flashRow(int index) {
    if (!mounted || index < 0 || index >= _items.length) return;
    _flashTimer?.cancel();
    setState(() => _flash = index);
    _flashTimer = Timer(rowFlashHold, () {
      if (mounted) setState(() => _flash = -1);
    });
  }

  void _endFlash() {
    if (_flash < 0) return;
    _flashTimer?.cancel();
    _flash = -1;
  }

  void _startMove(int index) {
    if (!mounted || _moving || index < 0 || index >= _items.length) return;
    if (!_items[index].movable) return;
    // A drop still waiting for its owner: what is shown now is the owner's
    // list as it stands.
    if (_order != null) _settleOrder();
    _settling++;
    setState(() {
      _order = [for (var i = 0; i < widget.items.length; i++) i];
      _moving = true;
      _moveFrom = index;
      _atEnd = false;
      _endFlash();
      _showItems();
      _sel = index;
      _scroll = _scrollFor(index, _scroll);
    });
    _syncHold();
    _scheduleDescribe();
    _announce(
      'Moving ${_items[index].label}. Turn to move it, Select to drop it, '
      'Menu to put it back.',
    );
  }

  void _announce(String message) {
    if (!mounted) return;
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        message,
        TextDirection.ltr,
      ),
    );
  }

  /// Moves the picked row [steps] places among the movable rows next to it.
  void _moveRow(int steps) {
    final order = _order!;
    final dir = steps.sign;
    var at = _sel;
    for (var n = steps.abs(); n > 0; n--) {
      final next = at + dir;
      if (next < 0 || next >= order.length) break;
      if (!widget.items[order[next]].movable) break;
      final t = order[next];
      order[next] = order[at];
      order[at] = t;
      at = next;
    }
    final feedback = ref.read(deviceFeedbackProvider);
    if (at == _sel) {
      if (!_atEnd) feedback.endReached();
      _atEnd = true;
      return;
    }
    _atEnd = false;
    feedback.detent();
    final to = at;
    setState(() {
      _showItems();
      _layout();
      _sel = to;
      _animate = false;
      _scroll = _scrollFor(to, _scroll);
    });
    _scheduleDescribe();
  }

  void _drop() {
    final from = _moveFrom;
    final to = _sel;
    setState(() => _moving = false);
    _syncHold();
    final onMove = widget.onMove;
    if (from == to || onMove == null) {
      _settleOrder(select: from);
      _scheduleDescribe();
      return;
    }
    // The new order shows until the owner rebuilds the list with it. If it
    // has not by the frame after its answer (it ignored the move, the move
    // failed, or the queue did not change), the owner's order comes back,
    // so a dropped row never sticks where the owner did not put it.
    final token = ++_settling;
    _announce('Dropped');
    final drop = NeupodMove(
      from: from,
      to: to,
      id: _items[to].id,
      afterId: to > 0 ? _items[to - 1].id : null,
    );
    // A failed move (for a queue, an edit the engine kept refusing,
    // `QueueEditGaveUp`) says nothing: the firmware has no message for it,
    // and the owner's order comes back below.
    Future<void>.sync(() => onMove(drop))
        .catchError((Object e) {
          debugPrint('neupod: move not applied: $e');
        })
        .whenComplete(() {
          if (!mounted || token != _settling) return;
          SchedulerBinding.instance.scheduleFrame();
          SchedulerBinding.instance.addPostFrameCallback((_) {
            if (!mounted || token != _settling) return;
            if (_order != null && !_moving) _settleOrder(select: from);
          });
        });
    _scheduleDescribe();
  }

  /// Shows the owner's order again; [select] is the item to put the bar on.
  void _settleOrder({int? select}) {
    _order = null;
    if (!mounted) return;
    setState(() {
      _showItems();
      _layout();
      if (select != null && select >= 0 && select < _items.length) {
        _sel = select;
        _scroll = _scrollFor(select, _scroll);
      }
    });
    _syncHold();
  }

  void _cancelMove() {
    final from = _moveFrom;
    _moving = false;
    _settling++;
    _settleOrder(select: from);
    _scheduleDescribe();
  }

  bool _onMoveWheel(WheelEvent e) {
    switch (e) {
      case WheelStep(:final steps):
        _moveRow(steps);
        return true;
      case WheelPress(button: WheelButton.centre):
        _drop();
        return true;
      case WheelPress(button: WheelButton.menu):
        _cancelMove();
        return true;
      case WheelPress():
        return false;
      case _:
        return true;
    }
  }

  void _describeMenu() {
    if (!_menu.isOpen || !mounted || !_isTop) return;
    final d = _menu.describe();
    final playing = ref.read(playerStateProvider).value?.playWhenReady ?? false;
    _bus.semantics.value = WheelSemantics(
      label: d.label,
      value: d.value,
      increasedValue: d.increased,
      decreasedValue: d.decreased,
      playing: playing,
    );
  }

  // -- layout ---------------------------------------------------------

  void _layout() {
    final tops = List<double>.filled(_items.length, 0);
    var y = 0.0;
    for (var i = 0; i < _items.length; i++) {
      tops[i] = y;
      y += _items[i].height;
    }
    _tops = tops;
    _total = y;
  }

  int _firstSelectable(int from) {
    if (_items.isEmpty) return -1;
    for (var i = from.clamp(0, _items.length); i < _items.length; i++) {
      if (_items[i].selectable) return i;
    }
    for (var i = (from - 1).clamp(0, _items.length - 1); i >= 0; i--) {
      if (_items[i].selectable) return i;
    }
    return -1;
  }

  int get _selectableCount => _items.where((i) => i.selectable).length;

  int _ordinal(int index) {
    var n = 0;
    for (var i = 0; i <= index; i++) {
      if (_items[i].selectable) n++;
    }
    return n;
  }

  /// The index of the item at design-px [y] (clamped).
  int _indexAt(double y) {
    if (_items.isEmpty) return 0;
    var lo = 0;
    var hi = _items.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (_tops[mid] <= y) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  /// The height of the whole rows that fit in the viewport from [scroll].
  double _windowAt(double scroll) {
    if (_items.isEmpty || _viewport <= 0) return _viewport;
    final first = _indexAt(scroll + 0.5);
    if ((scroll - _tops[first]).abs() > 0.5) return _viewport; // mid-drag
    var sum = 0.0;
    for (var i = first; i < _items.length; i++) {
      if (sum + _items[i].height > _viewport + 0.01) break;
      sum += _items[i].height;
    }
    return sum == 0 ? _viewport : sum;
  }

  /// The scroll position that shows item [i], moving as little as the device
  /// does: up to the heading above it, or down to end the window on it.
  double _scrollFor(int i, double current) {
    var run = i;
    while (run > 0 && !_items[run - 1].selectable) {
      run--;
    }
    final runTop = _tops[run];
    if (runTop < current - 0.5) return runTop;
    final bottom = _tops[i] + _items[i].height;
    if (bottom <= current + _windowAt(current) + 0.5) return current;
    var j = i;
    var sum = _items[i].height;
    while (j > 0 && sum + _items[j - 1].height <= _viewport + 0.01) {
      j--;
      sum += _items[j].height;
    }
    return _tops[j];
  }

  // -- selection ------------------------------------------------------

  /// Moves [steps] selectable rows, skipping the rest.
  void _move(int steps) {
    if (_sel < 0 || steps == 0) return;
    var to = _sel;
    final dir = steps > 0 ? 1 : -1;
    var left = steps.abs();
    var i = _sel;
    while (left > 0) {
      i += dir;
      if (i < 0 || i >= _items.length) break;
      if (_items[i].selectable) {
        to = i;
        left--;
      }
    }
    final feedback = ref.read(deviceFeedbackProvider);
    if (to == _sel) {
      if (!_atEnd) feedback.endReached();
      _atEnd = true;
      return;
    }
    _atEnd = false;
    feedback.detent();
    // The jump rule counts the rows the bar crosses, headings included.
    _select(to, animate: (to - _sel).abs() <= 3);

    if (widget.indexed) {
      final now = ref.read(wheelClockProvider)();
      _jump.scroll(steps, now, _items[to].initial ?? '#');
      if (_jump.active) {
        _tileOn = true;
        _startTicker();
      }
    }
  }

  void _select(int to, {required bool animate}) {
    setState(() {
      _endFlash();
      _sel = to;
      _animate = animate && !_reduceMotion;
      _scroll = _scrollFor(to, _scroll);
    });
    widget.onSelectionChanged?.call(to);
    _scheduleDescribe();
    _syncHold();
  }

  bool get _reduceMotion => MediaQuery.disableAnimationsOf(context);

  void _activate(int i) {
    if (i < 0 || i >= _items.length) return;
    _items[i].onActivate?.call();
  }

  bool _onWheel(WheelEvent e) {
    if (_menu.isOpen) return _onMenuWheel(e);
    if (_moving) return _onMoveWheel(e);
    switch (e) {
      case WheelStep(:final steps):
        _move(steps);
        return true;
      case WheelPress(button: WheelButton.centre):
        _activate(_sel);
        return true;
      case WheelHoldStart(button: WheelButton.centre):
        unawaited(_hold());
        return true;
      case _:
        return false;
    }
  }

  void _tap(int i) {
    if (_menu.isOpen || _moving) return;
    if (!_items[i].selectable) return;
    if (i != _sel) _select(i, animate: false);
    _activate(i);
  }

  // -- touch ----------------------------------------------------------

  void _drag(double dy) {
    if (_menu.isOpen || _moving) return;
    final max = (_total - _viewport).clamp(0.0, double.infinity);
    final next = (_scroll - dy).clamp(0.0, max);
    if (next == _scroll) return;
    setState(() {
      _animate = false;
      _scroll = next;
      // Keep the selection on the nearest row that is in view.
      final win = _windowAt(_scroll);
      final lo = _scroll;
      final hi = _scroll + win;
      if (_sel >= 0) {
        final top = _tops[_sel];
        final bottom = top + _items[_sel].height;
        if (top < lo - 0.5 || bottom > hi + 0.5) {
          final target = top < lo ? lo : hi - 1;
          final from = _indexAt(target);
          final near = _nearestSelectable(from, towardsEnd: top >= lo);
          if (near >= 0) {
            _endFlash();
            _sel = near;
            widget.onSelectionChanged?.call(near);
          }
        }
      }
    });
    _scheduleDescribe();
    _syncHold();
  }

  int _nearestSelectable(int from, {required bool towardsEnd}) {
    final step = towardsEnd ? -1 : 1;
    // Prefer the row inside the window nearest the one that left.
    for (var i = from; i >= 0 && i < _items.length; i += step) {
      if (_items[i].selectable) return i;
    }
    for (var i = from; i >= 0 && i < _items.length; i -= step) {
      if (_items[i].selectable) return i;
    }
    return -1;
  }

  // -- the letter tile ------------------------------------------------

  void _startTicker() {
    _ticker ??= createTicker((_) {
      _jump.tick(ref.read(wheelClockProvider)());
      if (!_jump.active) {
        _ticker?.stop();
        if (mounted) setState(() => _tileOn = false);
      }
    });
    if (!_ticker!.isActive) _ticker!.start();
  }

  // -- the screen reader's wheel --------------------------------------

  bool _describeQueued = false;

  void _scheduleDescribe() {
    if (_describeQueued) return;
    _describeQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _describeQueued = false;
      if (mounted) _describe();
    });
  }

  void _describe() {
    if (!mounted) return;
    if (_handle != null && !_handle!.isTop.value) return;
    if (_menu.isOpen) return _describeMenu();
    final n = _selectableCount;
    String say(int i) => '${_items[i].label}, ${_ordinal(i)} of $n';
    int neighbour(int dir) {
      for (var i = _sel + dir; i >= 0 && i < _items.length; i += dir) {
        if (_items[i].selectable) return i;
      }
      return -1;
    }

    final next = _sel < 0 ? -1 : neighbour(1);
    final prev = _sel < 0 ? -1 : neighbour(-1);
    final playing = ref.read(playerStateProvider).value?.playWhenReady ?? false;
    _bus.semantics.value = WheelSemantics(
      label: _moving ? 'Moving' : 'Click wheel',
      value: _sel < 0 ? '' : say(_sel),
      increasedValue: next < 0 ? '' : say(next),
      decreasedValue: prev < 0 ? '' : say(prev),
      playing: playing,
    );
  }

  // -- build ----------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // Play/Pause on the wheel reads Play or Pause by the player's state.
    ref.listen(playerStateProvider, (_, _) => _scheduleDescribe());
    final style = NeupodTheme.of(context).style;
    if (_items.isEmpty) return _emptyRow(context);
    final reduce = _reduceMotion;
    final dur = _animate && !reduce ? _slide : Duration.zero;
    final n = _selectableCount;

    return LayoutBuilder(
      builder: (context, c) {
        _viewport = c.maxHeight;
        if (!_placed && _sel >= 0) {
          _placed = true;
          _scroll = _scrollFor(_sel, 0);
        }
        final overflow = widget.showScrollBar && _total > _viewport + 0.5;
        final window = _windowAt(_scroll);
        final barWidth = style.scrollBar.width;
        final selectedItem = _sel >= 0 ? _items[_sel] : null;

        // The rows near the window (a few more each side, so a slide in
        // progress still has its rows).
        final first = (_indexAt(_scroll) - 4).clamp(0, _items.length);
        final last = (_indexAt(_scroll + window) + 4).clamp(0, _items.length);

        final rows = <Widget>[
          if (selectedItem != null)
            AnimatedPositioned(
              key: const ValueKey('bar'),
              duration: dur,
              curve: Curves.easeOut,
              left: 0,
              right: 0,
              top: _tops[_sel],
              height: selectedItem.height,
              child: SelectionBar(
                twoLine: selectedItem.twoLine,
                flash: _flash == _sel || _moving,
              ),
            ),
          for (var i = first; i < last; i++)
            Positioned(
              key: ValueKey(i),
              left: 0,
              right: 0,
              top: _tops[i],
              height: _items[i].height,
              child: _buildItem(context, i, n),
            ),
        ];

        final content = ClipRect(
          child: SizedBox(
            height: window,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onVerticalDragStart: (_) => setState(() => _pressed = -1),
              onVerticalDragUpdate: (d) => _drag(d.delta.dy),
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  AnimatedPositioned(
                    duration: dur,
                    curve: Curves.easeOut,
                    left: 0,
                    right: 0,
                    top: -_scroll,
                    height: _total,
                    child: Stack(clipBehavior: Clip.none, children: rows),
                  ),
                ],
              ),
            ),
          ),
        );

        final rail = widget.indexed ? _rail(selectedItem) : null;
        return Stack(
          children: [
            Positioned.fill(
              child: Padding(
                padding: EdgeInsets.only(
                  right: widget.rightInset + (overflow ? barWidth : 0),
                ),
                child: Align(alignment: Alignment.topCenter, child: content),
              ),
            ),
            if (overflow)
              Positioned(
                right: widget.rightInset,
                top: 0,
                bottom: 0,
                child: NeupodScrollBar(
                  visible: window / _total,
                  position: _total - window <= 0
                      ? 0
                      : (_scroll / (_total - window)).clamp(0.0, 1.0),
                ),
              ),
            if (rail != null)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: _tileOn ? 1 : 0,
                    // A move during the fade shows it at full strength at
                    // once; the fade itself is the rail's 150 ms ease-in.
                    duration: _tileOn ? Duration.zero : _fade,
                    curve: Curves.easeIn,
                    child: rail,
                  ),
                ),
              ),
            if (_menu.isOpen)
              Positioned.fill(
                child: RowMenu(
                  spec: _menu.spec!,
                  selected: _menu.selected,
                  onTap: (i) {
                    _menu.select(i);
                    unawaited(_menu.choose(i).then(_afterChoice));
                  },
                  onCancel: _closeMenu,
                ),
              ),
          ],
        );
      },
    );
  }

  /// An empty list shows one greyed row, as the firmware does ("None yet").
  Widget _emptyRow(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: SizedBox(
      height: NeupodTheme.of(context).tier.rowHeight,
      child: const NeupodRow(
        title: 'None yet',
        disabledReason: '',
        paintsBar: false,
      ),
    ),
  );

  static const _fade = Duration(milliseconds: 150);

  Widget _buildItem(BuildContext context, int i, int selectableCount) {
    final item = _items[i];
    final selected = i == _sel;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: item.selectable
          ? (_) => setState(() => _pressed = i)
          : null,
      onPointerUp: (_) {
        if (_pressed == i) setState(() => _pressed = -1);
      },
      onPointerCancel: (_) {
        if (_pressed == i) setState(() => _pressed = -1);
      },
      child: item.builder(
        context,
        ItemState(
          selection: !selected
              ? RowSelection.none
              : _moving
              ? RowSelection.lifted
              : (_flash == i ? RowSelection.flash : RowSelection.selected),
          moving: _moving && selected,
          moreOptions: item.menu != null && item.selectable
              ? () => unawaited(_openMenuFor(i))
              : null,
          pressed: _pressed == i,
          onTap: item.selectable ? () => _tap(i) : null,
          position: item.selectable
              ? '${_ordinal(i)} of $selectableCount'
              : null,
        ),
      ),
    );
  }

  Widget? _rail(NeupodListItem? selected) {
    final letter = LetterJump.normaliseInitial(_jump.letter);
    return FastScrollIndex(letter: letter, rail: railFor(letter));
  }

  /// The rail's letters: every second letter, with the current one in its
  /// place (as drawn, `A C E G H K M O Q S U W Y`).
  static String railFor(String letter) {
    const base = 'ACEGIKMOQSUWY';
    if (letter == '#') return '#$base';
    if (base.contains(letter)) return base;
    final code = letter.codeUnitAt(0);
    final out = StringBuffer();
    var placed = false;
    for (final c in base.codeUnits) {
      if (c == code + 1) continue; // the next letter makes room
      if (!placed && c > code) {
        out.writeCharCode(code);
        placed = true;
      }
      out.writeCharCode(c);
    }
    if (!placed) out.writeCharCode(code);
    return out.toString();
  }
}

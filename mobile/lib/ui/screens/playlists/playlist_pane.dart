// SPDX-License-Identifier: MPL-2.0

/// The full-pane layout of an empty list, as the device's (`ui_pane.c`, used
/// by `pv_pane` in `app/ui/ui_playlists.c`): a heading, up to two lines under
/// it, and the keys at the bottom (`Menu: back`).
library;

import 'package:flutter/widgets.dart';
import 'package:neupod/ui/style/neupod_style.dart';
import 'package:neupod/ui/style/neupod_type.dart';

/// The pane.
class PlaylistPane extends StatelessWidget {
  /// A pane saying [heading], then [lines], with [keys] at the bottom.
  const PlaylistPane({
    required this.heading,
    this.lines = const [],
    this.keys,
    super.key,
  });

  final String heading;
  final List<String> lines;
  final String? keys;

  @override
  Widget build(BuildContext context) {
    final theme = NeupodTheme.of(context);
    final type = NeupodType(theme.tier);
    final tokens = theme.style.tokens;
    final pad = 24 * theme.tier.k;
    return Semantics(
      container: true,
      label: [heading, ...lines].join(' '),
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (context, c) => Padding(
            padding: EdgeInsets.fromLTRB(pad, 0, pad, pad),
            child: Column(
              children: [
                SizedBox(height: c.maxHeight * 0.22),
                Text(
                  heading,
                  textAlign: TextAlign.center,
                  style: type.body(tokens.ink),
                ),
                SizedBox(height: 8 * theme.tier.k),
                for (final l in lines)
                  Text(
                    l,
                    textAlign: TextAlign.center,
                    style: type.small(tokens.ink2),
                  ),
                const Spacer(),
                if (keys != null)
                  Text(
                    keys!,
                    textAlign: TextAlign.center,
                    style: type.small(tokens.ink3),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

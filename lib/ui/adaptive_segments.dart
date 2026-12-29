import 'dart:math';

import 'package:flutter/material.dart';

/// A segmented button that keeps its words whole however large the text is.
/// Its [label] goes beside it if there is room and above it if not, and the
/// choices are stacked when they don't fit side by side.
class AdaptiveSegments<T> extends StatelessWidget {
  const AdaptiveSegments({super.key, this.label, required this.choices, required this.selected, required this.onChanged});

  final String? label;
  final Map<T, String> choices;
  final T selected;
  final ValueChanged<T>? onChanged;

  static const _labelGap = 16.0;

  /// The most a segment adds around its words: tick, gap, padding and border.
  /// Flutter shrinks the padding as text grows, so this is never too little.
  static const _segmentExtras = 56.0;

  @override
  Widget build(BuildContext context) {
    final label = this.label;
    final words = Theme.of(context).textTheme.labelLarge;
    final segmentsWidth =
        choices.values.map((c) => _textWidth(context, c, words) + _segmentExtras).reduce(max) * choices.length;
    final labelWidth = label == null ? 0.0 : _textWidth(context, label, null) + _labelGap;

    return LayoutBuilder(builder: (context, constraints) {
      final sideBySide = segmentsWidth <= constraints.maxWidth;
      final button = SegmentedButton<T>(
        direction: sideBySide ? Axis.horizontal : Axis.vertical,
        // The usual fully rounded ends are far too round for a tall stack.
        style: sideBySide
            ? null
            : SegmentedButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
        segments: [
          for (final MapEntry(:key, :value) in choices.entries) ButtonSegment(value: key, label: Text(value)),
        ],
        selected: {selected},
        onSelectionChanged: onChanged == null ? null : (v) => onChanged!(v.first),
      );
      if (label != null && labelWidth + segmentsWidth <= constraints.maxWidth) {
        return Row(children: [Text(label), const SizedBox(width: _labelGap), Expanded(child: button)]);
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (label != null) ...[Text(label), const SizedBox(height: 8)],
          button,
        ],
      );
    });
  }

  /// How wide [text] is on one line, as a [Text] here would show it.
  static double _textWidth(BuildContext context, String text, TextStyle? style) {
    var shown = DefaultTextStyle.of(context).style.merge(style);
    if (MediaQuery.boldTextOf(context)) shown = shown.merge(const TextStyle(fontWeight: FontWeight.bold));
    final painter = TextPainter(
      text: TextSpan(text: text, style: shown),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }
}

import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../core/time_format.dart';
import '../services/waveform.dart';

/// Which edge of which part is being dragged.
class _EdgeDrag {
  _EdgeDrag(this.segment, this.isStart);
  final Segment segment;
  final bool isStart;
}

/// Zoomable waveform with the marked parts shaded on top.
///
/// Tap to seek, drag the background to scroll, drag a part's edge to move
/// it, pinch / ctrl+scroll to zoom.
class WaveformView extends StatefulWidget {
  const WaveformView({
    super.key,
    required this.waveform,
    required this.duration,
    required this.position,
    required this.segments,
    required this.pendingStart,
    required this.selectedId,
    required this.onSeek,
    required this.onSegmentEdited,
    required this.onEditEnd,
    required this.follow,
    this.onEditStart,
  });

  final Waveform? waveform;
  final double duration;
  final ValueNotifier<double> position;
  final List<Segment> segments;
  final double? pendingStart;
  final String? selectedId;
  final ValueChanged<double> onSeek;
  final VoidCallback onSegmentEdited;

  /// Called once per drag of a part's edge, just before the first change, so
  /// the state before it can be kept for undo.
  final VoidCallback? onEditStart;

  /// Called when a drag that changed a part ends.
  final VoidCallback onEditEnd;

  /// Keep the playhead in view while playing (until the user scrolls away).
  final bool follow;

  @override
  State<WaveformView> createState() => WaveformViewState();
}

class WaveformViewState extends State<WaveformView> {
  double viewStart = 0;
  double viewSeconds = 60;
  _EdgeDrag? _drag;
  bool _dragChanged = false;

  /// Where the last pointer went down. The scale gesture only starts once the
  /// finger has moved past the touch slop (36 px), too far from the edge it
  /// started on, so edges are picked from here instead.
  double? _downX;
  bool _panning = false;
  double _scaleStartSeconds = 60;
  double _scaleFocusTime = 0;

  /// True once the user scrolls the view themselves. Auto-follow stays off
  /// until they tap "Back to playhead" or jump somewhere.
  bool detached = false;

  double get _maxView => max(5, widget.duration);

  @override
  void initState() {
    super.initState();
    viewSeconds = min(60, _maxView);
    widget.position.addListener(_onPosition);
  }

  @override
  void didUpdateWidget(WaveformView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget;
    if (old.position != widget.position) {
      old.position.removeListener(_onPosition);
      widget.position.addListener(_onPosition);
    }
    if (old.duration != widget.duration) viewSeconds = min(viewSeconds, _maxView);
  }

  @override
  void dispose() {
    widget.position.removeListener(_onPosition);
    super.dispose();
  }

  void _onPosition() {
    if (!widget.follow || detached || _panning || _drag != null) return;
    final pos = widget.position.value;
    if (pos < viewStart || pos > viewStart + viewSeconds * 0.92) {
      setState(() => viewStart = _clampStart(pos - viewSeconds * 0.1));
    }
  }

  double _clampStart(double s) => s.clamp(0, max(0, widget.duration - viewSeconds)).toDouble();

  /// Scrolls by the user: stops following the playhead.
  void _scrollTo(double start) => setState(() {
        viewStart = _clampStart(start);
        detached = true;
      });

  /// Turns auto-follow back on and brings the playhead into view.
  void followPlayhead() {
    final pos = widget.position.value;
    setState(() {
      detached = false;
      if (pos < viewStart || pos > viewStart + viewSeconds * 0.92) viewStart = _clampStart(pos - viewSeconds * 0.2);
    });
  }

  void zoom(double factor, {double? around}) {
    // Zoom around the playhead, or the middle of the view if scrolled away.
    final focus = around ?? (detached ? viewStart + viewSeconds / 2 : widget.position.value);
    final rel = viewSeconds == 0 ? 0.5 : ((focus - viewStart) / viewSeconds).clamp(0.0, 1.0);
    setState(() {
      viewSeconds = (viewSeconds * factor).clamp(5.0, _maxView).toDouble();
      viewStart = _clampStart(focus - rel * viewSeconds);
    });
  }

  void showTime(double t) => setState(() => viewStart = _clampStart(t - viewSeconds * 0.2));

  double _timeAt(double x, double width) => (viewStart + x / width * viewSeconds).clamp(0, widget.duration).toDouble();

  _EdgeDrag? _edgeAt(double x, double width) {
    const grab = 14.0;
    _EdgeDrag? best;
    var bestDist = grab;
    for (final s in widget.segments) {
      for (final isStart in [true, false]) {
        final t = isStart ? s.start : s.end;
        final ex = (t - viewStart) / viewSeconds * width;
        final d = (ex - x).abs();
        if (d < bestDist) {
          bestDist = d;
          best = _EdgeDrag(s, isStart);
        }
      }
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // Parts are edited in place, so their values (not the list) say whether
    // they changed.
    final signature = Object.hashAll([for (final s in widget.segments) Object.hash(s.id, s.start, s.end)]);
    final view = LayoutBuilder(builder: (context, c) {
      final width = c.maxWidth;
      return Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child: Listener(
                    onPointerDown: (e) => _downX = e.localPosition.dx,
                    onPointerSignal: (e) {
                      if (e is! PointerScrollEvent) return;
                      // Claimed, so that nothing around the waveform scrolls too.
                      GestureBinding.instance.pointerSignalResolver.register(e, (_) {
                        final keys = HardwareKeyboard.instance;
                        if (keys.isControlPressed || keys.isMetaPressed) {
                          zoom(e.scrollDelta.dy > 0 ? 1.25 : 0.8, around: _timeAt(e.localPosition.dx, width));
                        } else {
                          final d = e.scrollDelta.dx.abs() > e.scrollDelta.dy.abs() ? e.scrollDelta.dx : e.scrollDelta.dy;
                          _scrollTo(viewStart + d / width * viewSeconds);
                        }
                      });
                    },
                    child: MouseRegion(
                      cursor: SystemMouseCursors.precise,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (d) => widget.onSeek(_timeAt(d.localPosition.dx, width)),
                        onScaleStart: (d) {
                          _scaleStartSeconds = viewSeconds;
                          _scaleFocusTime = _timeAt(d.localFocalPoint.dx, width);
                          if (d.pointerCount == 1) {
                            _drag = _edgeAt(_downX ?? d.localFocalPoint.dx, width);
                            _dragChanged = false;
                            _panning = _drag == null;
                          }
                        },
                        onScaleUpdate: (d) {
                          if (d.pointerCount > 1 && d.scale != 1) {
                            _drag = null;
                            final rel = ((_scaleFocusTime - viewStart) / viewSeconds).clamp(0.0, 1.0);
                            setState(() {
                              viewSeconds = (_scaleStartSeconds / d.scale).clamp(5.0, _maxView).toDouble();
                              viewStart = _clampStart(_scaleFocusTime - rel * viewSeconds);
                            });
                            return;
                          }
                          final drag = _drag;
                          if (drag != null) {
                            final t = _timeAt(d.localFocalPoint.dx, width);
                            final s = drag.segment;
                            if (!_dragChanged) {
                              _dragChanged = true;
                              widget.onEditStart?.call();
                            }
                            setState(() {
                              if (drag.isStart) {
                                s.start = min(t, s.end - 0.2);
                              } else {
                                s.end = max(t, s.start + 0.2);
                              }
                            });
                            widget.onSegmentEdited();
                          } else if (_panning && d.focalPointDelta.dx != 0) {
                            _scrollTo(viewStart - d.focalPointDelta.dx / width * viewSeconds);
                          }
                        },
                        onScaleEnd: (_) {
                          if (_drag != null && _dragChanged) widget.onEditEnd();
                          _drag = null;
                          _dragChanged = false;
                          _panning = false;
                        },
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            // Waveform, parts and ticks only repaint when one
                            // of them changes, never as the playhead moves.
                            RepaintBoundary(
                              child: CustomPaint(
                                size: Size.infinite,
                                painter: _WavePainter(
                                  waveform: widget.waveform,
                                  viewStart: viewStart,
                                  viewSeconds: viewSeconds,
                                  segments: widget.segments,
                                  segmentsSignature: signature,
                                  selectedId: widget.selectedId,
                                  scheme: scheme,
                                ),
                              ),
                            ),
                            RepaintBoundary(
                              child: ValueListenableBuilder<double>(
                                valueListenable: widget.position,
                                builder: (context, pos, _) => CustomPaint(
                                  size: Size.infinite,
                                  painter: _PlayheadPainter(
                                    viewStart: viewStart,
                                    viewSeconds: viewSeconds,
                                    position: pos,
                                    pendingStart: widget.pendingStart,
                                    scheme: scheme,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (detached)
                  Positioned(
                    top: 6,
                    right: 6,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      onPressed: followPlayhead,
                      icon: const Icon(Icons.my_location, size: 18),
                      label: const Text('Back to playhead'),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 22,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (d) => _scrollTo(d.localPosition.dx / width * widget.duration - viewSeconds * 0.2),
              onHorizontalDragUpdate: (d) => _scrollTo(d.localPosition.dx / width * widget.duration - viewSeconds / 2),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  RepaintBoundary(
                    child: CustomPaint(
                      size: Size.infinite,
                      painter: _OverviewPainter(
                        waveform: widget.waveform,
                        duration: widget.duration,
                        viewStart: viewStart,
                        viewSeconds: viewSeconds,
                        segments: widget.segments,
                        segmentsSignature: signature,
                        scheme: scheme,
                      ),
                    ),
                  ),
                  RepaintBoundary(
                    child: ValueListenableBuilder<double>(
                      valueListenable: widget.position,
                      builder: (context, pos, _) => CustomPaint(
                        size: Size.infinite,
                        painter: _OverviewPlayheadPainter(duration: widget.duration, position: pos, scheme: scheme),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    });
    // Time runs left to right whatever the direction of the text around it.
    return Directionality(textDirection: TextDirection.ltr, child: view);
  }
}

/// The waveform, the marked parts and the time ticks. Doesn't depend on the
/// playhead, so it isn't repainted while playing.
class _WavePainter extends CustomPainter {
  _WavePainter({
    required this.waveform,
    required this.viewStart,
    required this.viewSeconds,
    required this.segments,
    required this.segmentsSignature,
    required this.selectedId,
    required this.scheme,
  });

  final Waveform? waveform;
  final double viewStart, viewSeconds;
  final List<Segment> segments;
  final int segmentsSignature;
  final String? selectedId;
  final ColorScheme scheme;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final rr = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12));
    canvas.drawRRect(rr, Paint()..color = scheme.surfaceContainerHighest.withValues(alpha: 0.6));
    canvas.save();
    canvas.clipRRect(rr);

    double x(double t) => (t - viewStart) / viewSeconds * w;

    // Marked parts.
    for (var i = 0; i < segments.length; i++) {
      final s = segments[i];
      final l = x(s.start), r = x(s.end);
      if (r < 0 || l > w) continue;
      final selected = s.id == selectedId;
      canvas.drawRect(Rect.fromLTRB(l, 0, r, h),
          Paint()..color = scheme.primary.withValues(alpha: selected ? 0.28 : 0.16));
      final edge = Paint()
        ..color = scheme.primary
        ..strokeWidth = selected ? 3 : 2;
      canvas.drawLine(Offset(l, 0), Offset(l, h), edge);
      canvas.drawLine(Offset(r, 0), Offset(r, h), edge);
      // Grab handles.
      for (final ex in [l, r]) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(ex, h / 2), width: 8, height: 28), const Radius.circular(4)),
          Paint()..color = scheme.primary,
        );
      }
      final tp = TextPainter(
        text: TextSpan(
          text: '${i + 1}',
          style: TextStyle(color: scheme.onPrimary, fontSize: 11, fontWeight: FontWeight.w700),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final badge = Rect.fromLTWH(l + 4, 4, tp.width + 10, tp.height + 4);
      canvas.drawRRect(RRect.fromRectAndRadius(badge, const Radius.circular(6)), Paint()..color = scheme.primary);
      tp.paint(canvas, Offset(badge.left + 5, badge.top + 2));
      tp.dispose();
    }

    // Waveform bars, each the loudest peak under it (from a coarser level of
    // the waveform when zoomed out, so this stays cheap for long files).
    final wf = waveform;
    if (wf != null && wf.peaks.isNotEmpty) {
      final mid = h / 2;
      final barPaint = Paint()
        ..color = scheme.onSurfaceVariant.withValues(alpha: 0.75)
        ..strokeWidth = 1.5
        ..strokeCap = StrokeCap.round;
      const step = 2.5;
      for (var px = 0.0; px < w; px += step) {
        final t0 = viewStart + px / w * viewSeconds;
        if (t0 >= wf.duration) break;
        final t1 = viewStart + (px + step) / w * viewSeconds;
        final m = wf.maxBetween(t0, t1);
        final amp = max(1.0, sqrt(m) * (mid - 6));
        canvas.drawLine(Offset(px, mid - amp), Offset(px, mid + amp), barPaint);
      }
    }

    // Time ticks.
    // Far enough apart for "1:05:10" to fit between them.
    final tick = _tickSpacing(viewSeconds, (w / 56).clamp(1, 10).toDouble());
    final tickPaint = Paint()..color = scheme.outline.withValues(alpha: 0.5);
    for (var t = (viewStart / tick).ceil() * tick; t < viewStart + viewSeconds; t += tick) {
      final tx = x(t);
      canvas.drawLine(Offset(tx, h - 8), Offset(tx, h), tickPaint);
      final tp = TextPainter(
        text: TextSpan(text: formatTime(t, decimals: 0), style: TextStyle(color: scheme.outline, fontSize: 10)),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(tx + 3, h - tp.height - 2));
      tp.dispose();
    }
    canvas.restore();
  }

  static double _tickSpacing(double span, double most) {
    const options = [1.0, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800];
    for (final o in options) {
      if (span / o <= most) return o.toDouble();
    }
    return 3600;
  }

  @override
  bool shouldRepaint(_WavePainter old) =>
      old.waveform != waveform ||
      old.viewStart != viewStart ||
      old.viewSeconds != viewSeconds ||
      !identical(old.segments, segments) ||
      old.segmentsSignature != segmentsSignature ||
      old.selectedId != selectedId ||
      old.scheme != scheme;
}

/// The playhead and the part being marked: all that moves while playing.
class _PlayheadPainter extends CustomPainter {
  _PlayheadPainter({
    required this.viewStart,
    required this.viewSeconds,
    required this.position,
    required this.pendingStart,
    required this.scheme,
  });

  final double viewStart, viewSeconds, position;
  final double? pendingStart;
  final ColorScheme scheme;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    double x(double t) => (t - viewStart) / viewSeconds * w;
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)));
    final pending = pendingStart;
    if (pending != null) {
      final px = x(pending);
      canvas.drawLine(Offset(px, 0), Offset(px, h), Paint()
        ..color = scheme.tertiary
        ..strokeWidth = 2.5);
      canvas.drawRect(Rect.fromLTRB(px, 0, max(px, x(position)), h), Paint()..color = scheme.tertiary.withValues(alpha: 0.12));
    }
    final ph = x(position);
    canvas.drawLine(Offset(ph, 0), Offset(ph, h), Paint()
      ..color = scheme.error
      ..strokeWidth = 2);
    canvas.drawCircle(Offset(ph, 0), 5, Paint()..color = scheme.error);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PlayheadPainter old) =>
      old.position != position ||
      old.viewStart != viewStart ||
      old.viewSeconds != viewSeconds ||
      old.pendingStart != pendingStart ||
      old.scheme != scheme;
}

class _OverviewPainter extends CustomPainter {
  _OverviewPainter({
    required this.waveform,
    required this.duration,
    required this.viewStart,
    required this.viewSeconds,
    required this.segments,
    required this.segmentsSignature,
    required this.scheme,
  });

  final Waveform? waveform;
  final double duration, viewStart, viewSeconds;
  final List<Segment> segments;
  final int segmentsSignature;
  final ColorScheme scheme;

  @override
  void paint(Canvas canvas, Size size) {
    if (duration <= 0) return;
    final w = size.width, h = size.height;
    double x(double t) => t / duration * w;
    final rr = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(6));
    canvas.drawRRect(rr, Paint()..color = scheme.surfaceContainerHighest);
    canvas.save();
    canvas.clipRRect(rr);
    final wf = waveform;
    if (wf != null && wf.peaks.isNotEmpty) {
      final p = Paint()..color = scheme.onSurfaceVariant.withValues(alpha: 0.35);
      final perPixel = wf.duration / w;
      for (var px = 0.0; px < w; px += 2) {
        final a = sqrt(wf.maxBetween(px * perPixel, (px + 2) * perPixel)) * h / 2;
        canvas.drawRect(Rect.fromLTRB(px, h / 2 - a, px + 1.2, h / 2 + a), p);
      }
    }
    for (final s in segments) {
      canvas.drawRect(Rect.fromLTRB(x(s.start), 0, max(x(s.start) + 1.5, x(s.end)), h),
          Paint()..color = scheme.primary.withValues(alpha: 0.55));
    }
    canvas.drawRect(
      Rect.fromLTWH(x(viewStart), 0.5, max(3, x(viewSeconds)), h - 1),
      Paint()
        ..color = scheme.onSurface.withValues(alpha: 0.6)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OverviewPainter old) =>
      old.waveform != waveform ||
      old.duration != duration ||
      old.viewStart != viewStart ||
      old.viewSeconds != viewSeconds ||
      !identical(old.segments, segments) ||
      old.segmentsSignature != segmentsSignature ||
      old.scheme != scheme;
}

class _OverviewPlayheadPainter extends CustomPainter {
  _OverviewPlayheadPainter({required this.duration, required this.position, required this.scheme});
  final double duration, position;
  final ColorScheme scheme;

  @override
  void paint(Canvas canvas, Size size) {
    if (duration <= 0) return;
    final x = position / duration * size.width;
    canvas.drawRect(Rect.fromLTWH(x - 1, 0, 2, size.height), Paint()..color = scheme.error);
  }

  @override
  bool shouldRepaint(_OverviewPlayheadPainter old) =>
      old.position != position || old.duration != duration || old.scheme != scheme;
}

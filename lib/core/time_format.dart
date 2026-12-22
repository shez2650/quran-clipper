/// 75.25 -> "1:15.3", 3725 -> "1:02:05.0"
///
/// Rounds once, to whole ticks of the last shown digit, before splitting into
/// hours, minutes and seconds, so 59.96 shows as "1:00.0" and never "0:60.0".
String formatTime(double seconds, {int decimals = 1}) {
  if (!seconds.isFinite) return '--:--';
  var scale = 1;
  for (var i = 0; i < decimals; i++) {
    scale *= 10;
  }
  final ticks = (seconds.abs() * scale).round();
  final whole = ticks ~/ scale;
  final h = whole ~/ 3600;
  final m = (whole % 3600) ~/ 60;
  final s = (whole % 60).toString().padLeft(2, '0');
  final sec = decimals <= 0 ? s : '$s.${(ticks % scale).toString().padLeft(decimals, '0')}';
  final body = h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$sec' : '$m:$sec';
  // A value that rounds to zero has no sign.
  return seconds < 0 && ticks > 0 ? '-$body' : body;
}

/// 75 -> "1m 15s", 3725 -> "1h 2m"
String formatLength(double seconds) {
  if (!seconds.isFinite) return '0s';
  final total = seconds.round();
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  if (h > 0) return '${h}h ${m}m';
  if (m > 0) return '${m}m ${s}s';
  return '${s}s';
}

/// Accepts "75", "75.5", "1:15", "1:15.5", "1:02:05". Null if unparseable,
/// negative or not a finite number ("NaN", "Infinity").
double? parseTime(String text) {
  final parts = text.trim().split(':');
  if (parts.isEmpty || parts.length > 3) return null;
  var total = 0.0;
  for (final p in parts) {
    final v = double.tryParse(p.trim());
    if (v == null || !v.isFinite || v < 0) return null;
    total = total * 60 + v;
  }
  return total.isFinite ? total : null;
}

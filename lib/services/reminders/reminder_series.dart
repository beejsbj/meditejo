/// A reminder's calendar date and requested clock time, before any adjustment
/// for a missing hour. Each delivery is resolved separately in the phone's
/// local zone. The notification plugin can then convert that instant to its
/// own zone (which may be UTC).
class ReminderSeries {
  // UTC here is only a calendar for normalizing fields such as day 32 or
  // minute -5. Converting this value with toLocal would change the clock.
  final DateTime _wallTime;

  // Only the first delivery can need the second copy of a repeated hour.
  final DateTime? _first;

  ReminderSeries._(this._wallTime, [this._first]);

  // An installed alarm can include seconds from the original session or
  // be the second copy of a repeated hour. Keep that exact first instant.
  ReminderSeries.withFirst(DateTime first, int hour, int minute)
    : this._(
        DateTime.utc(
          first.year,
          first.month,
          first.day,
          hour,
          minute,
          first.second,
          first.millisecond,
        ),
        first,
      );

  factory ReminderSeries.tomorrow(DateTime now) => ReminderSeries._(
    DateTime.utc(now.year, now.month, now.day + 1, now.hour, now.minute),
  );

  factory ReminderSeries.next(DateTime now, int hour, int minute) {
    final today = DateTime(now.year, now.month, now.day, hour, minute);
    final wall = DateTime.utc(now.year, now.month, now.day, hour, minute);
    final tomorrow = DateTime(now.year, now.month, now.day + 1, hour, minute);
    DateTime? first = today.isBefore(now) ? null : today;

    // A local constructor selects just one copy of a repeated time. Check
    // the offsets on both sides of a possible change. The change need not
    // be a full hour. Keep the constructor's normalization for a spring gap.
    for (final offset in {now.timeZoneOffset, tomorrow.timeZoneOffset}) {
      if (offset == today.timeZoneOffset) continue;
      final candidate = wall.subtract(offset).toLocal();
      if (candidate.timeZoneOffset != offset || candidate.isBefore(now)) {
        continue;
      }
      if (first == null || candidate.isBefore(first)) first = candidate;
    }
    if (first != null) return ReminderSeries._(wall, first);
    return ReminderSeries._(
      DateTime.utc(now.year, now.month, now.day + 1, hour, minute),
    );
  }

  factory ReminderSeries.afterSession({
    required int endMs,
    required int durationMs,
    required int? savedHour,
    required int? savedMinute,
  }) {
    // Duration is elapsed time. The reminder is ten clock minutes before
    // tomorrow's start time, which may still be on the start date at 00:05.
    final start = DateTime.fromMillisecondsSinceEpoch(endMs - durationMs);
    final fallback = DateTime.utc(
      start.year,
      start.month,
      start.day + 1,
      start.hour,
      // Only an unsaved time uses the fallback. Subtracting first can
      // move a saved reminder back to today for a 00:05 start.
      savedHour == null || savedMinute == null
          ? start.minute - 10
          : start.minute,
      start.second,
      start.millisecond,
    );
    final series = ReminderSeries._(
      anchorPreferringSavedTime(fallback, savedHour, savedMinute),
    );
    // Tomorrow relative to the start can already be today at the end.
    // Reuse the local clock search to include a remaining second copy of
    // a repeated hour. A past first delivery would be rejected by the OS.
    if (savedHour != null && savedMinute != null) {
      final end = DateTime.fromMillisecondsSinceEpoch(endMs);
      if (!series.onDay(1).isAfter(end)) {
        return ReminderSeries.next(
          end.add(const Duration(milliseconds: 1)),
          savedHour,
          savedMinute,
        );
      }
    }
    return series;
  }

  int get hour => _wallTime.hour;
  int get minute => _wallTime.minute;

  /// One-based day of the series, including the final reminder on day 30.
  DateTime onDay(int day) {
    if (day == 1 && _first != null) return _first;
    return DateTime(
      _wallTime.year,
      _wallTime.month,
      _wallTime.day + day - 1,
      hour,
      minute,
      _wallTime.second,
      _wallTime.millisecond,
    );
  }
}

/// Re-anchor the series to the session's date without moving the chosen time.
/// Only a user who never chose a time gets the session-derived fallback.
DateTime anchorPreferringSavedTime(
  DateTime sessionAnchor,
  int? savedHour,
  int? savedMinute,
) {
  if (savedHour == null || savedMinute == null) return sessionAnchor;
  return sessionAnchor.copyWith(
    hour: savedHour,
    minute: savedMinute,
    second: 0,
    millisecond: 0,
    microsecond: 0,
  );
}

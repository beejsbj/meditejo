/// A reminder's calendar date and requested clock time, before any adjustment
/// for a missing hour. Each delivery is resolved separately in the phone's
/// local zone. The notification plugin can then convert that instant to its
/// own zone (which may be UTC).
class ReminderSeries {
  // UTC here is only a calendar for normalizing fields such as day 32 or
  // minute -5. Converting this value with toLocal would change the clock.
  final DateTime _wallTime;

  ReminderSeries._(this._wallTime);

  factory ReminderSeries.next(DateTime now, int hour, int minute) {
    final today = DateTime(now.year, now.month, now.day, hour, minute);
    final day = now.day + (today.isBefore(now) ? 1 : 0);
    return ReminderSeries._(
      DateTime.utc(now.year, now.month, day, hour, minute),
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
      start.minute - 10,
      start.second,
      start.millisecond,
    );
    return ReminderSeries._(
      anchorPreferringSavedTime(fallback, savedHour, savedMinute),
    );
  }

  int get hour => _wallTime.hour;
  int get minute => _wallTime.minute;

  /// One-based day of the series, including the final reminder on day 30.
  DateTime onDay(int day) => DateTime(
    _wallTime.year,
    _wallTime.month,
    _wallTime.day + day - 1,
    hour,
    minute,
    _wallTime.second,
    _wallTime.millisecond,
  );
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

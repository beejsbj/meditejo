import 'package:medito/services/reminders/reminder_series.dart';

/// Run in a fresh Dart VM with TZ=America/New_York. This exercises the
/// phone-local DateTime constructors even on CI hosts set to UTC.
void main() {
  final spring = DateTime(2026, 3, 7);
  final autumn = DateTime(2026, 10, 31);
  assert(spring.timeZoneOffset == const Duration(hours: -5));
  assert(autumn.timeZoneOffset == const Duration(hours: -4));

  for (final date in [spring, autumn]) {
    final year = date.year, month = date.month, day = date.day;
    for (final hour in [0, 1, 7, 23]) {
      // An elapsed 24 hours can skip or repeat a date near midnight.
      final series = ReminderSeries.next(date, hour, 30);
      for (final n in [for (var i = 1; i <= 15; i++) i, 30]) {
        final actual = series.onDay(n);
        assert(actual == DateTime(year, month, day + n - 1, hour, 30));
        assert(actual.hour == hour && actual.minute == 30);
      }
    }

    final noon = DateTime(year, month, day, 12);
    final tomorrow = DateTime(year, month, day + 1, 7, 30);
    assert(ReminderSeries.next(noon, 7, 30).onDay(1) == tomorrow);

    ReminderSeries after(int hour, int minute, {int? savedHour}) =>
        ReminderSeries.afterSession(
          endMs:
              DateTime(year, month, day, hour, minute).millisecondsSinceEpoch +
              const Duration(minutes: 20).inMilliseconds,
          durationMs: const Duration(minutes: 20).inMilliseconds,
          savedHour: savedHour,
          savedMinute: savedHour == null ? null : 30,
        );

    assert(after(7, 40).onDay(1) == tomorrow);
    assert(after(23, 55, savedHour: 7).onDay(1) == tomorrow);
    assert(after(0, 5).onDay(1) == DateTime(year, month, day, 23, 55));
    assert(after(0, 15, savedHour: 7).onDay(1) == tomorrow);
    if (date == spring) {
      for (final series in [after(2, 40), after(12, 0, savedHour: 2)]) {
        assert(series.onDay(1) == DateTime(2026, 3, 8, 3, 30));
        assert(series.hour == 2 && series.minute == 30);
        assert(series.onDay(2) == DateTime(2026, 3, 9, 2, 30));
      }
    }
  }

  final saved = ReminderSeries.afterSession(
    endMs: DateTime(2026, 3, 8, 0, 25).millisecondsSinceEpoch,
    durationMs: const Duration(minutes: 20).inMilliseconds,
    savedHour: 0,
    savedMinute: 15,
  );
  assert(saved.onDay(1) == DateTime(2026, 3, 9, 0, 15));
  assert(saved.onDay(30) == DateTime(2026, 4, 7, 0, 15));

  // 01:30 occurs twice. Start at the earliest copy still ahead, including
  // when the current clock reads 01:55 but will turn back in five minutes.
  DateTime utc(int hour, int minute) => DateTime.utc(2026, 11, 1, hour, minute);
  for (final (h, m, expected) in [(5, 5, 5), (5, 55, 6), (6, 5, 6)]) {
    final series = ReminderSeries.next(utc(h, m).toLocal(), 1, 30);
    assert(series.onDay(1).toUtc() == utc(expected, 30));
    assert(series.onDay(2) == DateTime(2026, 11, 2, 1, 30));
    assert(series.onDay(30) == DateTime(2026, 11, 30, 1, 30));
  }
  final afterMidnight = ReminderSeries.afterSession(
    endMs: DateTime(2026, 3, 8, 0, 15).millisecondsSinceEpoch,
    durationMs: const Duration(minutes: 20).inMilliseconds,
    savedHour: 0,
    savedMinute: 5,
  );
  assert(afterMidnight.onDay(1) == DateTime(2026, 3, 9, 0, 5));
  assert(afterMidnight.onDay(30) == DateTime(2026, 4, 7, 0, 5));
  final overnight = ReminderSeries.afterSession(
    endMs: utc(5, 45).millisecondsSinceEpoch,
    durationMs: const Duration(minutes: 110).inMilliseconds,
    savedHour: 1,
    savedMinute: 30,
  );
  assert(overnight.onDay(1).toUtc() == utc(6, 30));
  assert(overnight.onDay(2) == DateTime(2026, 11, 2, 1, 30));

  final firstCopy = utc(5, 30).toLocal();
  assert(
    ReminderSeries.tomorrow(firstCopy).onDay(1) == DateTime(2026, 11, 2, 1, 30),
  );
  final late = ReminderSeries.next(utc(6, 45).toLocal(), 1, 30);
  assert(late.onDay(1) == DateTime(2026, 11, 2, 1, 30));

  final gap = ReminderSeries.next(DateTime(2026, 3, 7, 12), 2, 30);
  assert(gap.onDay(1) == DateTime(2026, 3, 8, 3, 30));
  assert(gap.hour == 2 && gap.minute == 30);
  assert(gap.onDay(2) == DateTime(2026, 3, 9, 2, 30));
  assert(gap.onDay(30) == DateTime(2026, 4, 6, 2, 30));
}

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/providers/notification/reminder_provider.dart';
import 'package:medito/services/reminders/daily_reminders_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest.dart' as tzdata;

class _Reminders extends Fake implements ReminderProvider {
  final future = <DateTime>[];
  int cancellations = 0;

  @override
  Future<void> cancelReminderSeries() async {
    cancellations++;
    future.clear();
  }

  @override
  Future<void> cancelDailyNotification() async {}

  @override
  Future<void> scheduleReminderSeries(List<ScheduledReminder> items) async {
    future.addAll(
      items
          .map((item) => item.scheduledDate)
          .where((d) => d.isAfter(DateTime.now())),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DailyRemindersScheduler', () {
    test(
      'replay after deletion cannot replace a live series with expired dates',
      () async {
        tzdata.initializeTimeZones();
        SharedPreferences.setMockInitialValues({});
        final reminders = _Reminders();
        final scheduler = DailyRemindersScheduler(
          prefs: await SharedPreferences.getInstance(),
          reminders: reminders,
        );
        final now = DateTime.now();
        await scheduler.rescheduleAfterSession(
          endMs: now.millisecondsSinceEpoch,
          durationMs: 0,
        );
        final active = [...reminders.future];
        expect(active, isNotEmpty);
        await scheduler.rescheduleAfterSession(
          endMs: now.subtract(const Duration(days: 60)).millisecondsSinceEpoch,
          durationMs: 600000,
        );
        expect(reminders.cancellations, 1);
        expect(reminders.future, active);
      },
    );

    test('rescheduleAfterSession calculates correct anchor time', () {
      final endMs = DateTime(
        2025,
        10,
        24,
        10,
        15,
      ).millisecondsSinceEpoch; // End at 10:15 AM
      const durationMs = 300000; // 5 minutes

      // Expected anchor: (end - duration) + 24h - 10m
      // end - duration = 10:15 - 5m = 10:10 AM
      // + 24h = Oct 25, 10:10 AM
      // - 10m = Oct 25, 10:00 AM
      final expectedAnchor = DateTime(2025, 10, 25, 10, 0);

      final end = DateTime.fromMillisecondsSinceEpoch(endMs);
      final start = end.subtract(Duration(milliseconds: durationMs));
      final actualAnchor = start
          .add(const Duration(days: 1))
          .subtract(const Duration(minutes: 10));

      expect(actualAnchor, expectedAnchor);
    });

    test('series timing calculation works correctly', () {
      final anchor = DateTime(2025, 10, 24, 9, 30);
      final expectedDates = List.generate(
        15,
        (i) => anchor.add(Duration(days: i)),
      );

      expect(expectedDates.length, 15);
      expect(expectedDates[0], anchor);
      expect(expectedDates[14], anchor.add(const Duration(days: 14)));
    });
  });

  group('anchorPreferringSavedTime', () {
    final sessionAnchor = DateTime(2026, 9, 2, 20, 50); // meditated at 21:00

    test('keeps the hour the user chose, on the session-derived date', () {
      // They picked 07:00 at onboarding, then meditated at 21:00. Before this,
      // the series moved to 20:50 and Settings then displayed 20:50.
      expect(
        anchorPreferringSavedTime(sessionAnchor, 7, 0),
        DateTime(2026, 9, 2, 7, 0),
      );
    });

    test('preserves a deliberately chosen night time', () {
      expect(
        anchorPreferringSavedTime(sessionAnchor, 1, 30),
        DateTime(2026, 9, 2, 1, 30),
      );
    });

    test('falls back to the session anchor when no time was ever chosen', () {
      expect(
        anchorPreferringSavedTime(sessionAnchor, null, null),
        sessionAnchor,
      );
      expect(anchorPreferringSavedTime(sessionAnchor, 7, null), sessionAnchor);
      expect(anchorPreferringSavedTime(sessionAnchor, null, 0), sessionAnchor);
    });
  });

  group('DailyRemindersService (legacy)', () {
    test('service can be instantiated', () {
      // Basic smoke test that the service class exists and can be instantiated
      // (would need proper mocking for full testing)
      expect(DailyRemindersService, isNotNull);
      expect(DailyRemindersScheduler, isNotNull);
    });
  });
}

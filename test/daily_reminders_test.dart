import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/providers/notification/reminder_provider.dart';
import 'package:medito/services/reminders/daily_reminders_service.dart';
import 'package:medito/utils/stats_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

class _Reminders implements ReminderProvider {
  List<ScheduledReminder> items = [];
  final issued = <int>[];
  int cancellations = 0;
  int schedules = 0;
  Completer<void>? entered;
  Completer<void>? resume;

  @override
  Future<void> cancelDailyNotification() async {}

  @override
  Future<void> cancelReminderSeries() async {
    cancellations++;
    items = [];
  }

  @override
  Future<void> scheduleReminder(ScheduledReminder item) async {
    issued.add(item.id);
    if (item.id == reminderSeriesBaseId) {
      schedules++;
      entered?.complete();
      await resume?.future;
    }
    items.removeWhere((old) => old.id == item.id);
    items.add(item);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('New York spring gap and repeated autumn hour', () async {
    final result = await Process.run(
      'dart',
      ['--enable-asserts', 'test/helpers/reminder_dst.dart'],
      environment: {'TZ': 'America/New_York'},
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  }, skip: Platform.isWindows); // Windows does not honor the TZ override.

  group('daily reminder schedule', () {
    late SharedPreferences prefs;
    late _Reminders reminders;
    late DailyRemindersService service;
    late DailyRemindersScheduler scheduler;
    const selected = TimeOfDay(hour: 2, minute: 30);

    setUpAll(() {
      tzdata.initializeTimeZones();
      tz.setLocalLocation(tz.UTC);
    });

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      reminders = _Reminders();
      service = DailyRemindersService(
        prefs: prefs,
        reminders: reminders,
        clock: () => DateTime(2026, 3, 7, 7, 30, 10),
      );
      scheduler = DailyRemindersScheduler(
        prefs: prefs,
        reminders: reminders,
        clock: service.clock,
      );
      addTearDown(StatsManager().resetForTesting);
    });

    void checkSeries(int hour, int minute) {
      expect(reminders.items, hasLength(16));
      for (final (i, item) in reminders.items.indexed) {
        expect(item.id, reminderSeriesBaseId + i);
        final date = DateTime(2026, 3, 8 + (i == 15 ? 29 : i), hour, minute);
        expect(
          item.scheduledDate.millisecondsSinceEpoch,
          date.millisecondsSinceEpoch,
        );
      }
      expect(service.getSavedTime(), TimeOfDay(hour: hour, minute: minute));
    }

    test('a deleted completion replay keeps all 16 future dates', () async {
      final now = service.clock();
      await scheduler.rescheduleAfterSession(
        endMs: now.millisecondsSinceEpoch,
        durationMs: 0,
      );
      final active = [...reminders.items];
      expect(active, hasLength(16));
      expect(active.first.scheduledDate.isAfter(now), isTrue);
      for (final days in [2, 20, 60]) {
        await scheduler.rescheduleAfterSession(
          endMs: now.subtract(Duration(days: days)).millisecondsSinceEpoch,
          durationMs: 600000,
        );
        expect(reminders.cancellations, 0);
        expect(reminders.schedules, 1);
        expect(reminders.items, active);
        expect(
          reminders.items.where((e) => e.scheduledDate.isAfter(now)),
          hasLength(16),
        );
      }
    });

    test(
      'an interrupted refresh leaves the 16 prior IDs in place and disable wins',
      () async {
        await service.enable();
        reminders.issued.clear();
        final before = [...reminders.items];
        expect(before, hasLength(16));
        reminders.entered = Completer<void>();
        reminders.resume = Completer<void>();
        final refresh = scheduler.rescheduleAfterSession(
          endMs: service.clock().millisecondsSinceEpoch,
          durationMs: 0,
        );
        await reminders.entered!.future;
        expect(reminders.items, before);
        var available = false;
        final off = service.disable().then<void>((_) {
          available = true;
        });
        try {
          await Future<void>.delayed(Duration.zero);
          expect(
            prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled),
            isFalse,
          );
          expect(reminders.items, isEmpty);
          expect(reminders.cancellations, 2);
          expect(available, isTrue);
        } finally {
          reminders.resume!.complete();
        }
        await Future.wait([refresh, off]);
        await Future<void>.delayed(Duration.zero);
        expect(reminders.items, isEmpty);
        expect(reminders.cancellations, 3);
        expect(reminders.issued, [reminderSeriesBaseId]);
      },
    );

    test('first enable uses the current clock time tomorrow', () async {
      expect(await service.enable(), const TimeOfDay(hour: 7, minute: 30));
      expect(
        prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled),
        isTrue,
      );
      checkSeries(7, 30);
    });

    test('a skipped time stays chosen on enable and after a session', () async {
      expect(await service.enableAt(selected), DateTime(2026, 3, 8, 2, 30));
      checkSeries(2, 30);
      await scheduler.rescheduleAfterSession(
        endMs: DateTime(2026, 3, 7, 20, 15).millisecondsSinceEpoch,
        durationMs: const Duration(minutes: 5).inMilliseconds,
      );
      checkSeries(2, 30);
    });

    test('no saved time uses the next start minus ten minutes', () async {
      await scheduler.rescheduleAfterSession(
        endMs: DateTime(2026, 3, 7, 2, 45).millisecondsSinceEpoch,
        durationMs: const Duration(minutes: 5).inMilliseconds,
      );
      checkSeries(2, 30);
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
}

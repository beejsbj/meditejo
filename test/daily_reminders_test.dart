import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/providers/notification/reminder_provider.dart';
import 'package:medito/providers/providers.dart';
import 'package:medito/services/reminders/daily_reminders_service.dart';
import 'package:medito/utils/stats_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'helpers/stats_preferences_store.dart';

class _Reminders implements ReminderProvider {
  List<ScheduledReminder> items = [];
  final issued = <int>[];
  final cancelled = <int>[];
  int? failCancel;
  int? failOnce;
  int? failAlways;
  int schedules = 0;
  bool legacyDaily = false;
  int dailyCancellations = 0;
  bool holdAfterCommit = false;
  int? stopAfter;
  final interrupted = Completer<void>();
  final release = Completer<void>();
  Completer<void>? entered;
  Completer<void>? resume;

  Completer<Map<int, String?>>? pendingCheck;

  @override
  Future<Map<int, String?>> pendingSeries({bool includeDaily = false}) =>
      pendingCheck?.future ??
      Future.value({
        if (includeDaily && legacyDaily) dailyNotificationId: null,
        for (final item in items) item.id: item.payload,
      });

  @override
  Future<void> cancelDailyNotification() async {
    dailyCancellations++;
    legacyDaily = false;
  }

  @override
  Future<void> cancelReminder(int id) async {
    cancelled.add(id);
    if (id == failCancel) throw StateError('interrupted cancellation');
    items.removeWhere((old) => old.id == id);
  }

  @override
  Future<void> scheduleReminder(ScheduledReminder item) async {
    issued.add(item.id);
    if (stopAfter != null && issued.length > stopAfter!) {
      if (!interrupted.isCompleted) interrupted.complete();
      await release.future;
      return;
    }
    if (failAlways == item.id) throw StateError('interrupted replacement');
    if (failOnce == item.id) {
      failOnce = null;
      throw StateError('one failed replacement');
    }
    if (item.id == reminderSeriesBaseId) {
      schedules++;
      if (!holdAfterCommit && entered != null && !entered!.isCompleted) {
        entered!.complete();
        await resume?.future;
      }
    }
    items.removeWhere((old) => old.id == item.id);
    items.add(item);
    if (holdAfterCommit && entered != null && !entered!.isCompleted) {
      entered!.complete();
      await resume?.future;
    }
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

    test(
      'late recovery restores all future dates after missing day one',
      () async {
        await prefs.setInt(SharedPreferenceConstants.savedHours, 7);
        await prefs.setInt(SharedPreferenceConstants.savedMinutes, 30);
        await scheduler.rescheduleAfterSession(
          endMs: DateTime(2026, 3, 6, 7).millisecondsSinceEpoch,
          durationMs: 600000,
        );
        checkSeries(7, 30);
      },
    );

    test(
      'replaying after six deliveries keeps day 30, even with a gap',
      () async {
        var now = DateTime(2026, 10, 14, 12);
        final end = now.millisecondsSinceEpoch;
        await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
        await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
        final active = DailyRemindersScheduler(
          prefs: prefs,
          reminders: reminders,
          clock: () => now,
        );
        Future<void> replay() =>
            active.rescheduleAfterSession(endMs: end, durationMs: 600000);
        await replay();
        final last = reminders.items.last.scheduledDate;
        now = DateTime(2026, 10, 20, 9);
        reminders.items.removeWhere((item) => !item.scheduledDate.isAfter(now));
        reminders.issued.clear();
        await replay();
        expect(reminders.issued, isEmpty);
        expect(reminders.items, hasLength(10));
        reminders.items.removeAt(1);
        await replay();
        expect(reminders.items, hasLength(10));
        expect(reminders.issued, [reminderSeriesBaseId + 7]);
        final dates = {
          for (final item in reminders.items) item.id: item.scheduledDate,
        };
        expect(dates[reminderSeriesBaseId + 15], last);
        expect(reminders.items.first.id, reminderSeriesBaseId + 6);
      },
    );

    test(
      'a late reply cannot restore an older time after the new alarm fired',
      () async {
        var now = DateTime(2026, 3, 7, 7, 59, 59);
        final settings = DailyRemindersService(
          prefs: prefs,
          reminders: reminders,
          clock: () => now,
        );
        reminders.entered = Completer<void>();
        reminders.resume = Completer<void>();
        final slow = settings.enableAt(const TimeOfDay(hour: 9, minute: 0));
        await reminders.entered!.future;
        await settings.enableAt(const TimeOfDay(hour: 8, minute: 0));
        now = DateTime(2026, 3, 7, 8, 1);
        reminders.items.removeWhere((item) => !item.scheduledDate.isAfter(now));
        reminders.resume!.complete();
        await slow;
        expect(reminders.items, hasLength(15));
        expect(
          reminders.items.any((item) => item.id == reminderSeriesBaseId),
          isFalse,
        );
        expect(
          reminders.items.every((item) => item.scheduledDate.hour == 8),
          isTrue,
        );
      },
    );

    test('a late reply leaves a pending inexact alarm alone', () async {
      var now = DateTime(2026, 3, 7, 7, 59);
      final settings = DailyRemindersService(
        prefs: prefs,
        reminders: reminders,
        clock: () => now,
      );
      reminders.holdAfterCommit = true;
      reminders.entered = Completer<void>();
      reminders.resume = Completer<void>();
      final slow = settings.enableAt(const TimeOfDay(hour: 9, minute: 0));
      await reminders.entered!.future;
      await settings.enableAt(const TimeOfDay(hour: 8, minute: 0));
      final first = reminders.items.first;
      now = DateTime(2026, 3, 7, 8, 1);
      reminders.resume!.complete();
      await slow;
      expect(reminders.items, hasLength(16));
      expect(reminders.items, contains(same(first)));
      expect(reminders.cancelled, isEmpty);
    });

    for (final newestFirst in [false, true]) {
      test(
        'two late sessions choose the later anchor (newest first $newestFirst)',
        () async {
          var now = DateTime(2026, 10, 11, 12);
          await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
          await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
          final active = DailyRemindersScheduler(
            prefs: prefs,
            reminders: reminders,
            clock: () => now,
          );
          Future<void> replay(int day) => active.rescheduleAfterSession(
            endMs: DateTime(2026, 10, day, 12).millisecondsSinceEpoch,
            durationMs: 600000,
          );
          await replay(11);
          now = DateTime(2026, 10, 20, 9);
          reminders.items.removeWhere(
            (item) => !item.scheduledDate.isAfter(now),
          );
          final before = await reminders.pendingSeries();
          final gates = List.generate(2, (_) => Completer<Map<int, String?>>());
          final runs = <Future<void>>[];
          for (final (i, day) in [14, 18].indexed) {
            reminders.pendingCheck = gates[i];
            runs.add(replay(day));
          }
          for (final i in newestFirst ? [1, 0] : [0, 1]) {
            gates[i].complete(before);
            await runs[i];
          }
          expect(reminders.items, hasLength(14));
          final last = reminders.items.singleWhere(
            (i) => i.id == reminderSeriesBaseId + 15,
          );
          expect(
            last.scheduledDate.millisecondsSinceEpoch,
            DateTime(2026, 11, 17, 8).millisecondsSinceEpoch,
          );
        },
      );
    }

    test(
      'repair keeps a restarted calendar and the pending inexact first slot',
      () async {
        var now = DateTime(2026, 10, 20, 9);
        await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
        await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
        Future<void> replay() =>
            DailyRemindersScheduler(
              prefs: prefs,
              reminders: reminders,
              clock: () => now,
            ).rescheduleAfterSession(
              endMs: DateTime(2026, 10, 14, 12).millisecondsSinceEpoch,
              durationMs: 600000,
            );
        await replay();
        final first = reminders.items.first;
        final last = reminders.items.last;
        final missing = reminders.items.removeAt(7);
        now = DateTime(2026, 10, 21, 8, 1);
        reminders.issued.clear();
        await replay();
        expect(reminders.issued, [missing.id]);
        expect(reminders.items, hasLength(16));
        expect(reminders.items, containsAll([first, last]));
        expect(reminders.cancelled, isEmpty);
      },
    );

    test(
      'late replay keeps an untagged calendar together on upgrade',
      () async {
        var now = DateTime(2026, 10, 11, 12);
        await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
        await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
        final active = DailyRemindersScheduler(
          prefs: prefs,
          reminders: reminders,
          clock: () => now,
        );
        Future<void> replay(DateTime end) => active.rescheduleAfterSession(
          endMs: end.millisecondsSinceEpoch,
          durationMs: 600000,
        );
        await replay(now);
        now = DateTime(2026, 10, 20, 9);
        final delayed = DateTime(2026, 10, 20, 8).millisecondsSinceEpoch;
        reminders.items.removeWhere(
          (item) => item.scheduledDate.millisecondsSinceEpoch < delayed,
        );
        reminders.issued.clear();
        for (final count in [8, 7]) {
          reminders.pendingCheck = Completer<Map<int, String?>>()
            ..complete({for (final item in reminders.items) item.id: '{}'});
          await replay(DateTime(2026, 10, 18, 12));
          expect(reminders.issued, isEmpty);
          expect(reminders.cancelled, isEmpty);
          final dates = reminders.items
              .map((item) => item.scheduledDate.millisecondsSinceEpoch)
              .toSet();
          expect(dates, hasLength(count));
          expect(dates.contains(delayed), count == 8);
          expect(dates.last, DateTime(2026, 11, 10, 8).millisecondsSinceEpoch);
          if (count == 8) reminders.items.removeAt(0);
        }
        await replay(now);
        expect(reminders.issued, hasLength(16));
        expect(
          reminders.items.map((item) => item.scheduledDate).toSet(),
          hasLength(16),
        );
      },
    );

    for (final start in [
      DateTime(2026, 11, 1, 12),
      DateTime(2026, 10, 20, 12),
    ]) {
      test(
        'clock repair retires superseded future alarms on elapsed IDs from $start',
        () async {
          var now = start;
          await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
          await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
          final active = DailyRemindersScheduler(
            prefs: prefs,
            reminders: reminders,
            clock: () => now,
          );
          await active.rescheduleAfterSession(
            endMs: now.millisecondsSinceEpoch,
            durationMs: 600000,
          );
          expect(reminders.items, hasLength(16));
          now = DateTime(2026, 10, 20, 9);
          await active.rescheduleAfterSession(
            endMs: DateTime(2026, 10, 14, 12).millisecondsSinceEpoch,
            durationMs: 600000,
          );
          expect(
            reminders.cancelled,
            List.generate(6, (i) => reminderSeriesBaseId + i),
          );
          expect(reminders.items, hasLength(10));
          expect(
            reminders.items.last.scheduledDate.millisecondsSinceEpoch,
            DateTime(2026, 11, 13, 8).millisecondsSinceEpoch,
          );
        },
      );
    }

    Future<void> relaunch(DateTime now) async {
      await prefs.reload();
      await DailyRemindersScheduler(
        prefs: prefs,
        reminders: reminders,
        clock: () => now,
      ).retryPendingSeries();
    }

    test('disable on upgrade cancels the lone recurring alarm', () async {
      reminders.legacyDaily = true;
      await prefs.setBool(
        SharedPreferenceConstants.dailyReminderEnabled,
        false,
      );
      await relaunch(service.clock());
      expect(reminders.legacyDaily, isFalse);
      await relaunch(service.clock());
      expect(reminders.dailyCancellations, 1);
      expect(reminders.issued, isEmpty);
    });

    test(
      'a late write cannot outlive a newer choice after failed repairs',
      () async {
        reminders.entered = Completer<void>();
        reminders.resume = Completer<void>();
        await service.enableAt(selected);
        const current = TimeOfDay(hour: 6, minute: 0);
        await service.enableAt(current);
        final first = reminderSeriesBaseId;
        final kept = reminders.items.where((i) => i.id != first).toList();
        reminders.issued.clear();
        reminders.failAlways = first;
        reminders.resume!.complete();
        await Future<void>.delayed(Duration.zero);
        expect(reminders.issued, [first, first]);
        expect(
          reminders.items.last.scheduledDate.millisecondsSinceEpoch,
          DateTime(2026, 3, 8, 2, 30).millisecondsSinceEpoch,
        );
        reminders.failAlways = null;
        reminders.issued.clear();
        await relaunch(service.clock());
        expect(service.getSavedTime(), current);
        expect(reminders.issued, [first]);
        expect(reminders.items, containsAll(kept));
        expect(
          reminders.items.last.scheduledDate.millisecondsSinceEpoch,
          DateTime(2026, 3, 8, 6).millisecondsSinceEpoch,
        );
        reminders.issued.clear();
        await relaunch(service.clock());
        expect(reminders.issued, isEmpty);
      },
    );

    for (final key in [
      SharedPreferenceConstants.dailyReminderEnabled,
      SharedPreferenceConstants.savedHours,
      SharedPreferenceConstants.savedMinutes,
      SharedPreferenceConstants.reminderChosenAt,
      SharedPreferenceConstants.reminderSeriesPending,
    ]) {
      test('Settings never acknowledges a rejected $key', () async {
        const enabled = SharedPreferenceConstants.dailyReminderEnabled;
        final store = StatsPreferencesStore.install({
          enabled: false,
          SharedPreferenceConstants.savedHours: 8,
          SharedPreferenceConstants.savedMinutes: 0,
        });
        prefs = await SharedPreferences.getInstance();
        var notified = false;
        service = DailyRemindersService(
          prefs: prefs,
          reminders: reminders,
          clock: service.clock,
          onChoiceSaved: () => notified = true,
        );
        store.onWrite = (name, value, persist) async =>
            name == 'flutter.$key' ? false : persist();
        await expectLater(service.enableAt(selected), throwsStateError);
        expect(notified, isFalse);
        expect(reminders.issued, isEmpty);

        store.onWrite = null;
        if (prefs.getBool(enabled) == true) {
          // A completion can arrive before launch reloads the preferences
          // cache. It must not erase the only complete copy of this time.
          final now = service.clock();
          await DailyRemindersScheduler(
            prefs: prefs,
            reminders: reminders,
            clock: () => now,
          ).rescheduleAfterSession(
            endMs: now.millisecondsSinceEpoch,
            durationMs: 0,
          );
          expect(notified, isFalse);
        }
        await relaunch(service.clock());
        if (key == enabled ||
            key == SharedPreferenceConstants.reminderSeriesPending) {
          expect(prefs.getBool(enabled), isFalse);
          expect(reminders.issued, isEmpty);
        } else {
          // A surviving enabled choice must not mix old and new time fields.
          checkSeries(2, 30);
          expect(
            prefs.getInt(SharedPreferenceConstants.reminderChosenAt),
            service.clock().millisecondsSinceEpoch,
          );
        }
        reminders.issued.clear();
        await relaunch(service.clock());
        expect(reminders.issued, isEmpty);
        if (prefs.getBool(enabled) == true) checkSeries(2, 30);
      });

      if (key == SharedPreferenceConstants.dailyReminderEnabled ||
          key == SharedPreferenceConstants.reminderSeriesPending) {
        continue;
      }
      test('an immediate retry confirms a rejected $key on disk', () async {
        final store = StatsPreferencesStore.install({});
        prefs = await SharedPreferences.getInstance();
        var notified = false;
        service = DailyRemindersService(
          prefs: prefs,
          reminders: reminders,
          clock: service.clock,
          onChoiceSaved: () => notified = true,
        );
        store.onWrite = (name, value, persist) async =>
            name == 'flutter.$key' ? false : persist();
        await expectLater(service.enableAt(selected), throwsStateError);
        store.onWrite = null;
        // No reload. The cache already contains the rejected value.
        var repaired = 0;
        await DailyRemindersScheduler(
          prefs: prefs,
          reminders: reminders,
          clock: service.clock,
          onChoiceRepaired: () => repaired++,
        ).retryPendingSeries();
        expect(repaired, 1);
        checkSeries(2, 30);
        reminders.issued.clear();
        for (var launch = 0; launch < 2; launch++) {
          await relaunch(service.clock());
          checkSeries(2, 30);
          expect(
            prefs.getInt(SharedPreferenceConstants.reminderChosenAt),
            service.clock().millisecondsSinceEpoch,
          );
          expect(reminders.issued, isEmpty);
          expect(notified, isFalse);
        }
      });
    }

    test('a rejected marker cannot replace an already enabled time', () async {
      const pending = SharedPreferenceConstants.reminderSeriesPending;
      final store = StatsPreferencesStore.install({});
      prefs = await SharedPreferences.getInstance();
      service = DailyRemindersService(
        prefs: prefs,
        reminders: reminders,
        clock: service.clock,
      );
      await service.enableAt(selected);
      reminders.issued.clear();
      store.onWrite = (name, value, persist) async =>
          name == 'flutter.$pending' ? false : persist();
      await expectLater(
        service.enableAt(const TimeOfDay(hour: 6, minute: 0)),
        throwsStateError,
      );
      store.onWrite = null;
      await DailyRemindersScheduler(
        prefs: prefs,
        reminders: reminders,
        clock: service.clock,
      ).retryPendingSeries();
      await relaunch(service.clock());
      checkSeries(2, 30);
      expect(reminders.issued, isEmpty);
    });

    for (final legacy in [false, true]) {
      for (final interrupted in [false, true]) {
        test(
          'uncommitted enable (saved time: $legacy, marker only: $interrupted)',
          () async {
            const enabled = SharedPreferenceConstants.dailyReminderEnabled;
            const pending = SharedPreferenceConstants.reminderSeriesPending;
            final store = StatsPreferencesStore.install({
              if (legacy) SharedPreferenceConstants.savedHours: 8,
              if (legacy) SharedPreferenceConstants.savedMinutes: 0,
            });
            prefs = await SharedPreferences.getInstance();
            var notified = false;
            service = DailyRemindersService(
              prefs: prefs,
              reminders: reminders,
              clock: service.clock,
              onChoiceSaved: () => notified = true,
            );
            final previous = service.getSavedTime();
            store.onWrite = (name, value, persist) async {
              if (interrupted && name == 'flutter.$pending') {
                await persist();
                throw StateError('interrupted before enabling');
              }
              if (name == 'flutter.$enabled') return false;
              return persist();
            };
            await expectLater(service.enableAt(selected), throwsStateError);
            expect(notified, isFalse);
            expect(prefs.getBool(enabled), isNull);
            expect(service.getSavedTime(), previous);
            store.onWrite = null;
            for (var launch = 0; launch < 2; launch++) {
              await relaunch(service.clock());
              expect(prefs.getString(pending), isNull);
              expect(prefs.getBool(enabled), isNull);
              expect(service.getSavedTime(), previous);
              expect(reminders.issued, isEmpty);
            }
          },
        );
      }
    }

    for (final next in ['retry', 'disable', 'change']) {
      test(
        'completion during a delayed hour write followed by $next',
        () async {
          final store = StatsPreferencesStore.install({});
          prefs = await SharedPreferences.getInstance();
          final entered = Completer<void>();
          final release = Completer<void>();
          const hour = SharedPreferenceConstants.savedHours;
          store.onWrite = (name, value, persist) async {
            if (name == 'flutter.$hour' && value == 20) {
              if (!entered.isCompleted) entered.complete();
              await release.future;
              if (next == 'retry') return false;
            }
            return persist();
          };
          var now = DateTime(2026, 3, 8, 12);
          var acknowledgements = 0;
          service = DailyRemindersService(
            prefs: prefs,
            reminders: reminders,
            clock: () => now,
            onChoiceSaved: () => acknowledgements++,
          );
          const first = TimeOfDay(hour: 20, minute: 0);
          const later = TimeOfDay(hour: 21, minute: 45);
          final change = service.enableAt(first);
          await entered.future;
          now = now.add(const Duration(milliseconds: 1));
          await DailyRemindersScheduler(
            prefs: prefs,
            reminders: reminders,
            clock: () => now,
          ).rescheduleAfterSession(
            endMs: now.millisecondsSinceEpoch,
            durationMs: 600000,
          );
          expect(reminders.issued, isEmpty);
          expect(acknowledgements, 0);
          if (next == 'disable') await service.disable();
          if (next == 'change') await service.enableAt(later);
          release.complete();
          if (next == 'retry') {
            await expectLater(change, throwsStateError);
          } else {
            await change;
          }
          if (next == 'change') {
            // A late disk commit must not leave a mixed time until launch.
            final disk = await store.getAll();
            expect(disk['flutter.$hour'], later.hour);
            expect(
              disk['flutter.${SharedPreferenceConstants.savedMinutes}'],
              later.minute,
            );
          }
          store.onWrite = null;
          for (var launch = 0; launch < 2; launch++) {
            reminders.issued.clear();
            await relaunch(now);
            expect(acknowledgements, next == 'retry' ? 0 : 1);
            expect(
              prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled),
              next != 'disable',
            );
            if (next == 'disable') {
              expect(reminders.items, isEmpty);
            } else {
              final wanted = next == 'change' ? later : first;
              checkSeries(wanted.hour, wanted.minute);
            }
            if (launch == 1) expect(reminders.issued, isEmpty);
          }
        },
      );
    }

    const flag = SharedPreferenceConstants.dailyReminderEnabled;
    const journal = SharedPreferenceConstants.reminderSeriesPending;
    for (final key in [flag, journal]) {
      test('a late $key cannot override a newer saved choice', () async {
        final store = StatsPreferencesStore.install({
          SharedPreferenceConstants.savedHours: 8,
          SharedPreferenceConstants.savedMinutes: 0,
          if (key == journal) flag: true,
        });
        prefs = await SharedPreferences.getInstance();
        final entered = Completer<void>();
        final release = Completer<void>();
        store.onWrite = (name, value, persist) async {
          if (name == 'flutter.$key' && !entered.isCompleted) {
            entered.complete();
            await release.future;
          }
          return persist();
        };
        var now = DateTime(2026, 3, 8, 12);
        var acknowledgements = 0;
        service = DailyRemindersService(
          prefs: prefs,
          reminders: reminders,
          clock: () => now,
          onChoiceSaved: () => acknowledgements++,
        );
        final first = service.enableAt(const TimeOfDay(hour: 20, minute: 0));
        await entered.future;
        now = now.add(const Duration(milliseconds: 1));
        if (key == flag) {
          await service.disable();
        } else {
          await service.enableAt(const TimeOfDay(hour: 21, minute: 45));
        }
        expect(acknowledgements, 1);
        release.complete();
        await first;
        store.onWrite = null;
        final disk = await store.getAll();
        expect(disk['flutter.$flag'], key != flag);
        expect(disk['flutter.$journal'], isNull);
        for (var launch = 0; launch < 2; launch++) {
          await relaunch(now);
          expect(acknowledgements, 1);
          expect(prefs.getBool(flag), key != flag);
          if (key == flag) {
            expect(reminders.items, isEmpty);
          } else {
            checkSeries(21, 45);
          }
        }
      });
    }

    test('a completion cannot schedule from an unconfirmed enable', () async {
      final store = StatsPreferencesStore.install({});
      prefs = await SharedPreferences.getInstance();
      final entered = Completer<void>();
      final release = Completer<void>();
      store.onWrite = (name, value, persist) async {
        if (name ==
            'flutter.${SharedPreferenceConstants.dailyReminderEnabled}') {
          if (!entered.isCompleted) entered.complete();
          await release.future;
          return false;
        }
        return persist();
      };
      final now = service.clock();
      final settings = DailyRemindersService(
        prefs: prefs,
        reminders: reminders,
        clock: () => now,
      );
      final change = settings.enableAt(selected);
      await entered.future;
      await DailyRemindersScheduler(
        prefs: prefs,
        reminders: reminders,
        clock: () => now,
      ).rescheduleAfterSession(
        endMs: now.millisecondsSinceEpoch,
        durationMs: 0,
      );
      release.complete();
      await expectLater(change, throwsStateError);
      expect(reminders.issued, isEmpty);
      expect(settings.getSavedTime(), isNull);
    });

    test(
      'a persisted disable needs no second write to cancel on launch',
      () async {
        await service.enableAt(selected);
        await prefs.setBool(
          SharedPreferenceConstants.dailyReminderEnabled,
          false,
        );
        expect(
          prefs.getString(SharedPreferenceConstants.reminderSeriesPending),
          isNull,
        );
        await relaunch(service.clock());
        expect(reminders.items, isEmpty);
        reminders.cancelled.clear();
        await relaunch(service.clock());
        expect(reminders.cancelled, isEmpty);
      },
    );

    test(
      'cancel a late refresh on launch after both corrections fail',
      () async {
        await service.enableAt(selected);
        reminders.entered = Completer<void>();
        reminders.resume = Completer<void>();
        final refresh = scheduler.rescheduleAfterSession(
          endMs: service.clock().millisecondsSinceEpoch,
          durationMs: 0,
        );
        await reminders.entered!.future;
        await service.disable();
        expect(reminders.items, isEmpty);
        reminders.failCancel = reminderSeriesBaseId;
        reminders.resume!.complete();
        await refresh;
        expect(reminders.items, hasLength(1));
        reminders.failCancel = null;
        await relaunch(service.clock());
        expect(reminders.items, isEmpty);
        reminders.cancelled.clear();
        await relaunch(service.clock());
        expect(reminders.cancelled, isEmpty);
      },
    );

    test(
      'elapsed ID still belongs to the chosen wall time across a spring gap',
      () async {
        await service.enableAt(const TimeOfDay(hour: 3, minute: 30));
        final slot = reminderSeriesBaseId + 1;
        reminders.failAlways = slot;
        await service.enableAt(const TimeOfDay(hour: 2, minute: 30));
        // Reproduce the equal first instant outside the New York timezone.
        final current = reminders.items.firstWhere(
          (item) => item.id == reminderSeriesBaseId,
        );
        final old = reminders.items.singleWhere((item) => item.id == slot);
        final payload = jsonDecode(current.payload) as Map<String, dynamic>;
        payload['minuteOfDay'] = 3 * 60 + 30;
        reminders.items[reminders.items.indexOf(old)] = ScheduledReminder(
          id: slot,
          scheduledDate: old.scheduledDate,
          title: old.title,
          body: old.body,
          payload: jsonEncode(payload),
        );
        reminders.failAlways = null;
        await relaunch(DateTime(2026, 3, 9, 3));
        expect(reminders.cancelled, [slot]);
        expect(reminders.items, contains(same(current)));
        reminders.cancelled.clear();
        await relaunch(DateTime(2026, 3, 9, 4));
        expect(reminders.cancelled, isEmpty);
      },
    );

    test('recover a failed first copy without moving the calendar', () async {
      await service.enableAt(selected);
      final first = reminders.items.first;
      final scheduled = first.scheduledDate;
      final now = service.clock();
      Future<void> refresh({bool recovering = false}) =>
          scheduler.rescheduleAfterSession(
            endMs: now.millisecondsSinceEpoch,
            durationMs: 0,
            recovering: recovering,
          );
      // Stats can change the first notification without moving any date.
      reminders.failAlways = first.id;
      reminders.issued.clear();
      await refresh();
      expect(reminders.issued.where((id) => id == first.id), hasLength(2));
      expect(reminders.items, contains(same(first)));
      reminders.failAlways = null;
      reminders.issued.clear();
      await relaunch(now);
      await refresh(recovering: true);
      expect(reminders.issued, [first.id]);
      final repaired = reminders.items.singleWhere(
        (item) => item.id == first.id,
      );
      expect(repaired, isNot(same(first)));
      expect(repaired.scheduledDate, scheduled);
      reminders.issued.clear();
      await relaunch(now);
      expect(reminders.issued, isEmpty);
    });

    test('disable retries a failed cancellation on launch', () async {
      await service.enableAt(selected);
      reminders.failCancel = reminderSeriesBaseId + 3;
      await service.disable();
      expect(reminders.items, hasLength(1));
      await relaunch(service.clock());
      expect(reminders.items, hasLength(1));
      reminders.failCancel = null;
      await relaunch(service.clock());
      expect(reminders.items, isEmpty);
      reminders.cancelled.clear();
      await relaunch(service.clock());
      expect(reminders.cancelled, isEmpty);
    });

    for (final rewind in [false, true]) {
      test(
        'interrupted change repairs equal first dates (rewind: $rewind)',
        () async {
          // New York spring gap. The first 02:30 can be the same instant
          // as 03:30. Keep that collision reproducible in non-DST zones too.
          await service.enableAt(selected);
          final old = reminders..stopAfter = 0;
          old.issued.clear();
          final change = service.enableAt(const TimeOfDay(hour: 3, minute: 30));
          await old.interrupted.future;
          try {
            final now = service.clock().subtract(
              Duration(minutes: rewind ? 1 : 0),
            );
            final first = DateTime(2026, 3, 8, 3, 30).millisecondsSinceEpoch;
            reminders = _Reminders();
            for (final item in old.items) {
              final tag = jsonDecode(item.payload) as Map<String, dynamic>;
              tag['firstAlarm'] = first;
              reminders.items.add(
                ScheduledReminder(
                  id: item.id,
                  scheduledDate: item.scheduledDate,
                  title: item.title,
                  body: item.body,
                  payload: jsonEncode(tag),
                ),
              );
            }
            await relaunch(now);
            checkSeries(3, 30);
            reminders.issued.clear();
            await relaunch(service.clock());
            expect(reminders.issued, isEmpty);
          } finally {
            old.release.complete();
            await change;
          }
        },
      );
    }

    test(
      'a failed Settings change repairs just the old hour on launch',
      () async {
        final now = DateTime(2026, 10, 18, 12);
        final settings = DailyRemindersService(
          prefs: prefs,
          reminders: reminders,
          clock: () => now,
        );
        await settings.enableAt(const TimeOfDay(hour: 20, minute: 0));
        final slot = reminderSeriesBaseId + 9;
        reminders.issued.clear();
        reminders.failAlways = slot;
        await settings.enableAt(const TimeOfDay(hour: 8, minute: 0));
        expect(reminders.issued.where((id) => id == slot), hasLength(2));
        expect(
          reminders.items.map((i) => i.scheduledDate.day).toSet(),
          hasLength(15),
        );

        reminders.issued.clear();
        await relaunch(now);
        expect(reminders.issued, [slot, slot]);
        reminders.failAlways = null;
        reminders.issued.clear();
        await relaunch(now);
        expect(reminders.issued, [slot]);
        expect(reminders.items, hasLength(16));
        for (final item in reminders.items) {
          final i = item.id - reminderSeriesBaseId;
          expect(
            item.scheduledDate.millisecondsSinceEpoch,
            DateTime(
              2026,
              10,
              19 + (i == 15 ? 29 : i),
              8,
            ).millisecondsSinceEpoch,
          );
        }
        reminders.issued.clear();
        await relaunch(now);
        expect(reminders.issued, isEmpty);
        expect(
          prefs.getString(SharedPreferenceConstants.reminderSeriesPending),
          isNull,
        );
      },
    );

    for (final hour in [8, 20]) {
      test('a change to $hour retires the old untagged alarm', () async {
        final old = reminders..stopAfter = 0;
        old.items.add(
          ScheduledReminder(
            id: reminderSeriesBaseId,
            scheduledDate: tz.TZDateTime(
              tz.UTC,
              2026,
              10,
              19,
              hour == 20 ? 8 : 20,
            ),
            title: 'legacy',
            body: '',
            payload: '{}',
          ),
        );
        final choice = DailyRemindersService(
          prefs: prefs,
          reminders: old,
          clock: () => DateTime(2026, 10, 18, 12),
        ).enableAt(TimeOfDay(hour: hour, minute: 0));
        await old.interrupted.future;
        try {
          // The new first slot elapsed while the old time is still pending.
          reminders = _Reminders()..items = old.items.toList();
          final later = DateTime(2026, 10, 19, hour == 20 ? 7 : 12);
          await relaunch(later);
          expect(reminders.cancelled, [reminderSeriesBaseId]);
          expect(reminders.items, hasLength(15));
          expect(
            reminders.items.every((i) => i.scheduledDate.hour == hour),
            isTrue,
          );
          reminders.issued.clear();
          await relaunch(later);
          expect(reminders.issued, isEmpty);
          expect(reminders.cancelled, [reminderSeriesBaseId]);
        } finally {
          old.release.complete();
          await choice;
        }
      });
    }

    for (final committed in [0, 1]) {
      test(
        'upgrade interrupted after $committed writes has no surviving tag',
        () async {
          final now = DateTime(2026, 10, 18, 12);
          await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
          await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
          final old = reminders..stopAfter = committed;
          for (var i = 7; i <= 15; i++) {
            old.items.add(
              ScheduledReminder(
                id: reminderSeriesBaseId + i,
                scheduledDate: tz.TZDateTime(
                  tz.UTC,
                  2026,
                  10,
                  14 + (i == 15 ? 29 : i),
                  8,
                ),
                title: 'legacy',
                body: '',
                payload: '{}',
              ),
            );
          }
          final refresh =
              DailyRemindersScheduler(
                prefs: prefs,
                reminders: old,
                clock: () => now,
              ).rescheduleAfterSession(
                endMs: now.millisecondsSinceEpoch,
                durationMs: 600000,
              );
          await old.interrupted.future;
          try {
            // Snapshot while the writes are outstanding. At launch, even
            // day one of the replacement has already delivered.
            final later = DateTime(2026, 10, 20, 9);
            reminders = _Reminders()
              ..items = old.items
                  .where((item) => item.scheduledDate.isAfter(later))
                  .toList();
            expect(reminders.items, hasLength(9));
            await relaunch(later);
            expect(reminders.issued, [
              for (var i = 2; i <= 15; i++) reminderSeriesBaseId + i,
            ]);
            expect(
              reminders.items.map((i) => i.scheduledDate).toSet(),
              hasLength(14),
            );
            expect(
              reminders.items.last.scheduledDate.millisecondsSinceEpoch,
              DateTime(2026, 11, 17, 8).millisecondsSinceEpoch,
            );
            reminders.issued.clear();
            await relaunch(later);
            expect(reminders.issued, isEmpty);
          } finally {
            old.release.complete();
            await refresh;
          }
        },
      );
    }

    test('cold recovery replaces the one remaining untagged slot', () async {
      var now = DateTime(2026, 10, 18, 12);
      final end = now.millisecondsSinceEpoch;
      await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
      await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
      final slot = reminderSeriesBaseId + 9;
      reminders.items.add(
        ScheduledReminder(
          id: slot,
          scheduledDate: tz.TZDateTime(tz.UTC, 2026, 10, 21, 8),
          title: 'old',
          body: '',
          payload: '{}',
        ),
      );
      var incomplete = false;
      Future<void> replay() => DailyRemindersScheduler(
        prefs: prefs,
        reminders: reminders,
        clock: () => now,
        onIncomplete: () => incomplete = true,
      ).rescheduleAfterSession(endMs: end, durationMs: 600000);
      reminders.failAlways = slot;
      await replay();
      expect(incomplete, isTrue);
      now = DateTime(2026, 10, 20, 9);
      reminders.items.removeWhere((i) => !i.scheduledDate.isAfter(now));
      incomplete = false;
      await replay();
      expect(incomplete, isTrue);
      reminders.failAlways = null;
      reminders.issued.clear();
      incomplete = false;
      await replay();
      expect(incomplete, isFalse);
      expect(reminders.issued, [slot]);
      expect(
        reminders.items.map((i) => i.scheduledDate).toSet(),
        hasLength(14),
      );
      expect(
        reminders.items
            .singleWhere((i) => i.id == slot)
            .scheduledDate
            .millisecondsSinceEpoch,
        DateTime(2026, 10, 28, 8).millisecondsSinceEpoch,
      );
    });

    for (final hour in [8, 20]) {
      test('yesterday after a choice keeps the newer $hour calendar', () async {
        var now = DateTime(2026, 10, 1, 9);
        await DailyRemindersService(
          prefs: prefs,
          reminders: reminders,
          clock: () => now,
        ).enableAt(TimeOfDay(hour: hour, minute: 0));
        now = DateTime(2026, 10, 20, 9);
        final active = DailyRemindersScheduler(
          prefs: prefs,
          reminders: reminders,
          clock: () => now,
        );
        await active.rescheduleAfterSession(
          endMs: now.millisecondsSinceEpoch,
          durationMs: 600000,
        );
        final before = {
          for (final item in reminders.items) item.id: item.scheduledDate,
        };
        reminders.issued.clear();
        await active.rescheduleAfterSession(
          endMs: DateTime(2026, 10, 19, 12).millisecondsSinceEpoch,
          durationMs: 600000,
          manualEdit: true,
        );
        expect(reminders.issued, [reminderSeriesBaseId]);
        expect({
          for (final item in reminders.items) item.id: item.scheduledDate,
        }, before);
      });
    }

    test('a recovering schedule cannot replace a newer completion', () async {
      await prefs.setInt(SharedPreferenceConstants.savedHours, 8);
      await prefs.setInt(SharedPreferenceConstants.savedMinutes, 0);
      await StatsManager().initialize();
      reminders.pendingCheck = Completer<Map<int, String?>>();
      final recovery = scheduler.rescheduleAfterSession(
        endMs: DateTime(2026, 3, 5, 7).millisecondsSinceEpoch,
        durationMs: 600000,
      );
      final newer = scheduler.rescheduleAfterSession(
        endMs: service.clock().millisecondsSinceEpoch,
        durationMs: 600000,
      );
      reminders.pendingCheck!.complete(<int, String?>{});
      await Future.wait([recovery, newer]);
      expect(reminders.schedules, 1);
      checkSeries(8, 0);
    });

    test(
      'backdated manual edits refresh only the chosen first reminder',
      () async {
        await service.enableAt(const TimeOfDay(hour: 8, minute: 0));
        final before = {for (final item in reminders.items) item.id: item};
        reminders.issued.clear();
        final old = DateTime(2025, 1, 2).millisecondsSinceEpoch;
        await scheduler.rescheduleAfterSession(endMs: old, durationMs: 600000);
        expect(reminders.issued, isEmpty);
        await scheduler.rescheduleAfterSession(
          endMs: old,
          durationMs: 600000,
          manualEdit: true,
        );
        expect(reminders.issued, [reminderSeriesBaseId]);
        expect(reminders.items, hasLength(16));
        for (final item in reminders.items) {
          expect(item.scheduledDate, before[item.id]!.scheduledDate);
          expect(item.payload, before[item.id]!.payload);
        }
      },
    );

    test('the shared choice updates before notification replies', () async {
      final scope = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          reminderProvider.overrideWithValue(reminders),
        ],
      );
      addTearDown(scope.dispose);
      final settings = scope.read(dailyRemindersServiceProvider);
      expect(scope.read(reminderEnabledProvider), isFalse);
      expect(scope.read(reminderTimeProvider), isNull);
      reminders.entered = Completer<void>();
      reminders.resume = Completer<void>();
      final enable = settings.enableAt(selected);
      await reminders.entered!.future;
      try {
        expect(scope.read(reminderEnabledProvider), isTrue);
        expect(scope.read(reminderTimeProvider), selected);
        await settings.disable();
        expect(scope.read(reminderEnabledProvider), isFalse);
      } finally {
        reminders.resume!.complete();
      }
      await enable;
      expect(scope.read(reminderEnabledProvider), isFalse);
    });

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
        expect(reminders.cancelled, isEmpty);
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
        expect(
          reminders.items.map((item) => item.id),
          unorderedEquals(before.map((item) => item.id)),
        );
        expect(
          reminders.items.firstWhere((item) => item.id == reminderSeriesBaseId),
          same(before.first),
        );
        expect(reminders.cancelled, isEmpty);
        final ids = List.generate(16, (i) => reminderSeriesBaseId + i);
        // Disable cancels all IDs. Each in-flight refresh also reconciles
        // its own ID, including the held first one once it returns.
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
          expect(
            reminders.cancelled,
            unorderedEquals([...ids.skip(1), ...ids]),
            reason: 'Only the first write still awaits a reply',
          );
          expect(available, isTrue);
        } finally {
          reminders.resume!.complete();
        }
        await Future.wait([refresh, off]);
        await Future<void>.delayed(Duration.zero);
        expect(reminders.items, isEmpty);
        expect(reminders.cancelled, unorderedEquals([...ids, ...ids]));
        expect(reminders.cancelled.last, reminderSeriesBaseId);
        expect(reminders.issued, ids);
      },
    );

    for (final setting in [true, false]) {
      test(
        'one lost reply after commit leaves all 16 dates current (setting: $setting)',
        () async {
          await service.enableAt(const TimeOfDay(hour: 20, minute: 0));
          reminders.holdAfterCommit = true;
          reminders.entered = Completer<void>();
          reminders.resume = Completer<void>();
          final update = setting
              ? service
                    .enableAt(const TimeOfDay(hour: 19, minute: 0))
                    .then<void>((_) {})
              : scheduler.rescheduleAfterSession(
                  endMs: service.clock().millisecondsSinceEpoch,
                  durationMs: 0,
                );
          await reminders.entered!.future;
          try {
            await update.timeout(const Duration(seconds: 5));
            expect(reminders.items, hasLength(16));
            for (final item in reminders.items) {
              final i = item.id - reminderSeriesBaseId;
              final day = (setting ? 7 : 8) + (i == 15 ? 29 : i);
              expect(
                item.scheduledDate.millisecondsSinceEpoch,
                DateTime(
                  2026,
                  3,
                  day,
                  setting ? 19 : 20,
                ).millisecondsSinceEpoch,
              );
            }
            await service.disable();
          } finally {
            reminders.resume!.complete();
          }
          await Future<void>.delayed(Duration.zero);
          expect(reminders.items, isEmpty);
        },
      );
    }

    for (final disable in [false, true]) {
      test(
        'new time wins before and after a lost reply (disable: $disable)',
        () async {
          await service.enable();
          reminders.entered = Completer<void>();
          reminders.resume = Completer<void>();
          final held = scheduler.rescheduleAfterSession(
            endMs: service.clock().millisecondsSinceEpoch,
            durationMs: 0,
          );
          await reminders.entered!.future;
          try {
            if (disable) await service.disable();
            reminders.failOnce = reminderSeriesBaseId + 1;
            final today = await service
                .enableAt(const TimeOfDay(hour: 19, minute: 0))
                .timeout(const Duration(seconds: 3));
            expect(today, DateTime(2026, 3, 7, 19));
            expect(reminders.items, hasLength(16));
            expect(
              reminders.items.map((item) => item.scheduledDate).toSet(),
              hasLength(16),
            );
          } finally {
            reminders.resume!.complete();
          }
          await held;
          await scheduler.rescheduleAfterSession(
            endMs: service.clock().millisecondsSinceEpoch - 60000,
            durationMs: 0,
          );
          expect(reminders.items, hasLength(16));
          for (final item in reminders.items) {
            final i = item.id - reminderSeriesBaseId;
            expect(
              item.scheduledDate.millisecondsSinceEpoch,
              DateTime(
                2026,
                3,
                7 + (i == 15 ? 29 : i),
                19,
              ).millisecondsSinceEpoch,
            );
          }
        },
      );
    }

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

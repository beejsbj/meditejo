import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../constants/constants.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/app_localizations_en.dart';
import '../../providers/notification/reminder_provider.dart';
import '../../utils/logger.dart';
import '../../utils/stats_manager.dart';
import 'reminder_series.dart';

export 'reminder_series.dart' show anchorPreferringSavedTime;

// Settings and completion refreshes write the same notification IDs.
// Keep platform operations ordered across service instances.
Future<void>? _writes;
Future<void> _writeReminders(Future<void> Function() action) async {
  final previous = _writes;
  final done = Completer<void>();
  _writes = done.future;
  try {
    if (previous != null) await previous;
    await action();
  } finally {
    // Do not keep a completed future (or its zone) between writes.
    if (identical(_writes, done.future)) _writes = null;
    done.complete();
  }
}

class DailyRemindersService {
  final SharedPreferences prefs;
  final ReminderProvider reminders;
  final DateTime Function() clock;

  DailyRemindersService({
    required this.prefs,
    required this.reminders,
    this.clock = DateTime.now,
  });

  TimeOfDay? getSavedTime() {
    final savedHour = prefs.getInt(SharedPreferenceConstants.savedHours);
    final savedMinute = prefs.getInt(SharedPreferenceConstants.savedMinutes);
    if (savedHour == null || savedMinute == null) return null;

    return TimeOfDay(hour: savedHour, minute: savedMinute);
  }

  /// Turn reminders on without asking for a time (end-of-session card,
  /// permission repair on Home). Keeps the hour the user chose earlier
  /// (in Settings, or Medito's onboarding before #87); only when none was
  /// ever saved does it fall back to "same time tomorrow". Returns the hour
  /// used.
  Future<TimeOfDay> enable({AppLocalizations? l10n}) async {
    final saved = getSavedTime();
    final now = clock();
    final time = saved ?? TimeOfDay.fromDateTime(now);
    final series = saved == null
        ? ReminderSeries.tomorrow(now)
        : ReminderSeries.next(now, saved.hour, saved.minute);
    await _enable(time, series, l10n);
    return time;
  }

  /// Turn reminders on at a time the user chose (Settings bottom sheet /
  /// end-screen card), instead of the silent "same time tomorrow" default of
  /// [enable]. The series is anchored to the next occurrence of [time].
  Future<DateTime> enableAt(TimeOfDay time, {AppLocalizations? l10n}) =>
      _enable(time, ReminderSeries.next(clock(), time.hour, time.minute), l10n);

  Future<DateTime> _enable(
    TimeOfDay time,
    ReminderSeries series,
    AppLocalizations? l10n,
  ) async {
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
    await _saveTime(time);

    final scheduler = DailyRemindersScheduler(
      prefs: prefs,
      reminders: reminders,
    );
    await scheduler._scheduleSeries(series, l10n: l10n);

    return series.onDay(1);
  }

  Future<void> disable() async {
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, false);
    Future<void> cancel() async {
      await reminders.cancelDailyNotification();
      await reminders.cancelReminderSeries();
    }

    if (_writes == null) return _writeReminders(cancel);
    // Free Settings as soon as the existing notifications are cancelled.
    // A stalled refresh can still publish dates later. Reserve its cleanup
    // now, before any subsequent enable, without blocking the caller.
    final immediate = cancel();
    unawaited(
      _writeReminders(() async {
        try {
          await immediate;
        } finally {
          await cancel();
        }
      }).catchError((Object e, StackTrace stack) {
        AppLogger.e('REMINDER', 'Could not finish cancellation', e, stack);
      }),
    );
    await immediate;
  }

  Future<void> _saveTime(TimeOfDay time) async {
    await prefs.setInt(SharedPreferenceConstants.savedHours, time.hour);
    await prefs.setInt(SharedPreferenceConstants.savedMinutes, time.minute);
  }
}

class DailyRemindersScheduler {
  final SharedPreferences prefs;
  final ReminderProvider reminders;

  final DateTime Function() clock;

  DailyRemindersScheduler({
    required this.prefs,
    required this.reminders,
    this.clock = DateTime.now,
  });

  Future<void> _scheduleSeries(
    ReminderSeries series, {
    bool refresh = false,
    AppLocalizations? l10n,
  }) async {
    final localizations = l10n ?? _getFallbackLocalizations();
    final items = <_SeriesItem>[];

    var streakCount = '1';
    var consistencyPercentage = '0';

    try {
      final statsManager = StatsManager();
      await statsManager.initialize();
      final stats = await statsManager.localAllStats;
      streakCount = '${stats.streakCurrent}';
      consistencyPercentage = '${(stats.consistencyScore * 100).round()}';
    } catch (e) {
      AppLogger.w(
        'REMINDER',
        'Failed to fetch stats for daily reminders, using defaults: $e',
      );
    }

    for (var i = 0; i < reminderSeriesCount; i++) {
      final when = series.onDay(i + 1);
      final tzWhen = tz.TZDateTime.from(when, tz.local);
      final copy = _copyForDay(
        i + 1,
        l10n: localizations,
        streakCount: streakCount,
        consistencyPercentage: consistencyPercentage,
      );
      items.add(
        _SeriesItem(
          id: reminderSeriesBaseId + i,
          when: tzWhen,
          title: copy.$1,
          body: copy.$2,
          payload: '{}',
        ),
      );
    }

    final day30When = series.onDay(30);
    final day30TzWhen = tz.TZDateTime.from(day30When, tz.local);
    final day30Copy = _copyForDay(
      30,
      l10n: localizations,
      streakCount: streakCount,
      consistencyPercentage: consistencyPercentage,
    );
    items.add(
      _SeriesItem(
        id: reminderSeriesBaseId + reminderSeriesCount,
        when: day30TzWhen,
        title: day30Copy.$1,
        body: day30Copy.$2,
        payload: '{}',
      ),
    );

    AppLogger.d(
      'REMINDER',
      'Scheduling daily reminder series from anchor: ${series.onDay(1)}',
    );

    await _writeReminders(() => _replaceSeries(items, series, refresh));
  }

  Future<void> _replaceSeries(
    List<_SeriesItem> items,
    ReminderSeries series,
    bool refresh,
  ) async {
    if (prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) ==
            false ||
        prefs.getInt(SharedPreferenceConstants.savedHours) != series.hour ||
        prefs.getInt(SharedPreferenceConstants.savedMinutes) != series.minute) {
      return;
    }
    // A completion may have been acknowledged before this runs. Replace
    // the same 16 IDs in place so process exit cannot erase the series.
    if (!refresh) {
      try {
        await reminders.cancelReminderSeries();
      } catch (e, s) {
        AppLogger.e(
          'REMINDER',
          'Error cancelling daily reminder series before rescheduling: $e',
          s,
        );
      }
    }
    try {
      await reminders.cancelDailyNotification();
    } catch (e, s) {
      AppLogger.e(
        'REMINDER',
        'Error cancelling daily notification before rescheduling: $e',
        s,
      );
    }

    if (prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) ==
        false) {
      return;
    }
    final scheduledReminders = items
        .map(
          (e) => ScheduledReminder(
            id: e.id,
            scheduledDate: e.when,
            title: e.title,
            body: e.body,
            payload: e.payload,
          ),
        )
        .toList();

    try {
      await reminders.scheduleReminderSeries(scheduledReminders);
      AppLogger.d(
        'REMINDER',
        'Successfully scheduled ${items.length} daily reminders',
      );
    } catch (e, s) {
      AppLogger.e('REMINDER', 'Error scheduling daily reminder series: $e', s);
    }
  }

  Future<void> rescheduleAfterSession({
    required int endMs,
    required int durationMs,
    AppLocalizations? l10n,
  }) async {
    final savedHour = prefs.getInt(SharedPreferenceConstants.savedHours);
    final savedMinute = prefs.getInt(SharedPreferenceConstants.savedMinutes);
    final series = ReminderSeries.afterSession(
      endMs: endMs,
      durationMs: durationMs,
      savedHour: savedHour,
      savedMinute: savedMinute,
    );
    // Replaying a deleted completion can leave only very old history.
    // Even a partially expired series can erase every near-term reminder.
    if (!series.onDay(1).isAfter(clock())) return;
    if (savedHour == null || savedMinute == null) {
      await prefs.setInt(SharedPreferenceConstants.savedHours, series.hour);
      await prefs.setInt(SharedPreferenceConstants.savedMinutes, series.minute);
    }
    await _scheduleSeries(series, refresh: true, l10n: l10n);
  }

  (String, String) _copyForDay(
    int day, {
    required AppLocalizations l10n,
    String streakCount = '1',
    String consistencyPercentage = '0',
  }) {
    switch (day) {
      case 1:
        final variants = <(String, String)>[
          (l10n.reminderDay1TitleVar1, l10n.reminderDay1BodyVar1(streakCount)),
          (
            l10n.reminderDay1TitleVar2,
            l10n.reminderDay1BodyVar2(consistencyPercentage),
          ),
          (l10n.reminderDay1TitleVar3, l10n.reminderDay1BodyVar3),
          (l10n.reminderDay1TitleVar4, l10n.reminderDay1BodyVar4),
          (l10n.reminderDay1TitleVar5, l10n.reminderDay1BodyVar5),
        ];
        final idx = DateTime.now().day % variants.length;
        return variants[idx];
      case 2:
        final variants = [
          (l10n.reminderDay2TitleVar1, l10n.reminderDay2BodyVar1),
          (l10n.reminderDay2TitleVar2, l10n.reminderDay2BodyVar2),
          (l10n.reminderDay2TitleVar3, l10n.reminderDay2BodyVar3),
          (l10n.reminderDay2TitleVar4, l10n.reminderDay2BodyVar4),
          (l10n.reminderDay2TitleVar5, l10n.reminderDay2BodyVar5),
        ];
        final idx = (DateTime.now().day + 1) % variants.length;
        return variants[idx];
      case 3:
        final variants = [
          (l10n.reminderDay3TitleVar1, l10n.reminderDay3BodyVar1),
          (l10n.reminderDay3TitleVar2, l10n.reminderDay3BodyVar2),
          (l10n.reminderDay3TitleVar3, l10n.reminderDay3BodyVar3),
          (l10n.reminderDay3TitleVar4, l10n.reminderDay3BodyVar4),
          (l10n.reminderDay3TitleVar5, l10n.reminderDay3BodyVar5),
        ];
        final idx = (DateTime.now().day + 2) % variants.length;
        return variants[idx];
      case 4:
        return (l10n.reminderDay4Title, l10n.reminderDay4Body);
      case 5:
        return (l10n.reminderDay5Title, l10n.reminderDay5Body);
      case 6:
        return (l10n.reminderDay6Title, l10n.reminderDay6Body);
      case 7:
        return (l10n.reminderDay7Title, l10n.reminderDay7Body);
      case 8:
        return (l10n.reminderDay8Title, l10n.reminderDay8Body);
      case 9:
        return (l10n.reminderDay9Title, l10n.reminderDay9Body);
      case 10:
        return (l10n.reminderDay10Title, l10n.reminderDay10Body);
      case 11:
        return (l10n.reminderDay11Title, l10n.reminderDay11Body);
      case 12:
        return (l10n.reminderDay12Title, l10n.reminderDay12Body);
      case 13:
        return (l10n.reminderDay13Title, l10n.reminderDay13Body);
      case 14:
        return (l10n.reminderDay14Title, l10n.reminderDay14Body);
      case 15:
        return (l10n.reminderDay15Title, l10n.reminderDay15Body);
      case 30:
        return (l10n.reminderDay30Title, l10n.reminderDay30Body);
      default:
        return (l10n.reminderDay11Title, l10n.reminderDay11Body);
    }
  }

  AppLocalizations _getFallbackLocalizations() {
    // For background operations where we don't have a BuildContext,
    // we return a fallback that should work for most cases
    // This is a simple implementation - in a production app you might
    // want to store the user's language preference and load accordingly
    return AppLocalizationsEn();
  }
}

class _SeriesItem {
  final int id;
  final tz.TZDateTime when;
  final String title;
  final String body;
  final String payload;

  _SeriesItem({
    required this.id,
    required this.when,
    required this.title,
    required this.body,
    required this.payload,
  });
}

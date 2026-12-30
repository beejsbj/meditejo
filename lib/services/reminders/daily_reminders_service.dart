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

// Settings and completion refreshes share 16 fixed notification IDs. A
// platform reply can be lost. Never make a newer choice wait for that
// reply. If it does arrive late, restore only its ID to the latest choice.
int _generation = 0;
_ReminderPlan? _desired;

class _ReminderPlan {
  final List<ScheduledReminder> items;
  final DateTime Function() clock;
  _ReminderPlan(this.items, this.clock);
}

Future<void> _writeSlot(ReminderProvider reminders, int index) async {
  _ReminderPlan? target;
  do {
    target = _desired;
    final id = reminderSeriesBaseId + index;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        // A superseded write may finish after its replacement already
        // fired. Cancel that ID instead of trying to install a past date.
        if (target == null ||
            !target.items[index].scheduledDate.isAfter(target.clock())) {
          await reminders.cancelReminder(id);
        } else {
          await reminders.scheduleReminder(target.items[index]);
        }
        break;
      } catch (e, s) {
        AppLogger.e('REMINDER', 'Failed to update reminder $id', e, s);
        if (!identical(target, _desired)) break;
      }
    }
  } while (!identical(target, _desired));
}

// The platform can apply one ID but lose its reply. Dispatch the other
// IDs independently. Bound the UI wait, leaving late writes attached to
// their reconciliation and retrying just the outstanding IDs once.
Future<void> _writeSeries(ReminderProvider reminders) async {
  final target = _desired;
  final pending = {for (var i = 0; i <= reminderSeriesCount; i++) i};
  final writes = Future.wait<void>([
    reminders.cancelDailyNotification(),
    for (final i in pending)
      _writeSlot(reminders, i).whenComplete(() => pending.remove(i)),
  ]);
  try {
    await writes.timeout(const Duration(seconds: 2));
  } on TimeoutException {
    AppLogger.w(
      'REMINDER',
      'Notification reply delayed for ${pending.length} IDs',
    );
    if (identical(target, _desired)) {
      for (final i in pending) {
        unawaited(_writeSlot(reminders, i));
      }
    }
  }
}

class DailyRemindersService {
  static int get revision => _generation;

  final SharedPreferences prefs;
  final ReminderProvider reminders;
  final DateTime Function() clock;

  final VoidCallback? onChoiceSaved;

  DailyRemindersService({
    this.onChoiceSaved,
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
    final generation = ++_generation;
    await Future.wait<void>([
      prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true),
      prefs.setInt(SharedPreferenceConstants.savedHours, time.hour),
      prefs.setInt(SharedPreferenceConstants.savedMinutes, time.minute),
      prefs.setInt(
        SharedPreferenceConstants.reminderChosenAt,
        clock().millisecondsSinceEpoch,
      ),
    ]);
    if (generation != _generation) return series.onDay(1);
    onChoiceSaved?.call();
    final scheduler = DailyRemindersScheduler(
      prefs: prefs,
      reminders: reminders,
      clock: clock,
    );
    return scheduler._scheduleSeries(series, l10n: l10n);
  }

  Future<void> disable() async {
    final generation = ++_generation;
    _desired = null;
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, false);
    if (generation != _generation) return;
    onChoiceSaved?.call();
    await _writeSeries(reminders);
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

  Future<DateTime> _scheduleSeries(
    ReminderSeries series, {
    AppLocalizations? l10n,
    bool Function()? stillCurrent,
    bool preserveAnchor = false,
  }) async {
    final generation = _generation;
    final localizations = l10n ?? _getFallbackLocalizations();
    final items = <ScheduledReminder>[];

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

    // Stats and preferences can take us across the selected minute.
    final now = clock();
    if (!preserveAnchor && !series.onDay(1).isAfter(now)) {
      series = ReminderSeries.next(
        now.add(const Duration(milliseconds: 1)),
        series.hour,
        series.minute,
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
        ScheduledReminder(
          id: reminderSeriesBaseId + i,
          scheduledDate: tzWhen,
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
      ScheduledReminder(
        id: reminderSeriesBaseId + reminderSeriesCount,
        scheduledDate: day30TzWhen,
        title: day30Copy.$1,
        body: day30Copy.$2,
        payload: '{}',
      ),
    );

    AppLogger.d(
      'REMINDER',
      'Scheduling daily reminder series from anchor: ${series.onDay(1)}',
    );

    // A newer completion can finish while recovery reads the stats.
    if (generation != _generation ||
        stillCurrent?.call() == false ||
        prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) ==
            false ||
        prefs.getInt(SharedPreferenceConstants.savedHours) != series.hour ||
        prefs.getInt(SharedPreferenceConstants.savedMinutes) != series.minute) {
      return series.onDay(1);
    }
    // Replace the IDs in place. An interrupted refresh must not
    // delete the entire previous schedule before the first write.
    _desired = _ReminderPlan(items, clock);
    await _writeSeries(reminders);
    return series.onDay(1);
  }

  Future<void> rescheduleAfterSession({
    required int endMs,
    required int durationMs,
    AppLocalizations? l10n,
  }) async {
    final generation = _generation;
    // A retained receipt may predate an explicit reminder choice, even
    // across a relaunch. Ignore an obsolete future date after clock repair.
    final chosen = prefs.getInt(SharedPreferenceConstants.reminderChosenAt);
    if (chosen != null &&
        endMs < chosen &&
        chosen <= clock().millisecondsSinceEpoch) {
      return;
    }
    final savedHour = prefs.getInt(SharedPreferenceConstants.savedHours);
    final savedMinute = prefs.getInt(SharedPreferenceConstants.savedMinutes);
    final series = ReminderSeries.afterSession(
      endMs: endMs,
      durationMs: durationMs,
      savedHour: savedHour,
      savedMinute: savedMinute,
    );
    final now = clock();
    bool Function()? stillCurrent;
    var preserveAnchor = false;
    if (!series.onDay(1).isAfter(now)) {
      // Late recovery must neither install past dates nor discard the
      // remaining ones. Preserve an intact replacement (e.g. after deletion).
      if (!series.onDay(30).isAfter(now)) return;
      final previous = _desired;
      stillCurrent = () => identical(previous, _desired);
      // Delivered dates naturally drop out of the pending list. Only a
      // completely missing series restarts at day one. For a partial repair
      // keep the original day numbers and final date.
      final Set<int> pending;
      try {
        pending = await reminders.pendingSeriesIds().timeout(
          const Duration(seconds: 2),
        );
      } catch (e) {
        AppLogger.w('REMINDER', 'Could not check pending dates: $e');
        return;
      }
      if (generation != _generation || !stillCurrent()) return;
      final checkedAt = clock();
      if (!series.onDay(30).isAfter(checkedAt)) return;
      preserveAnchor = pending.isNotEmpty;
      if (preserveAnchor) {
        final missing = {
          for (var i = 0; i <= reminderSeriesCount; i++)
            if (series
                .onDay(i == reminderSeriesCount ? 30 : i + 1)
                .isAfter(checkedAt))
              reminderSeriesBaseId + i,
        }..removeAll(pending);
        if (missing.isEmpty) return;
      }
    }
    if (savedHour == null || savedMinute == null) {
      await Future.wait<void>([
        prefs.setInt(SharedPreferenceConstants.savedHours, series.hour),
        prefs.setInt(SharedPreferenceConstants.savedMinutes, series.minute),
      ]);
    }
    if (generation == _generation) {
      await _scheduleSeries(
        series,
        l10n: l10n,
        stillCurrent: stillCurrent,
        preserveAnchor: preserveAnchor,
      );
    }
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

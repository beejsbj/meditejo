import 'dart:async';
import 'dart:convert';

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
// The preference cache exposes true before the platform accepts it. A
// second choice or a replay must not take that value as a saved preference.
({int generation, bool? previous})? _enabling;
int _timeWrites = 0;
bool get _savingChoice =>
    _enabling?.generation == _generation || _timeWrites > 0;
int _writesInFlight = 0;
_ReminderPlan? _desired;

class _ReminderPlan {
  final List<ScheduledReminder> items;
  final DateTime Function() clock;
  final int? endMs;
  final ReminderSeries series;
  _ReminderPlan(this.items, this.clock, this.endMs, this.series);
}

const _pendingSeries = SharedPreferenceConstants.reminderSeriesPending;

String _calendar(ReminderSeries series, DateTime now, {bool choice = false}) =>
    jsonEncode({
      if (choice) 'choice': true,
      'firstAlarm': series.onDay(1).millisecondsSinceEpoch,
      // Two local times can normalize to one first instant in a spring gap.
      'minuteOfDay': series.hour * 60 + series.minute,
      'scheduledAt': now.millisecondsSinceEpoch,
    });

// The preferences cache changes even when storage rejects a write. Never
// acknowledge a failed choice or retry it over a newer one.
Future<void> _save(Future<bool> Function() write) async {
  final generation = _generation;
  if (!await write() && generation == _generation && !await write()) {
    throw StateError('Could not save the reminder choice');
  }
}

// A superseded platform write may commit after the newer choice, even
// after its journal was cleared. The cache tracks dispatch order. Restore
// that value when the old reply arrives, without acknowledging a new choice.
Future<void> _saveChoice(
  SharedPreferences prefs,
  String key,
  Object? value,
) async {
  while (true) {
    final writing = value;
    await _save(
      () => switch (writing) {
        final bool flag => prefs.setBool(key, flag),
        final String payload => prefs.setString(key, payload),
        null => prefs.remove(key),
        _ => throw ArgumentError.value(writing),
      },
    );
    value = prefs.get(key);
    if (value == writing) return;
  }
}

Future<void> _saveTime(
  SharedPreferences prefs,
  int minutes,
  int chosenAt,
) async {
  final fields = {
    SharedPreferenceConstants.savedHours: minutes ~/ 60,
    SharedPreferenceConstants.savedMinutes: minutes % 60,
    SharedPreferenceConstants.reminderChosenAt: chosenAt,
  };
  // An older field can reach disk even after a newer choice returned.
  // Retain that newer choice until a fresh check can repair it.
  final generation = _generation;
  _timeWrites++;
  try {
    await Future.wait([
      for (final field in fields.entries)
        _save(() => prefs.setInt(field.key, field.value)),
    ]);
  } finally {
    _timeWrites--;
    // If this write landed last, undo its stale fields before returning.
    // The newer journal also survives a kill during this correction.
    if (generation != _generation &&
        !_savingChoice &&
        prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) == true) {
      if (_calendarData(prefs.getString(_pendingSeries)) case {
        'choice': true,
        'minuteOfDay': final int newer,
        'scheduledAt': final int at,
      }) {
        await _saveTime(prefs, newer, at);
      }
    }
  }
}

Future<void> _retainSeries(SharedPreferences prefs, String payload) async {
  if (!await prefs.setString(_pendingSeries, payload)) {
    throw StateError('Could not retain the reminder calendar');
  }
}

// A restarted series can use the same IDs for later dates. Keep the
// first and scheduling times locally, without the listening receipt.
Object? _calendarData(String? payload) {
  try {
    return payload == null ? null : jsonDecode(payload);
  } on FormatException {
    // An untagged legacy alarm still occupies its slot.
    return null;
  }
}

int? _firstAlarm(String? payload, {DateTime? by, ReminderSeries? series}) {
  final data = _calendarData(payload);
  if (data case {'firstAlarm': final int ms}) {
    if (series != null &&
        data['minuteOfDay'] != series.hour * 60 + series.minute) {
      return null;
    }
    if (data case {'scheduledAt': final int at}) {
      if (by != null && at > by.millisecondsSinceEpoch) return null;
    }
    return ms;
  }
  return null;
}

Future<void> _writeSlot(
  ReminderProvider reminders,
  int index, [
  VoidCallback? incomplete,
]) async {
  _ReminderPlan? target;
  do {
    target = _desired;
    final id = reminderSeriesBaseId + index;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        if (target == null) {
          await reminders.cancelReminder(id);
        } else if (target.items[index].scheduledDate.isAfter(target.clock())) {
          await reminders.scheduleReminder(target.items[index]);
        } else {
          // An inexact alarm may still be waiting after its nominal time.
          // Only cancel a demonstrably superseded write to this ID.
          final installed = await reminders.pendingSeries();
          final expected = _firstAlarm(target.items[index].payload);
          // An untagged slot cannot belong to this tagged replacement.
          if (identical(target, _desired) &&
              expected != null &&
              installed.containsKey(id) &&
              _firstAlarm(installed[id], series: target.series) != expected) {
            await reminders.cancelReminder(id);
          }
        }
        break;
      } catch (e, s) {
        AppLogger.e('REMINDER', 'Failed to update reminder $id', e, s);
        if (!identical(target, _desired)) break;
        if (attempt == 1) incomplete?.call();
      }
    }
  } while (!identical(target, _desired));
}

// The platform can apply one ID but lose its reply. Dispatch the other
// IDs independently. Bound the UI wait, leaving late writes attached to
// their reconciliation and retrying just the outstanding IDs once.
Future<void> _writeSeries(
  ReminderProvider reminders, [
  Set<int>? repair,
  VoidCallback? incomplete,
]) async {
  final target = _desired;
  final pending = repair ?? {for (var i = 0; i <= reminderSeriesCount; i++) i};
  Future<void> write(int index) {
    _writesInFlight++;
    return _writeSlot(reminders, index, incomplete).whenComplete(() {
      _writesInFlight--;
      pending.remove(index);
    });
  }

  final writes = Future.wait<void>([
    reminders.cancelDailyNotification(),
    for (final i in pending) write(i),
  ]);
  try {
    await writes.timeout(const Duration(seconds: 2));
  } on TimeoutException {
    incomplete?.call();
    AppLogger.w(
      'REMINDER',
      'Notification reply delayed for ${pending.length} IDs',
    );
    if (identical(target, _desired)) {
      for (final i in pending) {
        unawaited(write(i));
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
    const enabled = SharedPreferenceConstants.dailyReminderEnabled;
    final pending = _enabling;
    final previous = pending != null && pending.generation == _generation
        ? pending.previous
        : prefs.getBool(enabled);
    final generation = ++_generation;
    final now = clock();
    final payload = _calendar(series, now, choice: true);
    final previousPayload = prefs.getString(_pendingSeries);
    _enabling = (generation: generation, previous: previous);
    try {
      await _saveChoice(prefs, _pendingSeries, payload);
      if (generation != _generation) return series.onDay(1);
      if (previous != true) await _saveChoice(prefs, enabled, true);
    } catch (_) {
      if (generation == _generation) {
        await Future.wait([
          if (prefs.getBool(enabled) != previous)
            previous == null
                ? prefs.remove(enabled)
                : prefs.setBool(enabled, previous),
          previousPayload == null
              ? prefs.remove(_pendingSeries)
              : prefs.setString(_pendingSeries, previousPayload),
        ]);
      }
      rethrow;
    } finally {
      if (_enabling?.generation == generation) _enabling = null;
    }
    if (generation != _generation) return series.onDay(1);
    // A time alone enables reminders on older installs. Save it only once
    // the enabled flag is durable.
    await _saveTime(
      prefs,
      time.hour * 60 + time.minute,
      now.millisecondsSinceEpoch,
    );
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
    // The disabled preference itself is the durable cancellation request.
    // A crash between two independent writes must not orphan an alarm.
    const enabled = SharedPreferenceConstants.dailyReminderEnabled;
    await _saveChoice(prefs, enabled, false);
    if (generation != _generation) return;
    onChoiceSaved?.call();
    await _cancelPending(prefs, reminders);
  }
}

// A stale write can reach the OS even after disable returned successfully.
Future<void> _cancelPending(
  SharedPreferences prefs,
  ReminderProvider reminders,
) async {
  final generation = _generation;
  _desired = null;
  await _writeSeries(reminders);
  if (generation == _generation &&
      _desired == null &&
      prefs.getString(_pendingSeries) != null) {
    await prefs.remove(_pendingSeries);
  }
}

class DailyRemindersScheduler {
  final SharedPreferences prefs;
  final ReminderProvider reminders;

  final DateTime Function() clock;

  final VoidCallback? onIncomplete;
  final VoidCallback? onChoiceRepaired;

  DailyRemindersScheduler({
    this.onIncomplete,
    this.onChoiceRepaired,
    required this.prefs,
    required this.reminders,
    this.clock = DateTime.now,
  });

  Future<DateTime> _scheduleSeries(
    ReminderSeries series, {
    AppLocalizations? l10n,
    bool Function()? stillCurrent,
    Map<int, String?>? installed,
    bool firstOnly = false,
    bool refreshFirstCopy = false,
    int? endMs,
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
    if (installed == null && !series.onDay(1).isAfter(now)) {
      series = ReminderSeries.next(
        now.add(const Duration(milliseconds: 1)),
        series.hour,
        series.minute,
      );
    }

    final first = series.onDay(1).millisecondsSinceEpoch;
    final payload = firstOnly
        ? installed![reminderSeriesBaseId]!
        : _calendar(series, now);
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
          payload: payload,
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
        payload: payload,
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
    final plan = _desired = _ReminderPlan(items, clock, endMs, series);
    Set<int>? repair;
    if (firstOnly) {
      repair = {0};
    } else if (installed != null) {
      repair = {};
      for (final (index, item) in items.indexed) {
        // A clock correction can strand future alarms on IDs already
        // elapsed in this calendar. Recheck ownership before cancelling.
        final prior = installed[item.id];
        // A pending completion can change streak or consistency without
        // moving the calendar. Only day one uses that text. Leave an
        // elapsed inexact notification alone even if its text is older.
        if (((!installed.containsKey(item.id) ||
                    (refreshFirstCopy && index == 0)) &&
                item.scheduledDate.isAfter(now)) ||
            (installed.containsKey(item.id) &&
                _firstAlarm(prior, series: series) != first)) {
          repair.add(index);
        }
      }
    }
    // Older writes can still commit after all our own replies, even if
    // both corrections fail. Keep this calendar for a fresh OS snapshot.
    var complete = _writesInFlight == 0 && _timeWrites == 0;
    if (!complete) onIncomplete?.call();
    if (repair == null || repair.isNotEmpty) {
      // No installed tag may survive until launch. Keep the intended first
      // alarm before dispatch, including a restart after the first date passed.
      if (!firstOnly &&
          _firstAlarm(
                prefs.getString(_pendingSeries),
                by: now,
                series: series,
              ) !=
              first) {
        await _retainSeries(prefs, payload);
        if (generation != _generation || !identical(plan, _desired)) {
          return series.onDay(1);
        }
      }
      await _writeSeries(reminders, repair, () {
        complete = false;
        onIncomplete?.call();
      });
    }
    if (complete &&
        !firstOnly &&
        generation == _generation &&
        identical(plan, _desired) &&
        prefs.getString(_pendingSeries) != null) {
      await prefs.remove(_pendingSeries);
    }
    return series.onDay(1);
  }

  // The cache can contain a rejected value. Before either a completion
  // or launch can consume the marker, confirm all three fields on disk.
  Future<void>? _finishChoice(String? payload) {
    if (_calendarData(payload) case {
      'choice': true,
      'minuteOfDay': final int minutes,
      'scheduledAt': final int at,
    }) {
      if (prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) !=
          true) {
        // Interrupted before enabling. Leave any legacy saved time alone.
        return prefs.remove(_pendingSeries);
      }
      final generation = _generation;
      return _saveTime(prefs, minutes, at).then((_) {
        if (generation == _generation) onChoiceRepaired?.call();
      });
    }
    return null;
  }

  /// Settings can leave work even when there is no completion to replay.
  Future<void> retryPendingSeries({AppLocalizations? l10n}) async {
    if (_savingChoice) return;
    final payload = prefs.getString(_pendingSeries);
    final enabled = prefs.getBool(
      SharedPreferenceConstants.dailyReminderEnabled,
    );
    if (enabled == false) {
      final revision = _generation;
      // Upgrades can still have the single recurring daily notification.
      final pending = await reminders
          .pendingSeries(includeDaily: true)
          .timeout(const Duration(seconds: 2));
      if (revision != _generation) return;
      if (pending.isNotEmpty || payload != null) {
        await _cancelPending(prefs, reminders);
      }
      return;
    }
    if (payload == null) return;
    final generation = _generation;
    final previous = _desired;
    bool current() =>
        generation == _generation &&
        identical(previous, _desired) &&
        prefs.getString(_pendingSeries) == payload;
    final repair = _finishChoice(payload);
    if (repair != null) {
      await repair;
      if (!current()) return;
    }
    final now = clock();
    final hour = prefs.getInt(SharedPreferenceConstants.savedHours);
    final minute = prefs.getInt(SharedPreferenceConstants.savedMinutes);
    if (hour == null || minute == null) {
      await prefs.remove(_pendingSeries);
      return;
    }
    // A rewind invalidates the anchor, not the user's saved choice.
    final first = _firstAlarm(payload, by: now);
    var series = first == null
        ? ReminderSeries.next(now, hour, minute)
        : ReminderSeries.withFirst(
            DateTime.fromMillisecondsSinceEpoch(first),
            hour,
            minute,
          );
    if (first != null && _firstAlarm(payload, series: series) == null) {
      series = ReminderSeries.next(now, hour, minute);
    }
    if (!series.onDay(30).isAfter(now)) {
      await prefs.remove(_pendingSeries);
      return;
    }

    final installed = await reminders.pendingSeries().timeout(
      const Duration(seconds: 2),
    );
    if (!current()) return;
    await _scheduleSeries(
      series,
      l10n: l10n,
      stillCurrent: current,
      installed: installed,
      endMs: previous?.endMs,
    );
  }

  Future<void> rescheduleAfterSession({
    required int endMs,
    required int durationMs,
    bool manualEdit = false,
    bool recovering = false,
    AppLocalizations? l10n,
  }) async {
    final generation = _generation;
    if (_savingChoice) {
      onIncomplete?.call();
      return;
    }
    final previous = _desired;
    final repair = _finishChoice(prefs.getString(_pendingSeries));
    if (repair != null) {
      try {
        await repair;
      } catch (e) {
        onIncomplete?.call();
        AppLogger.w('REMINDER', 'Could not finish reminder choice: $e');
        return;
      }
      if (generation != _generation) return;
    }
    // A retained receipt may predate an explicit reminder choice, even
    // across a relaunch. Ignore an obsolete future date after clock repair.
    final chosen = prefs.getInt(SharedPreferenceConstants.reminderChosenAt);
    final beforeChoice =
        chosen != null &&
        endMs < chosen &&
        chosen <= clock().millisecondsSinceEpoch;
    if (beforeChoice && !manualEdit) return;
    final savedHour = prefs.getInt(SharedPreferenceConstants.savedHours);
    final savedMinute = prefs.getInt(SharedPreferenceConstants.savedMinutes);
    var series = ReminderSeries.afterSession(
      endMs: endMs,
      durationMs: durationMs,
      savedHour: savedHour,
      savedMinute: savedMinute,
    );
    final now = clock();
    // Yesterday's manual edit can postdate the user's choice and still
    // predate a newer calendar, even with today's alarm ahead of us.
    final copyOnly =
        manualEdit &&
        (beforeChoice ||
            endMs <
                DateTime(now.year, now.month, now.day).millisecondsSinceEpoch);
    bool stillCurrent() {
      final currentEnd = _desired?.endMs;
      return identical(previous, _desired) ||
          (currentEnd != null && currentEnd < endMs);
    }

    Map<int, String?>? installed;
    if (copyOnly || recovering || !series.onDay(1).isAfter(now)) {
      // Late recovery must neither install past dates nor discard the
      // remaining ones. Preserve an intact replacement (e.g. after deletion).
      if (!copyOnly && !series.onDay(30).isAfter(now)) return;
      // Delivered dates naturally drop out of the pending list. Only a
      // completely missing series restarts at day one. For a partial repair
      // keep the original day numbers and final date.
      final Map<int, String?> pending;
      try {
        pending = await reminders.pendingSeries().timeout(
          const Duration(seconds: 2),
        );
      } catch (e) {
        onIncomplete?.call();
        AppLogger.w('REMINDER', 'Could not check pending dates: $e');
        return;
      }
      if (generation != _generation || !stillCurrent()) return;
      final checkedAt = clock();
      if (copyOnly) {
        // Only day one can include streak or consistency. A manual edit
        // changes those values now, even if the session date is old.
        final first = _firstAlarm(pending[reminderSeriesBaseId], by: checkedAt);
        if (first == null ||
            first <= checkedAt.millisecondsSinceEpoch ||
            savedHour == null ||
            savedMinute == null) {
          return;
        }
        // An earlier platform write can still be settling. Never revive
        // that calendar over the live plan for a different first alarm.
        if (previous != null &&
            previous.items.first.scheduledDate.millisecondsSinceEpoch !=
                first) {
          return;
        }
        await _scheduleSeries(
          ReminderSeries.withFirst(
            DateTime.fromMillisecondsSinceEpoch(first),
            savedHour,
            savedMinute,
          ),
          l10n: l10n,
          stillCurrent: () => identical(previous, _desired),
          installed: pending,
          firstOnly: true,
          endMs: previous?.endMs,
        );
        return;
      }
      if (!series.onDay(30).isAfter(checkedAt)) return;
      if (pending.isNotEmpty) {
        // Leave an unrelated untagged series together on late replay.
        // A pending completion refresh can predate the first tagged write.
        if (!recovering &&
            pending.values.every((value) => _firstAlarm(value) == null)) {
          return;
        }
        installed = pending;
        // A cold retry after an empty-queue restart must use that actual
        // calendar, even when one of the replacement dates is missing.
        // A valid restart begins today or tomorrow. Ignore a later
        // calendar left behind by a clock correction.
        final limit = DateTime(
          checkedAt.year,
          checkedAt.month,
          checkedAt.day + 2,
        );
        for (final payload in pending.values.toSet()) {
          // Even tomorrow's series may have been installed after the
          // corrected clock (for example at noon before a rewind to 9).
          final first = _firstAlarm(payload, by: checkedAt);
          if (first == null ||
              first <= series.onDay(1).millisecondsSinceEpoch ||
              first >= limit.millisecondsSinceEpoch) {
            continue;
          }
          series = ReminderSeries.withFirst(
            DateTime.fromMillisecondsSinceEpoch(first),
            series.hour,
            series.minute,
          );
        }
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
        installed: installed,
        refreshFirstCopy: recovering,
        endMs: endMs,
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

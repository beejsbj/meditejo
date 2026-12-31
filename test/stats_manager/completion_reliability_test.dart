import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/local_audio_completed.dart';
import 'package:medito/services/reminders/reminder_series.dart';
import 'package:medito/services/reminders/daily_reminders_service.dart';
import 'package:medito/providers/notification/reminder_provider.dart';
import 'package:medito/utils/stats_manager.dart';
import 'package:medito/utils/stats_updater.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/stats_preferences_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = StatsManager();
  final now = DateTime(2026, 10, 15, 12);
  const statsKey = SharedPreferenceConstants.localAllStatsKey;
  late SharedPreferences prefs;
  late StatsPreferencesStore store;

  Map<String, dynamic> payload({
    String id = 'new',
    int? end,
    int duration = 600000,
  }) => {
    TypeConstants.trackIdKey: id,
    TypeConstants.timestampIdKey: end ?? now.millisecondsSinceEpoch,
    TypeConstants.durationIdKey: duration,
  };

  Future<void> restart() async {
    manager.resetForTesting();
    manager.setCurrentDateForTesting(now);
    await prefs.reload();
  }

  setUp(() async {
    manager.resetForTesting();
    manager.setCurrentDateForTesting(now);
    store = StatsPreferencesStore.install({});
    prefs = await SharedPreferences.getInstance();
    healthSyncOverride = (_) async {};
  });

  tearDown(() async {
    await pendingCompletionReminders;
    healthSyncOverride = null;
    manager.resetForTesting();
  });

  test(
    'normal completion survives restart and replays exactly once across midnight',
    () async {
      final event = payload(
        end: DateTime(2026, 10, 15, 0, 3).millisecondsSinceEpoch,
      );
      expect(await handleStats(event), isTrue);
      await restart();
      expect(await handleStats(event), isTrue);
      final stats = await manager.localAllStats;
      expect(stats.totalTracksCompleted, 1);
      expect(stats.totalTimeListened, 600000);
      expect(
        stats.audioCompleted!.single.timestamp,
        DateTime(2026, 10, 14, 23, 53).millisecondsSinceEpoch,
      );
      expect(stats.completionReceipts, [
        jsonEncode(['completion', 'new', event[TypeConstants.timestampIdKey]]),
      ]);
    },
  );

  test(
    'repeated play-throughs persist distinct receipts without new sessions',
    () async {
      final event = payload();
      expect(await handleStats(event), isTrue);
      // Even identical track/timestamp values cannot collide across event kinds.
      expect(await handleRepeatPlaythrough(event), isTrue);
      await restart();
      expect(await handleRepeatPlaythrough(event), isTrue);
      final next = payload(end: now.millisecondsSinceEpoch + 600000);
      expect(await handleRepeatPlaythrough(next), isTrue);
      await restart();
      expect(await handleStats(event), isTrue);
      expect(await handleRepeatPlaythrough(next), isTrue);
      final stats = await manager.localAllStats;
      expect(stats.totalTracksCompleted, 1);
      expect(stats.audioCompleted, hasLength(1));
      expect(stats.totalTimeListened, 1800000);
      expect(stats.completionReceipts, hasLength(3));
    },
  );

  test('replaying two plays then a repeat keeps the original day', () async {
    final today = now.millisecondsSinceEpoch;
    final yesterday = now
        .subtract(const Duration(days: 1))
        .millisecondsSinceEpoch;
    final first = handleStats(payload(end: yesterday));
    final second = handleStats(payload(end: today));
    final repeat = handleRepeatPlaythrough(
      payload(end: yesterday + 600000),
      retainedUntilAcknowledged: true,
    );
    expect(await Future.wait([first, second, repeat]), [true, true, true]);
    await restart();
    final stats = await manager.localAllStats;
    expect(stats.totalTracksCompleted, 2);
    expect(stats.totalTimeListened, 1800000);
    expect(
      {
        for (final entry in stats.audioCompleted!)
          entry.timestamp: entry.durationMs,
      },
      {yesterday: 1200000, today: 600000},
    );
  });

  test(
    'a repeat before midnight cannot attach to a later backdated play',
    () async {
      final midnight = DateTime(2026, 10, 15).millisecondsSinceEpoch;
      final first = midnight - 1800000;
      expect(await handleStats(payload(end: first)), isTrue);
      expect(await handleStats(payload(end: midnight + 511000)), isTrue);
      await restart();
      expect(
        await handleRepeatPlaythrough(
          payload(end: midnight - 30000),
          retainedUntilAcknowledged: true,
        ),
        isTrue,
      );
      final entries = (await manager.localAllStats).audioCompleted!;
      expect(
        entries.singleWhere((e) => e.timestamp == first).durationMs,
        1200000,
      );
      expect(
        entries.singleWhere((e) => e.timestamp != first).durationMs,
        600000,
      );
    },
  );

  test(
    'a settled failed first write keeps the retained repeat pending',
    () async {
      final end = now.millisecondsSinceEpoch;
      expect(await handleStats(payload(end: end - 86400000)), isTrue);
      store.onWrite = (key, value, persist) async {
        if (key == 'flutter.$statsKey') return false;
        return persist();
      };
      expect(await handleStats(payload()), isFalse);
      store.onWrite = null;
      final repeat = payload(end: end + 600000);
      Future<bool> replay() =>
          handleRepeatPlaythrough(repeat, retainedUntilAcknowledged: true);
      expect(await replay(), isFalse);
      expect(await handleStats(payload()), isTrue);
      expect(await replay(), isTrue);
      expect(await replay(), isTrue);
      await restart();
      final stats = await manager.localAllStats;
      expect(stats.totalTimeListened, 1800000);
      expect(
        stats.audioCompleted!.singleWhere((e) => e.timestamp == end).durationMs,
        1200000,
      );
    },
  );

  for (final gap in [300000, 400000]) {
    test(
      'failed later 2x play cannot hold an earlier repeat ($gap ms)',
      () async {
        final end = DateTime(2026, 10, 14, 23, 58).millisecondsSinceEpoch;
        expect(await handleStats(payload(end: end - 600000)), isTrue);
        final later = {
          ...payload(end: end + gap),
          TypeConstants.realDurationIdKey: 300000,
        };
        store.onWrite = (key, value, persist) async {
          if (key == 'flutter.$statsKey') return false;
          return persist();
        };
        expect(await handleStats(later), isFalse);
        store.onWrite = null;
        expect(
          await handleRepeatPlaythrough(
            payload(end: end),
            retainedUntilAcknowledged: true,
          ),
          isTrue,
        );
        expect(
          (await manager.localAllStats).audioCompleted!.single.durationMs,
          1200000,
        );
        expect(await handleStats(later), isTrue);
        await restart();
        expect((await manager.localAllStats).audioCompleted, hasLength(2));
      },
    );
  }

  for (final reversed in [false, true]) {
    test(
      'two first plays can have the same history time (reversed: $reversed)',
      () async {
        final midnight = DateTime(2026, 10, 15).millisecondsSinceEpoch;
        final ends = [midnight - 300000, midnight + 300000];
        for (final end in reversed ? ends.reversed : ends) {
          expect(await handleStats(payload(end: end)), isTrue);
        }
        await restart();
        final stats = await manager.localAllStats;
        expect(stats.totalTimeListened, 1200000);
        expect(stats.audioCompleted, hasLength(2));
        expect(stats.completionReceipts, hasLength(2));
        final removed = stats.audioCompleted!.first;
        final kept = stats.audioCompleted!.last;
        expect(removed.timestamp, kept.timestamp);
        await manager.removeAudioCompleted(removed);
        await restart();
        final after = await manager.localAllStats;
        expect(after.audioCompleted!.single.creditTimeMs, kept.creditTimeMs);
        expect(after.totalTracksCompleted, 1);
        expect(after.totalTimeListened, 600000);
        expect(
          await handleStats(
            payload(end: removed.creditTimeMs ?? removed.timestamp),
          ),
          isTrue,
        );
        expect((await manager.localAllStats).audioCompleted, hasLength(1));
      },
    );
  }

  test(
    'queued iOS repeat waits for its first credit, even when queued first',
    () async {
      final first = now.millisecondsSinceEpoch;
      final repeat = payload(end: first + 600000);
      expect(await handleStats(payload(end: first - 86400000)), isTrue);
      var failed = false;
      store.onWrite = (key, value, persist) async {
        if (key == 'flutter.$statsKey' && !failed) {
          failed = true;
          return false;
        }
        return persist();
      };
      expect(await handleStats(payload()), isFalse);
      expect(
        await handleRepeatPlaythrough(repeat, firstCreditMs: first),
        isFalse,
      );
      await storeTrackCompletion(prefs, {'repeatOf': first, 'repeat': repeat});
      expect(await processPendingCompletedTracks(prefs), 0);
      await storeTrackCompletion(prefs, payload());
      await restart();
      expect(await processPendingCompletedTracks(prefs), 2);
      expect(await processPendingCompletedTracks(prefs), 0);
      await restart();
      final rows = (await manager.localAllStats).audioCompleted!;
      expect(rows.map((r) => r.durationMs), [600000, 1200000]);
      await manager.removeAudioCompleted(rows.first);
      expect((await manager.localAllStats).totalTimeListened, 1200000);
    },
  );

  for (final retained in [false, true]) {
    test(
      'first write fails while a repeat arrives (retained: $retained)',
      () async {
        final started = Completer<void>();
        final release = Completer<void>();
        store.onWrite = (key, value, persist) async {
          if (key != 'flutter.$statsKey' || started.isCompleted) {
            return persist();
          }
          started.complete();
          await release.future;
          return false;
        };
        final first = handleStats(payload());
        await started.future;
        final event = payload(end: now.millisecondsSinceEpoch + 600000);
        final repeat = handleRepeatPlaythrough(
          event,
          retainedUntilAcknowledged: retained,
        );
        release.complete();
        expect(await first, isFalse);
        expect(await repeat, !retained);
        expect(await handleStats(payload()), isTrue);
        if (retained) {
          expect(
            await handleRepeatPlaythrough(
              event,
              retainedUntilAcknowledged: true,
            ),
            isTrue,
          );
        }
        await restart();
        final stats = await manager.localAllStats;
        expect(stats.totalTimeListened, 1200000);
        expect(stats.completionReceipts, hasLength(2));
      },
    );
  }

  for (final persisted in [false, true]) {
    test(
      'an unanswered refresh flag preserves its credit and lets the next through (persisted: $persisted)',
      () async {
        const marker = SharedPreferenceConstants.reminderRefreshPending;
        await prefs.setBool(
          SharedPreferenceConstants.dailyReminderEnabled,
          true,
        );
        await storeTrackCompletion(
          prefs,
          payload(id: 'a', end: now.millisecondsSinceEpoch - 1200000),
        );
        await storeTrackCompletion(prefs, payload(id: 'b'));
        final release = Completer<void>();
        final finished = Completer<void>();
        final health = <String>[];
        healthSyncOverride = (event) async {
          health.add(event[TypeConstants.trackIdKey] as String);
        };
        reminderReschedulerOverride =
            ({required int endMs, required int durationMs}) async {};
        var held = false;
        store.onWrite = (key, value, persist) async {
          if (key != 'flutter.$marker' || held) return persist();
          held = true;
          if (persisted) await persist();
          await release.future;
          if (!persisted) await persist();
          finished.complete();
          return true;
        };
        try {
          final drained = await recoverPreviousSession(
            isIOS: true,
          ).timeout(const Duration(seconds: 5));
          expect(drained, 1);
          expect(health, ['b']);
          expect((await manager.localAllStats).totalTimeListened, 1200000);
          expect(await processPendingCompletedTracks(prefs), 1);
          expect(health, ['b', 'a']);
        } finally {
          release.complete();
          if (held) await finished.future;
          store.onWrite = null;
          await pendingCompletionReminders;
          reminderReschedulerOverride = null;
        }
        for (var launch = 0; launch < 2; launch++) {
          await restart();
          expect(await processPendingCompletedTracks(prefs), 0);
          final stats = await manager.localAllStats;
          expect(stats.totalTimeListened, 1200000);
          expect(stats.completionReceipts, hasLength(2));
          expect(health, ['b', 'a']);
        }
      },
    );
  }

  test('a stalled calendar repair cannot delay cold iOS credit', () async {
    const enabled = SharedPreferenceConstants.dailyReminderEnabled;
    const pending = SharedPreferenceConstants.reminderSeriesPending;
    const hour = SharedPreferenceConstants.savedHours;
    final notifications = _Schedule();
    completionReminderProviderOverride = notifications;
    addTearDown(() => completionReminderProviderOverride = null);
    await storeTrackCompletion(prefs, payload());
    await prefs.setBool(enabled, true);
    await prefs.setString(
      pending,
      jsonEncode({
        'choice': true,
        'minuteOfDay': 1200,
        'scheduledAt': now.millisecondsSinceEpoch,
        'firstAlarm': now.add(const Duration(hours: 8)).millisecondsSinceEpoch,
      }),
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final finished = Completer<void>();
    store.onWrite = (key, value, persist) async {
      if (key != 'flutter.$hour') return persist();
      entered.complete();
      await release.future;
      final result = await persist();
      finished.complete();
      return result;
    };
    var acknowledged = 0;
    try {
      final drain = recoverPreviousSession(isIOS: true);
      await entered.future;
      expect(await drain.timeout(const Duration(seconds: 5)), 1);
      await pendingCompletionReminders;
      expect(prefs.getString(pending), isNotNull);
      expect((await manager.localAllStats).totalTimeListened, 600000);
      await DailyRemindersService(
        prefs: prefs,
        reminders: notifications,
        onChoiceSaved: () => acknowledged++,
      ).disable();
    } finally {
      release.complete();
      await finished.future;
      store.onWrite = null;
    }
    for (var launch = 0; launch < 2; launch++) {
      await restart();
      expect(await processPendingCompletedTracks(prefs), 0);
      final stats = await manager.localAllStats;
      expect(stats.totalTimeListened, 600000);
      expect(stats.completionReceipts, hasLength(1));
      expect(prefs.getBool(enabled), isFalse);
      expect(prefs.getString(pending), isNull);
      expect(acknowledged, 1);
    }
  });

  test('a cold launch finishes an acknowledged reminder refresh', () async {
    const marker = SharedPreferenceConstants.reminderRefreshPending;
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
    final entered = Completer<void>();
    final first = Completer<void>();
    final attempts = <int>[];
    reminderReschedulerOverride =
        ({required int endMs, required int durationMs}) async {
          attempts.add(endMs);
          if (!entered.isCompleted) {
            entered.complete();
            await first.future;
          }
          if (attempts.length == 2) throw StateError('platform unavailable');
        };
    try {
      expect(await handleStats(payload()), isTrue);
      await entered.future;
      await restart();
      expect(prefs.getBool(marker), isTrue);
      await retryCompletionReminders();
      await pendingCompletionReminders;
      expect(prefs.getBool(marker), isTrue);
      await restart();
      await retryCompletionReminders();
      await pendingCompletionReminders;
      expect(prefs.getBool(marker), isNull);
      await retryCompletionReminders();
      expect(attempts, List.filled(3, now.millisecondsSinceEpoch));
      expect((await manager.localAllStats).totalTracksCompleted, 1);
    } finally {
      first.complete();
      reminderReschedulerOverride = null;
    }
  });

  test(
    'one stalled reminder cannot delay a different normal receipt',
    () async {
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final entered = Completer<void>();
      final release = Completer<void>();
      final health = <String>[];
      final refreshed = Completer<void>();
      healthSyncOverride = (event) async {
        health.add(event[TypeConstants.trackIdKey] as String);
      };
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            if (!entered.isCompleted) {
              entered.complete();
              await release.future;
            } else {
              refreshed.complete();
            }
          };
      try {
        final first = handleStats(payload(id: 'first'));
        await entered.future;
        expect(
          await handleStats(
            payload(id: 'next'),
          ).timeout(const Duration(seconds: 3)),
          isTrue,
        );
        await refreshed.future.timeout(const Duration(seconds: 3));
        expect(await first, isTrue);
        expect(health, contains('next'));
        expect((await manager.localAllStats).totalTracksCompleted, 2);
      } finally {
        release.complete();
        await pendingCompletionReminders;
        reminderReschedulerOverride = null;
      }
    },
  );

  test(
    'a new midnight play survives a lost reply beside receipt-less history',
    () async {
      final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
      final end = shown + 600000;
      final event = payload(end: end);
      await manager.addAudioCompleted(
        LocalAudioCompleted(id: 'new', timestamp: shown),
        600000,
      );
      await restart();
      store.onWrite = (key, value, persist) async {
        final saved = await persist();
        if (key == 'flutter.$statsKey') throw StateError('Lost reply');
        return saved;
      };
      expect(await handleStats(event), isFalse);
      store.onWrite = null;
      for (var launch = 0; launch < 2; launch++) {
        await restart();
        expect(await handleStats(event), isTrue);
        final stats = await manager.localAllStats;
        expect(stats.totalTracksCompleted, 2);
        expect(stats.totalTimeListened, 1200000);
        expect(stats.audioCompleted!.map((r) => r.timestamp), [shown, shown]);
        expect(stats.audioCompleted!.map((r) => r.creditTimeMs), [null, end]);
        expect(stats.completionReceipts, [
          jsonEncode(['completion', 'new', end]),
        ]);
      }
      await manager.removeAudioCompleted(
        (await manager.localAllStats).audioCompleted!.last,
      );
      await restart();
      expect(await handleStats(event), isTrue);
      final remaining = await manager.localAllStats;
      expect(remaining.totalTimeListened, 600000);
      expect(remaining.audioCompleted!.single.creditTimeMs, isNull);
    },
  );

  for (final legacy in [false, true]) {
    test(
      'queued midnight play preserves its origin (pre-upgrade: $legacy)',
      () async {
        final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
        final end = shown + 600000;
        final event = payload(end: end);
        await manager.addAudioCompleted(
          LocalAudioCompleted(id: 'new', timestamp: legacy ? end : shown),
          600000,
        );
        if (legacy) {
          await prefs.setStringList(completedTracksKey, [jsonEncode(event)]);
        } else {
          await storeTrackCompletion(prefs, event);
        }
        store.onWrite = (key, value, persist) async =>
            key == 'flutter.$completedTracksKey' ? false : persist();
        await restart();
        expect(await processPendingCompletedTracks(prefs), 0);
        store.onWrite = null;
        await restart();
        expect(await processPendingCompletedTracks(prefs), 1);
        await restart();
        expect(await processPendingCompletedTracks(prefs), 0);
        final stats = await manager.localAllStats;
        expect(stats.totalTracksCompleted, legacy ? 1 : 2);
        expect(stats.totalTimeListened, legacy ? 600000 : 1200000);
        expect(stats.audioCompleted!.map((r) => r.creditTimeMs), [
          if (!legacy) null,
          end,
        ]);
        expect(stats.completionReceipts, hasLength(1));
      },
    );
  }

  test(
    'legacy midnight ordering does not assign credit until a matching replay',
    () async {
      final midnight = DateTime(2026, 10, 15).millisecondsSinceEpoch;
      final first = midnight - 900000;
      final last = midnight + 511000;
      final legacy = LocalAllStats.empty().copyWith(
        totalTracksCompleted: 2,
        totalTimeListened: 1200000,
        audioCompleted: [
          LocalAudioCompleted(id: 'new', timestamp: first, durationMs: 600000),
          LocalAudioCompleted(
            id: 'new',
            timestamp: last - 600000,
            durationMs: 600000,
          ),
        ],
        completionReceipts: [
          for (final end in [first, last])
            jsonEncode(['completion', 'new', end]),
        ],
      );
      await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
      expect(
        await handleRepeatPlaythrough(
          payload(end: midnight - 30000),
          retainedUntilAcknowledged: true,
        ),
        isTrue,
      );
      await restart();
      final rows = (await manager.localAllStats).audioCompleted!;
      expect(rows.map((r) => r.durationMs), [1200000, 600000]);
      expect(rows.last.creditTimeMs, isNull);
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final anchors = <int>[];
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            anchors.add(endMs);
          };
      addTearDown(() => reminderReschedulerOverride = null);
      expect(await handleStats(payload(end: first)), isTrue);
      await pendingCompletionReminders;
      expect(anchors, isEmpty);
      expect(await handleStats(payload(end: last), legacyReplay: true), isTrue);
      await pendingCompletionReminders;
      await restart();
      final matched = (await manager.localAllStats).audioCompleted!.last;
      expect(matched.creditTimeMs, last);
      await manager.removeAudioCompleted(matched);
      expect(await handleStats(payload(end: last), legacyReplay: true), isTrue);
      await pendingCompletionReminders;
      expect(anchors, [last]);
    },
  );

  test(
    'a deleted faster play cannot claim an older receipt-less row',
    () async {
      final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
      final deleted = shown + 600000;
      final old = LocalAllStats.empty().copyWith(
        audioCompleted: [
          LocalAudioCompleted(id: 'new', timestamp: shown, durationMs: 600000),
        ],
        totalTracksCompleted: 1,
        totalTimeListened: 600000,
        completionReceipts: [
          jsonEncode(['completion', 'new', deleted]),
        ],
      );
      await prefs.setString(statsKey, jsonEncode(old.toJson()));
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final anchors = <int>[];
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            anchors.add(endMs);
          };
      addTearDown(() => reminderReschedulerOverride = null);
      expect(
        (await manager.localAllStats).audioCompleted!.single.creditTimeMs,
        isNull,
      );
      expect(
        await handleStats({
          ...payload(end: deleted),
          TypeConstants.realDurationIdKey: 300000,
        }),
        isTrue,
      );
      await pendingCompletionReminders;
      await restart();
      final row = (await manager.localAllStats).audioCompleted!.single;
      expect(row.timestamp, shown);
      expect(row.creditTimeMs, isNull);
      expect(anchors, isEmpty);
    },
  );

  for (final order in ['first', 'parallel', 'late', 'absent']) {
    test(
      'repeat waits for a later midnight repair (normal replay: $order)',
      () async {
        final midnight = DateTime(2026, 10, 15).millisecondsSinceEpoch;
        final first = midnight - 900000;
        final last = midnight + 511000;
        final legacy = LocalAllStats.empty().copyWith(
          totalTracksCompleted: 2,
          totalTimeListened: 1800000,
          audioCompleted: [
            LocalAudioCompleted(
              id: 'new',
              timestamp: first,
              durationMs: 600000,
            ),
            LocalAudioCompleted(
              id: 'new',
              timestamp: last - 600000,
              durationMs: 1200000,
            ),
          ],
          completionReceipts: [
            for (final end in [first, last])
              jsonEncode(['completion', 'new', end]),
            jsonEncode(['repeat', 'new', last + 600000]),
          ],
        );
        await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
        final stale = (await manager.localAllStats).audioCompleted!.last;
        expect(stale.creditTimeMs, isNull);
        Future<bool> normal() =>
            handleStats(payload(end: last), legacyReplay: true);
        Future<bool> repeat() => handleRepeatPlaythrough(
          payload(end: midnight - 30000),
          retainedUntilAcknowledged: true,
        );
        if (order == 'parallel') {
          expect(await Future.wait([normal(), repeat()]), [true, true]);
        } else {
          if (order == 'first') expect(await normal(), isTrue);
          expect(await repeat(), isTrue);
          if (order == 'late') expect(await normal(), isTrue);
        }
        if (order != 'absent') {
          expect(await deleteSession(session: stale), isFalse);
        }
        await restart();
        final rows = (await manager.localAllStats).audioCompleted!;
        expect(rows.map((e) => e.durationMs), [1200000, 1200000]);
        expect(rows.last.creditTimeMs, order == 'absent' ? null : last);
        expect(await deleteSession(session: rows.last), isTrue);
        expect((await manager.localAllStats).totalTimeListened, 1200000);
      },
    );
  }

  test(
    'deleting an older play keeps tomorrow’s reminder on cold replay',
    () async {
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final older = DateTime(2026, 10, 14, 9).millisecondsSinceEpoch;
      final later = DateTime(2026, 10, 14, 12).millisecondsSinceEpoch;
      final anchors = <int>[];
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            anchors.add(endMs);
          };
      addTearDown(() => reminderReschedulerOverride = null);
      expect(await handleStats(payload(end: older)), isTrue);
      expect(await handleStats(payload(end: later)), isTrue);
      await pendingCompletionReminders;
      final removed = (await manager.localAllStats).audioCompleted!.first;
      expect(await deleteSession(session: removed), isTrue);
      final afterDelete = [...anchors];
      expect(afterDelete.last, isNot(later));
      await restart();
      expect(await handleStats(payload(end: later)), isTrue);
      await pendingCompletionReminders;
      expect(anchors, afterDelete);
      final next = now.millisecondsSinceEpoch + 600000;
      manager.setCurrentDateForTesting(
        DateTime.fromMillisecondsSinceEpoch(next),
      );
      expect(await handleStats(payload(end: next)), isTrue);
      await pendingCompletionReminders;
      expect(anchors.last, next);
    },
  );

  for (final hour in [0, 12]) {
    test('a repeat before a receipt-less normal replay at $hour:05', () async {
      final end = DateTime(2026, 10, 15, hour, 5).millisecondsSinceEpoch;
      await manager.addAudioCompleted(
        LocalAudioCompleted(id: 'new', timestamp: end),
        600000,
      );
      expect((await manager.localAllStats).completionReceipts, isEmpty);
      expect(
        await handleRepeatPlaythrough(
          payload(end: end + 600000),
          retainedUntilAcknowledged: true,
        ),
        isTrue,
      );
      await restart();
      expect(await handleStats(payload(end: end), legacyReplay: true), isTrue);
      await restart();
      expect(await handleStats(payload(end: end), legacyReplay: true), isTrue);
      final stats = await manager.localAllStats;
      expect(stats.totalTracksCompleted, 1);
      expect(stats.audioCompleted!.single.durationMs, 1200000);
      expect(stats.totalTimeListened, 1200000);
      expect(stats.completionReceipts, hasLength(2));
    });
  }

  test(
    'a retained repeat follows its normal receipt after a clock rollback',
    () async {
      final first = now.millisecondsSinceEpoch;
      final repeat = first - 3000000;
      Future<bool> sendLoop() => handleRepeatPlaythrough(
        payload(end: repeat),
        firstCreditMs: first,
        retainedUntilAcknowledged: true,
      );
      expect(await handleStats(payload(end: first - 3600000)), isTrue);
      expect(await sendLoop(), isFalse);
      expect(await handleStats(payload(end: first)), isTrue);
      await restart();
      expect(await sendLoop(), isTrue);
      await restart();
      expect(await sendLoop(), isTrue);
      final stats = await manager.localAllStats;
      expect(stats.totalTimeListened, 1800000);
      expect(stats.audioCompleted!.map((row) => row.durationMs), [
        600000,
        1200000,
      ]);
      await manager.removeAudioCompleted(stats.audioCompleted!.last);
      expect((await manager.localAllStats).totalTimeListened, 600000);
    },
  );

  test(
    'a clock repair frees fresh reminders after a future deletion',
    () async {
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final anchors = <int>[];
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            anchors.add(endMs);
          };
      addTearDown(() => reminderReschedulerOverride = null);
      final future = DateTime(2027, 10, 15, 12);
      manager.setCurrentDateForTesting(future);
      expect(
        await handleStats(payload(end: future.millisecondsSinceEpoch)),
        isTrue,
      );
      await pendingCompletionReminders;
      await manager.removeAudioCompleted(
        (await manager.localAllStats).audioCompleted!.single,
      );
      await restart();
      anchors.clear();
      expect(await handleStats(payload()), isTrue);
      await pendingCompletionReminders;
      expect(anchors, [now.millisecondsSinceEpoch]);
    },
  );

  test(
    'a surviving future credit cannot move reminders a year ahead',
    () async {
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final anchors = <int>[];
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            anchors.add(endMs);
          };
      addTearDown(() => reminderReschedulerOverride = null);
      final future = DateTime(2027, 10, 15, 12).millisecondsSinceEpoch;
      expect(await handleStats(payload(end: future)), isTrue);
      await pendingCompletionReminders;
      expect(anchors, isEmpty);
      await restart();
      expect(await handleStats(payload()), isTrue);
      await pendingCompletionReminders;
      expect(anchors, [now.millisecondsSinceEpoch]);
      expect((await manager.localAllStats).totalTracksCompleted, 2);
    },
  );

  test('two queued completions cannot survive a reminder toggle', () async {
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
    final entered = Completer<void>();
    final release = Completer<void>();
    var calls = 0;
    reminderReschedulerOverride =
        ({required int endMs, required int durationMs}) async {
          if (++calls == 1) entered.complete();
          await release.future;
        };
    addTearDown(() => reminderReschedulerOverride = null);
    final writing = Completer<void>();
    final resume = Completer<void>();
    try {
      expect(await handleStats(payload(id: 'a')), isTrue);
      await entered.future;
      // Hold the second receipt before scheduling. It must still check
      // the revision even though refreshes no longer wait on each other.
      store.onWrite = (key, value, persist) async {
        if (key == 'flutter.$statsKey' && !writing.isCompleted) {
          writing.complete();
          await resume.future;
        }
        return persist();
      };
      final second = handleStats(payload(id: 'b'));
      await writing.future;
      final service = DailyRemindersService(
        prefs: prefs,
        reminders: _Schedule(),
        clock: () => now,
      );
      await service.disable();
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      resume.complete();
      expect(await second, isTrue);
    } finally {
      if (!resume.isCompleted) resume.complete();
      store.onWrite = null;
      release.complete();
    }
    await pendingCompletionReminders;
    expect(calls, 1);
    manager.setCurrentDateForTesting(now.add(const Duration(minutes: 5)));
    expect(
      await handleStats(
        payload(id: 'c', end: now.millisecondsSinceEpoch + 300000),
      ),
      isTrue,
    );
    await pendingCompletionReminders;
    expect(calls, 2);
  });

  test('a deleted replay cannot bring tomorrow’s 20:00 forward', () async {
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
    final yesterday = now.subtract(const Duration(days: 1));
    List<DateTime> dates = [];
    reminderReschedulerOverride =
        ({required int endMs, required int durationMs}) async {
          final series = ReminderSeries.afterSession(
            endMs: endMs,
            durationMs: durationMs,
            savedHour: 20,
            savedMinute: 0,
          );
          dates = [
            for (final day in [...List.generate(15, (i) => i + 1), 30])
              series.onDay(day),
          ];
        };
    addTearDown(() => reminderReschedulerOverride = null);
    expect(
      await handleStats(payload(end: yesterday.millisecondsSinceEpoch)),
      isTrue,
    );
    expect(await handleStats(payload()), isTrue);
    await pendingCompletionReminders;
    final session = (await manager.localAllStats).audioCompleted!.last;
    await manager.removeAudioCompleted(session);
    await reminderReschedulerOverride!(
      endMs: now.millisecondsSinceEpoch,
      durationMs: 0,
    );
    final active = [...dates];
    expect(active.first, DateTime(2026, 10, 16, 20));
    await restart();
    expect(await handleStats(payload()), isTrue);
    await pendingCompletionReminders;
    expect(dates, active);
    expect(
      await handleStats(payload(end: yesterday.millisecondsSinceEpoch)),
      isTrue,
    );
    await pendingCompletionReminders;
    expect(dates, active);
  });

  test(
    'a deleted midnight play cannot split a pending legacy session',
    () async {
      final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
      final end = shown + 1200000;
      final deleted = shown + 600000;
      await manager.addAudioCompleted(
        LocalAudioCompleted(id: 'new', timestamp: end),
        1200000,
      );
      await prefs.setStringList(completedTracksKey, [
        jsonEncode(payload(end: end, duration: 1200000)),
      ]);
      expect(await handleStats(payload(end: deleted)), isTrue);
      final rows = (await manager.localAllStats).audioCompleted!;
      expect(rows, hasLength(2));
      await manager.removeAudioCompleted(rows.last);

      // Interrupt acknowledgement after the legacy receipt reaches disk.
      await restart();
      store.onWrite = (key, value, persist) async =>
          key == 'flutter.$completedTracksKey' ? false : persist();
      expect(await processPendingCompletedTracks(prefs), 0);
      store.onWrite = null;
      await restart();
      expect(await processPendingCompletedTracks(prefs), 1);
      await restart();
      expect(await handleStats(payload(end: deleted)), isTrue);
      final stats = await manager.localAllStats;
      expect(stats.totalTracksCompleted, 1);
      expect(stats.totalTimeListened, 1200000);
      final kept = stats.audioCompleted!.single;
      expect(kept.timestamp, shown);
      expect(kept.creditTimeMs, end);
      expect(kept.initialElapsedMs, 1200000);
      expect(stats.completionReceipts, [
        for (final time in [deleted, end])
          jsonEncode(['completion', 'new', time]),
      ]);
    },
  );

  test('an earlier deletion cannot disown a later legacy loop', () async {
    final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
    final loop = shown + 600000;
    final end = shown + 1200000;
    final legacy = LocalAllStats.empty().copyWith(
      lastSessionDeletionMs: shown - 600000,
      totalTracksCompleted: 1,
      totalTimeListened: 1200000,
      audioCompleted: [
        LocalAudioCompleted(id: 'new', timestamp: shown, durationMs: 1200000),
      ],
      completionReceipts: [
        jsonEncode(['completion', 'new', loop]),
        jsonEncode(['repeat', 'new', end]),
      ],
    );
    await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
    expect(
      await handleStats(
        payload(end: end, duration: 1200000),
        legacyReplay: true,
      ),
      isTrue,
    );
    await restart();
    final stats = await manager.localAllStats;
    expect(stats.totalTracksCompleted, 2);
    expect(stats.totalTimeListened, 2400000);
    expect(stats.audioCompleted!.map((row) => row.creditTimeMs), [loop, end]);
  });

  for (final extraLoop in [false, true]) {
    test(
      'a play ending at a legacy loop start earns credit (repeat first: $extraLoop)',
      () async {
        final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
        final end = shown + 600000;
        final legacy = LocalAllStats.empty().copyWith(
          totalTracksCompleted: 1,
          totalTimeListened: 1200000,
          audioCompleted: [
            LocalAudioCompleted(
              id: 'new',
              timestamp: shown,
              durationMs: 1200000,
            ),
          ],
          completionReceipts: [
            jsonEncode(['completion', 'new', end]),
            jsonEncode(['repeat', 'new', end + 600000]),
          ],
        );
        await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
        if (extraLoop) {
          expect(
            await handleRepeatPlaythrough(
              payload(end: end + 1200000),
              retainedUntilAcknowledged: true,
            ),
            isTrue,
          );
        }
        expect(await handleStats(payload(end: shown)), isTrue);
        await restart();
        for (final time in [shown, end]) {
          expect(await handleStats(payload(end: time)), isTrue);
        }
        final stats = await manager.localAllStats;
        expect(stats.totalTracksCompleted, 2);
        expect(stats.totalTimeListened, extraLoop ? 2400000 : 1800000);
        expect(
          stats.audioCompleted!.map((r) => r.creditTimeMs ?? r.timestamp),
          [end, shown],
        );
        await manager.removeAudioCompleted(stats.audioCompleted!.last);
        expect(
          (await manager.localAllStats).totalTimeListened,
          extraLoop ? 1800000 : 1200000,
        );
      },
    );
  }

  test(
    'deleting a longer manual session leaves its shorter noon twin',
    () async {
      for (final duration in [300000, 900000]) {
        await manager.addAudioCompleted(
          LocalAudioCompleted(
            id: 'manual',
            timestamp: now.millisecondsSinceEpoch,
          ),
          duration,
        );
      }
      await manager.removeAudioCompleted(
        (await manager.localAllStats).audioCompleted!.last,
      );
      expect((await manager.localAllStats).totalTimeListened, 300000);
    },
  );

  for (final distinct in [false, true]) {
    test(
      'midnight ambiguity at the displayed end (new play: $distinct)',
      () async {
        final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
        final length = distinct ? 1200000 : 600000;
        final legacy = LocalAllStats.empty().copyWith(
          totalTracksCompleted: 1,
          totalTimeListened: length,
          audioCompleted: [
            LocalAudioCompleted(
              id: 'new',
              timestamp: shown,
              durationMs: length,
            ),
          ],
          completionReceipts: [
            jsonEncode(['completion', 'new', shown + 600000]),
            jsonEncode(['completion', 'new', shown + (distinct ? length : 0)]),
            if (distinct) jsonEncode(['repeat', 'new', shown + length]),
          ],
        );
        for (final reverse in [false, true]) {
          await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
          await restart();
          for (final offset in reverse ? [600000, 0, 0] : [0, 600000, 0]) {
            final duration = !distinct && offset == 0 ? 420000 : 600000;
            expect(
              await handleStats(
                payload(end: shown + offset, duration: duration),
                legacyReplay: offset != 0,
              ),
              isTrue,
            );
            await restart();
          }
          final stats = await manager.localAllStats;
          expect(stats.audioCompleted!.first.creditTimeMs, isNull);
          expect(stats.audioCompleted!.first.initialElapsedMs, isNull);
          expect(stats.totalTracksCompleted, distinct ? 2 : 1);
          expect(stats.totalTimeListened, distinct ? 1800000 : 600000);
          if (distinct) {
            final added = stats.audioCompleted!.last;
            expect(added.creditTimeMs, shown);
            await manager.removeAudioCompleted(added);
            await restart();
            expect(await handleStats(payload(end: shown)), isTrue);
            final remaining = await manager.localAllStats;
            expect(remaining.totalTimeListened, length);
            expect(remaining.audioCompleted!.single.initialElapsedMs, isNull);
          }
        }
      },
    );
  }

  for (final aggregate in [false, true]) {
    for (final reverse in [false, true]) {
      test(
        'ambiguous midnight replay leaves history alone (loop: $aggregate, reversed: $reverse)',
        () async {
          final shown = DateTime(2026, 10, 14, 23, 55).millisecondsSinceEpoch;
          final first = aggregate ? 600000 : 540000;
          final second = aggregate ? 1200000 : 600000;
          final legacy = LocalAllStats.empty().copyWith(
            totalTracksCompleted: 1,
            totalTimeListened: second,
            audioCompleted: [
              LocalAudioCompleted(
                id: 'new',
                timestamp: shown,
                durationMs: second,
              ),
            ],
            completionReceipts: [
              jsonEncode(['completion', 'new', shown + first]),
              if (aggregate)
                jsonEncode(['repeat', 'new', shown + first + 200000]),
              jsonEncode(['completion', 'new', shown + second]),
            ],
          );
          await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
          expect(
            (await manager.localAllStats).audioCompleted!.single.creditTimeMs,
            isNull,
          );
          for (final elapsed in reverse ? [second, first] : [first, second]) {
            expect(
              await handleStats(
                payload(end: shown + elapsed, duration: elapsed),
                legacyReplay: true,
              ),
              isTrue,
            );
            await restart();
            final stats = await manager.localAllStats;
            final row = stats.audioCompleted!.single;
            expect(row.creditTimeMs, isNull);
            expect(row.initialElapsedMs, isNull);
            expect(row.timestamp, shown);
            expect(row.durationMs, second);
            expect(stats.totalTimeListened, second);
            expect(stats.totalTracksCompleted, 1);
            expect(stats.completionReceipts, legacy.completionReceipts);
          }
        },
      );
    }
  }

  test('legacy repeat minutes do not move the replay reminder', () async {
    final end = DateTime(2026, 10, 15, 0, 5).millisecondsSinceEpoch;
    final legacy = LocalAllStats.empty().copyWith(
      totalTracksCompleted: 1,
      totalTimeListened: 1200000,
      audioCompleted: [
        LocalAudioCompleted(
          id: 'new',
          timestamp: end - 600000,
          durationMs: 1200000,
        ),
      ],
      completionReceipts: [
        jsonEncode(['completion', 'new', end]),
        jsonEncode(['repeat', 'new', end + 600000]),
      ],
    );
    await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
    final anchors = <(int, int)>[];
    reminderReschedulerOverride =
        ({required int endMs, required int durationMs}) async {
          anchors.add((endMs, durationMs));
        };
    addTearDown(() => reminderReschedulerOverride = null);
    expect(await handleStats(payload(end: end), legacyReplay: true), isTrue);
    await pendingCompletionReminders;
    await restart();
    final stats = await manager.localAllStats;
    expect(anchors, [(end, 600000)]);
    expect(stats.audioCompleted!.single.creditTimeMs, end);
    expect(stats.audioCompleted!.single.durationMs, 1200000);
    expect(stats.totalTimeListened, 1200000);
    expect(stats.completionReceipts, legacy.completionReceipts);
  });

  for (final hour in [0, 12]) {
    test(
      'original replay corrects the anchor after a second loop at $hour:05',
      () async {
        final end = DateTime(2026, 10, 15, hour, 5).millisecondsSinceEpoch;
        final legacy = LocalAllStats.empty().copyWith(
          totalTracksCompleted: 1,
          totalTimeListened: 1200000,
          audioCompleted: [
            LocalAudioCompleted(
              id: 'new',
              timestamp: hour == 0 ? end - 600000 : end,
              durationMs: 1200000,
            ),
          ],
          completionReceipts: [
            jsonEncode(['completion', 'new', end]),
            jsonEncode(['repeat', 'new', end + 600000]),
          ],
        );
        await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
        expect(
          await handleRepeatPlaythrough(
            payload(end: end + 1200000),
            retainedUntilAcknowledged: true,
          ),
          isTrue,
        );
        await restart();
        expect(
          await handleStats(payload(end: end), legacyReplay: true),
          isTrue,
        );
        await restart();
        final stats = await manager.localAllStats;
        final row = stats.audioCompleted!.single;
        expect(row.creditTimeMs ?? row.timestamp, end);
        expect(row.initialElapsedMs, 600000);
        expect(row.durationMs, 1800000);
        expect(stats.totalTimeListened, 1800000);
        expect(stats.completionReceipts, hasLength(3));
      },
    );
  }

  test(
    'an older receipt cannot use a loop total to move reminders to today',
    () async {
      final end = DateTime(2026, 10, 15, 0, 6).millisecondsSinceEpoch;
      final legacy = LocalAllStats.empty().copyWith(
        totalTracksCompleted: 1,
        totalTimeListened: 720000,
        audioCompleted: [
          LocalAudioCompleted(id: 'new', timestamp: end, durationMs: 720000),
        ],
        completionReceipts: [
          jsonEncode(['completion', 'new', end]),
          for (final loop in [1, 2])
            jsonEncode(['repeat', 'new', end + loop * 240000]),
        ],
      );
      await prefs.setString(statsKey, jsonEncode(legacy.toJson()));
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final anchors = <(int, int)>[];
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            anchors.add((endMs, durationMs));
          };
      addTearDown(() => reminderReschedulerOverride = null);
      expect(
        await handleStats(payload(end: end - 300000, duration: 60000)),
        isTrue,
      );
      await pendingCompletionReminders;
      expect(anchors, isEmpty);
      await restart();
      expect(await handleStats(payload(end: end, duration: 240000)), isTrue);
      await pendingCompletionReminders;
      expect(anchors, [(end, 240000)]);
      expect((await manager.localAllStats).totalTimeListened, 780000);
    },
  );

  test('older receipt and cold duplicate cannot rewind reminders', () async {
    await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
    final anchors = <(int, int)>[];
    reminderReschedulerOverride =
        ({required int endMs, required int durationMs}) async {
          anchors.add((endMs, durationMs));
        };
    addTearDown(() => reminderReschedulerOverride = null);
    final old = payload(
      end: now.subtract(const Duration(days: 1)).millisecondsSinceEpoch,
    );
    expect(await handleStats(payload(id: 'latest')), isTrue);
    expect(await handleRepeatPlaythrough(payload(id: 'latest')), isTrue);
    expect(await handleStats(old), isTrue);
    await pendingCompletionReminders;
    await restart();
    expect(await handleStats(old), isTrue);
    await pendingCompletionReminders;
    expect(anchors, List.filled(3, (now.millisecondsSinceEpoch, 600000)));
  });

  test(
    'legacy history gains a receipt without duplicating its normalized session',
    () async {
      final end = DateTime(2026, 10, 15, 0, 3).millisecondsSinceEpoch;
      final legacy =
          LocalAllStats.empty()
              .copyWith(
                totalTracksCompleted: 12,
                totalTimeListened: 9000000,
                tracksChecked: ['old', 'new'],
                audioCompleted: [
                  LocalAudioCompleted(id: 'new', timestamp: end - 600000),
                ],
              )
              .toJson()
            ..remove('completionReceipts');
      await prefs.setString(statsKey, jsonEncode(legacy));
      await prefs.setBool(SharedPreferenceConstants.dailyReminderEnabled, true);
      final anchors = <(int, int)>[];
      reminderReschedulerOverride =
          ({required int endMs, required int durationMs}) async {
            anchors.add((endMs, durationMs));
          };
      addTearDown(() => reminderReschedulerOverride = null);
      expect(await handleStats(payload(end: end), legacyReplay: true), isTrue);
      await pendingCompletionReminders;
      await restart();
      expect(await handleStats(payload(end: end), legacyReplay: true), isTrue);
      await pendingCompletionReminders;
      expect(anchors, [(end, 600000), (end, 600000)]);
      final stats = await manager.localAllStats;
      expect(stats.audioCompleted!.single.durationMs, isNull);
      expect(stats.audioCompleted!.single.realMs, isNull);
      expect(stats.totalTracksCompleted, 12);
      expect(stats.totalTimeListened, 9000000);
      expect(stats.completionReceipts, hasLength(1));
      expect(stats.tracksChecked, ['old', 'new']);
    },
  );

  test(
    'deleting the final session retains its receipt against native replay',
    () async {
      final event = payload();
      await handleStats(event);
      final session = (await manager.localAllStats).audioCompleted!.single;
      await manager.removeAudioCompleted(session);
      await restart();
      expect(await handleStats(event), isTrue);
      final stats = await manager.localAllStats;
      expect(stats.audioCompleted, isEmpty);
      expect(stats.totalTracksCompleted, 0);
      expect(stats.completionReceipts, hasLength(1));
    },
  );

  for (final repeat in [false, true]) {
    test(
      '${repeat ? 'repeat' : 'normal'} callbacks join a failed write and retry without inflation',
      () async {
        final original = LocalAllStats.empty().copyWith(
          totalTracksCompleted: 7,
          totalTimeListened: 7000000,
          tracksChecked: ['old'],
        );
        final encoded = jsonEncode(original.toJson());
        await prefs.setString(statsKey, encoded);
        final started = Completer<void>();
        final release = Completer<void>();
        store.onWrite = (key, value, persist) async {
          if (key == 'flutter.$statsKey') {
            started.complete();
            await release.future;
            return false;
          }
          return persist();
        };
        final event = payload();
        final record = repeat ? handleRepeatPlaythrough : handleStats;
        final first = record(event);
        await started.future;
        final duplicate = record(event);
        expect(identical(first, duplicate), isTrue);
        release.complete();
        expect(await Future.wait([first, duplicate]), [false, false]);
        expect(prefs.getString(statsKey), encoded);
        expect(manager.currentStats!.tracksChecked, ['old']);
        expect(manager.currentStats!.completionReceipts, isEmpty);
        expect(manager.currentStats!.totalTimeListened, 7000000);
        expect((await store.getAll())['flutter.$statsKey'], encoded);

        store.onWrite = null;
        expect(await record(event), isTrue);
        await restart();
        expect(await record(event), isTrue);
        final stats = await manager.localAllStats;
        expect(stats.totalTracksCompleted, repeat ? 7 : 8);
        expect(stats.totalTimeListened, 7600000);
        expect(stats.completionReceipts, hasLength(1));
      },
    );
  }

  test(
    'commit followed by platform error reloads its receipt before retry',
    () async {
      var firstWrite = true;
      store.onWrite = (key, value, persist) async {
        final result = await persist();
        if (key == 'flutter.$statsKey' && firstWrite) {
          firstWrite = false;
          throw StateError('Reply lost after commit');
        }
        return result;
      };
      expect(await handleStats(payload()), isFalse);
      expect(await handleStats(payload()), isTrue);
      await restart();
      final stats = await manager.localAllStats;
      expect(stats.totalTracksCompleted, 1);
      expect(stats.totalTimeListened, 600000);
      expect(stats.completionReceipts, hasLength(1));
    },
  );

  test(
    'a failed write and reload block unsafe cached retries until disk recovers',
    () async {
      final original = jsonEncode(LocalAllStats.empty().toJson());
      await prefs.setString(statsKey, original);
      var attemptedWrites = 0;
      store.onWrite = (key, value, persist) async {
        if (key != 'flutter.$statsKey') return persist();
        attemptedWrites++;
        store.failReads = true;
        return false;
      };
      expect(await handleStats(payload()), isFalse);
      expect(await handleStats(payload()), isFalse);
      expect(attemptedWrites, 1);
      expect(manager.currentStats, isNull);
      store.failReads = false;
      store.onWrite = null;
      expect(await handleStats(payload()), isTrue);
      await restart();
      expect((await manager.localAllStats).totalTracksCompleted, 1);
    },
  );

  test(
    'checked edits and refresh wait behind an in-flight completion save',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      var blocked = false;
      store.onWrite = (key, value, persist) async {
        if (key == 'flutter.$statsKey' && !blocked) {
          blocked = true;
          started.complete();
          await release.future;
        }
        return persist();
      };
      final completion = handleStats(payload());
      await started.future;
      final edit = manager.addTrackChecked('other');
      final refresh = manager.sync();
      release.complete();
      await Future.wait<dynamic>([completion, edit, refresh]);
      await restart();
      final stats = await manager.localAllStats;
      expect(stats.totalTracksCompleted, 1);
      expect(stats.totalTimeListened, 600000);
      expect(stats.tracksChecked, containsAll(['new', 'other']));
      expect(stats.completionReceipts, hasLength(1));
    },
  );

  test('repeat listening time is durable before waiting for Health', () async {
    final enteredHealth = Completer<void>();
    final releaseHealth = Completer<void>();
    healthSyncOverride = (_) async {
      enteredHealth.complete();
      await releaseHealth.future;
    };
    final pending = handleRepeatPlaythrough(payload());
    await enteredHealth.future;
    final stored = LocalAllStats.fromJson(
      jsonDecode(prefs.getString(statsKey)!),
    );
    expect(stored.totalTimeListened, 600000);
    expect(stored.completionReceipts, hasLength(1));
    final duplicate = handleRepeatPlaythrough(payload());
    expect(identical(pending, duplicate), isTrue);
    releaseHealth.complete();
    expect(await Future.wait([pending, duplicate]), [true, true]);
  });

  test('failed checked-track edits do not mutate the committed list', () async {
    await manager.addTrackChecked('old');
    store.onWrite = (key, value, persist) async {
      if (key == 'flutter.$statsKey') return false;
      return persist();
    };
    await expectLater(
      manager.setTracksChecked(['new'], checked: true),
      throwsStateError,
    );
    expect((await manager.localAllStats).tracksChecked, ['old']);
    await expectLater(manager.removeTrackChecked('old'), throwsStateError);
    expect((await manager.localAllStats).tracksChecked, ['old']);
    store.onWrite = null;
    await manager.addTrackChecked('good');
    await restart();
    expect((await manager.localAllStats).tracksChecked, ['old', 'good']);
  });

  test('explicit clear can discard unreadable history', () async {
    await prefs.setString(statsKey, '{bad');
    await manager.clearAllStats();
    await restart();
    expect((await manager.localAllStats).totalTracksCompleted, 0);
  });
}

class _Schedule extends Fake implements ReminderProvider {
  @override
  Future<void> cancelDailyNotification() async {}
  @override
  Future<void> cancelReminder(int id) async {}
}

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants/types/type_constants.dart';
import '../constants/strings/shared_preference_constants.dart';
import '../providers/notification/reminder_provider.dart';
import '../services/reminders/daily_reminders_service.dart';
import '../providers/stats_provider.dart';
import '../providers/settings/settings_providers.dart';
import '../routes/routes.dart';
import '../l10n/app_localizations.dart';
import 'completed_tracks_storage.dart';
import 'health_kit_manager.dart';
import 'stats_manager.dart';
import '../models/local_audio_completed.dart';
import '../models/timer/timer_session.dart';
import 'audio_completion_tracker.dart';
import 'logger.dart';
import 'pending_end_screen.dart';
import '../services/home_widget_service.dart';
import '../services/stats/session_label.dart';
import '../services/stats/history_import.dart';

export 'consistency_score_history.dart';

// Export the key for backward compatibility if needed
const String completedTracksKey = CompletedTracksStorage.completedTracksKey;

/// Local hour-of-day at which manual sessions are anchored. Noon keeps the
/// entry unambiguously inside its calendar day regardless of the user's
/// day-boundary offset. Public so the calendar's streak preview matches.
const int manualSessionAnchorHour = 12;

// Static flag to prevent concurrent processing
bool _isProcessingPendingTracks = false;

/// Refreshes the stats provider from local storage so the UI picks up the
/// just-completed session. The up-next surface rebuilds reactively from
/// statsProvider via packProvider, so no explicit upNext invalidation is
/// needed here.
Future<void> _refreshStatsAndUpNext() async {
  final context = navigatorKey.currentContext;
  if (context == null) {
    AppLogger.w(
      'STATS',
      'No navigator context available, skipping provider refresh',
    );
    return;
  }

  try {
    final container = ProviderScope.containerOf(context);
    try {
      await container.read(statsProvider.notifier).refreshFromLocal();
      AppLogger.d('STATS', 'Stats provider refreshed from local');
    } catch (refreshError) {
      AppLogger.e('STATS', 'Failed to refresh stats provider', refreshError);
    }
  } catch (_) {
    AppLogger.w(
      'STATS',
      'No ProviderScope available, skipping provider refresh',
    );
  }
}

/// Test seam: when set, [_rescheduleReminders] delegates to this function
/// instead of constructing a real [DailyRemindersScheduler] +
/// [ReminderProvider]. Lets unit tests assert that the reschedule path is
/// taken (and with which anchor) without touching platform notification
/// channels.
@visibleForTesting
Future<void> Function({required int endMs, required int durationMs})?
reminderReschedulerOverride;

// Exercise calendar recovery itself without opening a native plugin.
@visibleForTesting
ReminderProvider? completionReminderProviderOverride;

/// Reschedules the Daily reminder series so its anchor and the streak /
/// consistency values baked into each day's copy reflect the latest session
/// state. Safe to call from any stats-mutating path (real completions, manual
/// adds, deletes); no-ops when Daily reminders are disabled.
Future<void> _rescheduleReminders({
  required int endMs,
  required int durationMs,
  int? revision,
  bool manualEdit = false,
  bool recovering = false,
  void Function()? onIncomplete,
}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    if (revision != null && revision != DailyRemindersService.revision) return;
    final hasSaved =
        prefs.getInt(SharedPreferenceConstants.savedHours) != null &&
        prefs.getInt(SharedPreferenceConstants.savedMinutes) != null;
    final enabled =
        prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) ??
        hasSaved;

    if (!enabled) {
      AppLogger.d('STATS', 'Daily reminders disabled; skipping scheduling');
      return;
    }

    final override = reminderReschedulerOverride;
    if (override != null) {
      await override(endMs: endMs, durationMs: durationMs);
      AppLogger.d('STATS', 'Daily reminder series scheduled (override)');
      return;
    }

    final scheduler = DailyRemindersScheduler(
      prefs: prefs,
      reminders: completionReminderProviderOverride ?? ReminderProvider(),
      onIncomplete: onIncomplete,
      onChoiceRepaired: _refreshRecoveredChoice,
    );
    final context = navigatorKey.currentContext;
    await scheduler.rescheduleAfterSession(
      manualEdit: manualEdit,
      recovering: recovering,
      endMs: endMs,
      durationMs: durationMs,
      l10n: context != null && context.mounted
          ? AppLocalizations.of(context)
          : null,
    );
    AppLogger.d('STATS', 'Daily reminder series scheduled');

    if (context != null && context.mounted) {
      try {
        final container = ProviderScope.containerOf(context);
        container.read(reminderTimeProvider.notifier).refreshFromPrefs();
      } catch (e) {
        AppLogger.w('STATS', 'Failed to refresh reminder time provider: $e');
      }
    }
  } catch (reminderError) {
    onIncomplete?.call();
    AppLogger.e('STATS', 'Failed to schedule Daily reminder', reminderError);
  }
}

// Join duplicate callbacks until all side effects have settled.
final Map<String, Future<bool>> _inFlightCompletions = {};

String _completionId(String kind, Map<String, dynamic> payload) => jsonEncode([
  kind,
  payload[TypeConstants.trackIdKey],
  payload[TypeConstants.timestampIdKey],
]);

// Compare raw event times. History may move a session crossing midnight
// to its starting date. Older installations can also contain opaque IDs.
({String track, int end})? _normalReceipt(String id) {
  try {
    if (jsonDecode(id) case ['completion', final String track, final int end]) {
      return (track: track, end: end);
    }
  } on FormatException {
    return null;
  }
  return null;
}

// A retained repeat depends on its first stats write, not on reminder or
// Health callbacks. Keep a failed result until native replay retries that
// exact normal receipt. After restart Android resends normal receipts first.
final _sessionWrites = <String, ({Future<bool> done, int started})>{};

// Native replay dispatches ordinary sessions before their repeats, but
// platform messages do not wait for a slow course lookup or stats write.
Future<bool> _sessionReady(
  Map<String, dynamic> repeat,
  StatsManager manager,
  int? firstCreditMs,
) async {
  // New repeats carry the exact first play through a clock correction.
  // Only pre-upgrade receipts need the event-order fallback below.
  if (firstCreditMs != null) {
    final key = jsonEncode([
      'completion',
      repeat[TypeConstants.trackIdKey],
      firstCreditMs,
    ]);
    final normal = _sessionWrites[key];
    if (normal != null) return normal.done;
    return (await manager.localAllStats).completionReceipts.contains(key);
  }
  Future<bool>? pending;
  final overlapping = <({Future<bool> done, int started})>[];
  int? latest;
  final end = repeat[TypeConstants.timestampIdKey] as int;
  for (final entry in _sessionWrites.entries) {
    final session = _normalReceipt(entry.key);
    if (session == null || session.track != repeat[TypeConstants.trackIdKey]) {
      continue;
    }
    // A later midnight play can appear earlier than this repeat until
    // replay restores its raw time. A prior loop may have lengthened the
    // row, so the original timestamp cannot be inferred from its length.
    if (session.end > end) {
      if (entry.value.started <= end) overlapping.add(entry.value);
    } else if (latest == null || session.end > latest) {
      latest = session.end;
      pending = entry.value.done;
    }
  }
  if (overlapping.isNotEmpty) {
    final stats = await manager.localAllStats;
    for (final repair in overlapping) {
      // Only a backdated legacy row could take this earlier repeat.
      final needsRepair =
          stats.audioCompleted?.any(
            (row) =>
                row.id == repeat[TypeConstants.trackIdKey] &&
                row.timestamp == repair.started &&
                row.creditTimeMs == null &&
                !stats.completionReceipts.contains(
                  jsonEncode(['completion', row.id, row.timestamp]),
                ),
          ) ??
          false;
      if (needsRepair && !await repair.done) return false;
    }
  }
  if (pending == null) return true;
  // An older failed write must not block a later successful play.
  final stats = await manager.localAllStats;
  for (final id in stats.completionReceipts.reversed) {
    final saved = _normalReceipt(id);
    if (saved != null &&
        saved.track == repeat[TypeConstants.trackIdKey] &&
        saved.end <= end &&
        saved.end > latest!) {
      return true;
    }
  }
  return pending;
}

// Observe the newest refresh for tests. A platform reply can be lost, so
// neither new refreshes nor stats acknowledgements may wait on older work.
// The per-ID writer reasserts the latest series if an old call returns.
Future<void>? _reminderTail;

@visibleForTesting
Future<void> get pendingCompletionReminders =>
    _reminderTail ?? Future<void>.value();

// A normal receipt may be acknowledged while the OS is still scheduling.
// Persist one bit first. On launch derive the work from surviving history,
// so the marker carries no listening details and cannot revive a deletion.
int _refreshAttempt = 0;

// A platform preference reply can be lost. Calendar repair must never
// hold up credit for listening already recorded in the iOS queue.
Future<int> recoverPreviousSession({required bool isIOS}) async {
  unawaited(retryCompletionReminders());
  if (isIOS) return processPendingCompletedTracks();
  return 0;
}

void _refreshRecoveredChoice() {
  final context = navigatorKey.currentContext;
  if (context == null || !context.mounted) return;
  final container = ProviderScope.containerOf(context, listen: false);
  container.invalidate(reminderEnabledProvider);
  container.invalidate(reminderTimeProvider);
}

Future<void> retryCompletionReminders() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    // Finish a half-written calendar first, even if Settings chose it and
    // there is no session. A newer session can still supersede it below.
    const pending = SharedPreferenceConstants.reminderSeriesPending;
    if (prefs.getString(pending) != null ||
        prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) ==
            false) {
      final context = navigatorKey.currentContext;
      await DailyRemindersScheduler(
        prefs: prefs,
        reminders: completionReminderProviderOverride ?? ReminderProvider(),
        onChoiceRepaired: _refreshRecoveredChoice,
      ).retryPendingSeries(
        l10n: context != null && context.mounted
            ? AppLocalizations.of(context)
            : null,
      );
      if (prefs.getString(pending) != null) return;
    }
    if (prefs.getBool(SharedPreferenceConstants.reminderRefreshPending) ==
        true) {
      await _scheduleLatestCompletion(
        StatsManager(),
        null,
        DailyRemindersService.revision,
      );
    }
  } catch (e) {
    AppLogger.w('STATS', 'Could not retry reminder refresh: $e');
  }
}

Future<void> _scheduleLatestCompletion(
  StatsManager manager,
  String? trigger,
  int revision,
) async {
  final prefs = await SharedPreferences.getInstance();
  if (revision != DailyRemindersService.revision) return;
  const marker = SharedPreferenceConstants.reminderRefreshPending;
  final enabled =
      prefs.getBool(SharedPreferenceConstants.dailyReminderEnabled) ??
      (prefs.getInt(SharedPreferenceConstants.savedHours) != null &&
          prefs.getInt(SharedPreferenceConstants.savedMinutes) != null);
  if (!enabled) return;
  final attempt = ++_refreshAttempt;
  // An unanswered reminder write must not hold the entire credit queue.
  // Keep this receipt for retry just as we do for a rejected write.
  if (trigger != null &&
      !await prefs.setBool(marker, true).timeout(const Duration(seconds: 2))) {
    throw StateError('Could not retain the reminder refresh');
  }
  final turn = manager.localAllStats
      .then((stats) async {
        if (revision != DailyRemindersService.revision) return;
        final receipts = stats.completionReceipts.toSet();
        // Receipt tombstones prevent replay after deletion. Only a surviving
        // session can anchor the streak and score shown in the reminder.
        // Ignore credits ahead of a corrected clock without deleting them.
        final now = manager.currentDate.millisecondsSinceEpoch;
        var survives = trigger == null;
        int? latest;
        int? duration;
        for (final row in stats.audioCompleted ?? <LocalAudioCompleted>[]) {
          final end = row.creditTimeMs ?? row.timestamp;
          if (end > now) continue;
          final elapsed = row.initialElapsedMs ?? row.realOrDurationMs;
          final key = jsonEncode(['completion', row.id, end]);
          if (key == trigger) survives = true;
          if ((latest == null || end > latest) && receipts.contains(key)) {
            latest = end;
            // An unshifted normal receipt started on its own day. A
            // legacy aggregate crossing midnight includes later loops.
            // Keep the active series until a reliable anchor is available.
            duration = elapsed;
            if (elapsed != null &&
                row.creditTimeMs == null &&
                AudioCompletionTracker.checkTrackCrossedMidnight(
                  endTimestamp: end,
                  duration: elapsed,
                )) {
              duration = null;
            }
          }
        }
        // Deletion deliberately schedules from now. A duplicate of the
        // deleted receipt cannot replace that series with yesterday's.
        if (!survives || latest == null || duration == null) return;
        final deleted = stats.lastSessionDeletionMs ?? 0;
        if (latest < deleted && deleted <= now) return;
        // A surviving older replay can arrive in the same batch as that
        // tombstone. Do not use it to move the anchor backwards either.
        for (final receipt in receipts) {
          final normal = _normalReceipt(receipt);
          if (normal != null && normal.end > latest && normal.end <= now) {
            return;
          }
        }
        var complete = true;
        await _rescheduleReminders(
          endMs: latest,
          durationMs: duration,
          revision: revision,
          recovering: trigger == null,
          onIncomplete: () => complete = false,
        );
        if (complete && attempt == _refreshAttempt) await prefs.remove(marker);
      })
      .catchError((Object error) {
        AppLogger.e('STATS', 'Could not check reminder anchor', error);
      });
  _reminderTail = turn;
  unawaited(
    turn.then((_) {
      if (identical(_reminderTail, turn)) _reminderTail = null;
    }),
  );
}

Future<bool> _joinCompletion(String id, Future<bool> Function() operation) {
  final pending = _inFlightCompletions[id];
  if (pending != null) return pending;
  final future = Future<bool>.sync(operation).whenComplete(() {
    _inFlightCompletions.remove(id);
  });
  _inFlightCompletions[id] = future;
  return future;
}

Future<bool> handleStats(
  Map<String, dynamic> payload, {
  StatsManager? statsManager,
  bool legacyReplay = false,
}) {
  final id = _completionId('completion', payload);
  return _joinCompletion(
    id,
    () => _handleStats(payload, id, statsManager, legacyReplay),
  );
}

Future<bool> _handleStats(
  Map<String, dynamic> payload,
  String completionId,
  StatsManager? statsManager,
  bool legacyReplay,
) async {
  final revision = DailyRemindersService.revision;
  final write = Completer<bool>();
  try {
    final end = payload[TypeConstants.timestampIdKey] as int;
    final length = payload[TypeConstants.durationIdKey] as int;
    final actual = _elapsedOf(payload);
    // Match StatsManager's normalized history key. Only a timer has a
    // minimum duration. A fast recording can take less than its length.
    final elapsed =
        actual < length && isTimerSessionId(payload[TypeConstants.trackIdKey])
        ? length
        : actual;
    final shifted = AudioCompletionTracker.checkTrackCrossedMidnight(
      endTimestamp: end,
      duration: elapsed,
    );
    _sessionWrites[completionId] = (
      done: write.future,
      started: shifted ? end - elapsed : end,
    );
    statsManager ??= StatsManager();
    await statsManager.initialize();

    var newAudioCompleted = LocalAudioCompleted(
      id: payload[TypeConstants.trackIdKey],
      timestamp: payload[TypeConstants.timestampIdKey],
    );

    var duration = payload[TypeConstants.durationIdKey];

    final label = await labelSessionCompletion(newAudioCompleted.id);
    await statsManager.addAudioCompleted(
      newAudioCompleted,
      duration,
      realDuration: _realDurationOf(payload),
      completionId: completionId,
      legacyReplay: legacyReplay,
      kind: label.kind,
      courseId: label.courseId,
      courseTitle: label.courseTitle,
    );
    write.complete(true);
    _sessionWrites.remove(completionId);
    AppLogger.d(
      'STATS',
      'Stats updated successfully for track ${newAudioCompleted.id}',
    );

    // Refresh stats from local; upNextProvider rebuilds reactively.
    await _refreshStatsAndUpNext();

    // After the refresh, so an end screen rebuilt from this completion (the
    // app was killed before it could show) animates to the new stats.
    try {
      await PendingEndScreen.markCompleted(
        await SharedPreferences.getInstance(),
        fileId: payload[TypeConstants.fileIdKey] as String?,
        timestampMs: payload[TypeConstants.timestampIdKey] as int,
      );
    } catch (e) {
      AppLogger.w('STATS', 'Could not mark pending end screen: $e');
    }

    // Update home widget with latest stats (fire-and-forget to avoid blocking)
    try {
      final updatedStats = await statsManager.localAllStats;
      HomeWidgetService.updateWidgetFromStats(updatedStats).catchError((e) {
        AppLogger.e('STATS', 'Failed to update home widget', e);
      });
      AppLogger.d('STATS', 'Home widget update initiated');
    } catch (widgetError) {
      // Don't fail the whole operation if widget update fails
      AppLogger.e(
        'STATS',
        'Failed to get stats for widget update',
        widgetError,
      );
    }

    await _scheduleLatestCompletion(statsManager, completionId, revision);

    // Optional Health writes follow local recording and never request permission.
    await _syncHealthKit(payload).catchError((e) {
      AppLogger.e('STATS', 'HealthKit sync error', e);
    });

    return true;
  } catch (e) {
    if (!write.isCompleted) write.complete(false);
    AppLogger.e('STATS', 'Failed to update stats', e);
    return false;
  }
}

/// Records a repeated play-through (repeat once / forever) of a track whose
/// first play-through was already recorded by [handleStats]. Adds its minutes
/// to total time listened and writes it to Health, but does not count as a new
/// session. Takes the same payload shape as [handleStats].
Future<bool> handleRepeatPlaythrough(
  Map<String, dynamic> payload, {
  StatsManager? statsManager,
  bool retainedUntilAcknowledged = false,
  int? firstCreditMs,
}) {
  final id = _completionId('repeat', payload);
  return _joinCompletion(id, () async {
    // Android keeps unacknowledged repeats. iOS queues a failed repeat
    // with its exact parent. Only legacy events may lack both protections.
    if (retainedUntilAcknowledged || firstCreditMs != null) {
      try {
        if (!await _sessionReady(
          payload,
          statsManager ?? StatsManager(),
          firstCreditMs,
        )) {
          return false;
        }
      } catch (e) {
        AppLogger.e('STATS', 'Could not check first play', e);
        return false;
      }
    }
    return _handleRepeatPlaythrough(payload, id, statsManager, firstCreditMs);
  });
}

Future<bool> _handleRepeatPlaythrough(
  Map<String, dynamic> payload,
  String completionId,
  StatsManager? statsManager,
  int? firstCreditMs,
) async {
  try {
    statsManager ??= StatsManager();
    await statsManager.initialize();
    await statsManager.addRepeatListeningTime(
      payload[TypeConstants.durationIdKey] as int,
      realDuration: _realDurationOf(payload),
      completionId: completionId,
      repeatEndMs:
          firstCreditMs ?? payload[TypeConstants.timestampIdKey] as int,
      trackId: payload[TypeConstants.trackIdKey] as String?,
    );
    AppLogger.d(
      'STATS',
      'Repeat play-through recorded for track ${payload[TypeConstants.trackIdKey]}',
    );

    await _refreshStatsAndUpNext();
    await _syncHealthKit(payload).catchError((e) {
      AppLogger.e('STATS', 'HealthKit sync error', e);
    });
    return true;
  } catch (e) {
    AppLogger.e('STATS', 'Failed to record repeat play-through', e);
    return false;
  }
}

/// Process any pending track completions that were stored while the app was in the background.
/// This is typically called when the app starts or returns to the foreground.
///
/// Returns the number of successfully processed tracks.
///
/// Example:
/// ```dart
/// processPendingCompletedTracks().then((count) {
///   if (count > 0) print('Processed $count tracks');
/// });
/// ```
Future<int> processPendingCompletedTracks([SharedPreferences? prefs]) async {
  // If already processing, skip this call
  if (_isProcessingPendingTracks) {
    AppLogger.d(
      'STATS',
      'Already processing pending tracks, skipping this call',
    );
    return 0;
  }

  try {
    _isProcessingPendingTracks = true;

    // Use the provided SharedPreferences or create a new storage
    final storage = prefs != null
        ? CompletedTracksStorage(prefs)
        : await CompletedTracksStorage.create();

    final pendingTracksJson = await storage.loadPendingTracks();
    if (pendingTracksJson.isEmpty) {
      _isProcessingPendingTracks = false;
      return 0;
    }

    final acknowledgedTracks = <String>[];
    final repeats = <({String raw, int first, Map<String, dynamic> event})>[];

    // Always deliver ordinary completions first.
    for (var trackJson in pendingTracksJson) {
      try {
        final payload = Map<String, dynamic>.from(
          jsonDecode(trackJson) as Map<dynamic, dynamic>,
        );

        if (payload case {
          'repeatOf': final int first,
          'repeat': final Map<String, dynamic> event,
        }) {
          repeats.add((raw: trackJson, first: first, event: event));
        } else if (await handleStats(
          payload,
          legacyReplay: !payload.containsKey('firstCreditMs'),
        )) {
          acknowledgedTracks.add(trackJson);
        }
      } catch (e) {
        AppLogger.e('STATS', 'Error processing track', e);
      }
    }

    for (final repeat in repeats) {
      if (await handleRepeatPlaythrough(
        repeat.event,
        firstCreditMs: repeat.first,
      )) {
        acknowledgedTracks.add(repeat.raw);
      }
    }

    // Remove only acknowledged snapshot entries from the current queue.
    // Enqueues that happened while awaiting a completion must survive.
    await storage.removeCompletedTracks(acknowledgedTracks);

    return acknowledgedTracks.length;
  } catch (e) {
    AppLogger.e('STATS', 'Error processing pending tracks', e);
    return 0;
  } finally {
    _isProcessingPendingTracks = false;
  }
}

/// Store a track completion payload for later processing.
/// This is typically called when immediate stats processing fails.
Future<void> storeTrackCompletion(
  SharedPreferences prefs,
  Map<String, dynamic> payload,
) async {
  final storage = CompletedTracksStorage(prefs);
  // Preserve the origin of new iOS plays on retry. Older queued sessions
  // have no firstCreditMs and may already exist in receipt-less history.
  await storage.addCompletedTrack({
    ...payload,
    if (payload.containsKey(TypeConstants.timestampIdKey))
      'firstCreditMs': payload[TypeConstants.timestampIdKey],
  });
}

@visibleForTesting
Future<void> Function(Map<String, dynamic> payload)? healthSyncOverride;

Future<void> _syncHealthKit(Map<String, dynamic> payload) async {
  final override = healthSyncOverride;
  if (override != null) return override(payload);
  var healthKitManager = HealthKitManager();

  if (!await healthKitManager.isSessionSynced(
    payload[TypeConstants.timestampIdKey],
  )) {
    var success = await _updateHealthKit(payload);
    if (success) {
      await healthKitManager.markSessionAsSynced(
        payload[TypeConstants.timestampIdKey],
      );
    }
  }
}

/// The real time a completion payload took, when the player measured it.
/// Payloads saved before it was recorded have none.
int? _realDurationOf(Map<String, dynamic> payload) =>
    (payload[TypeConstants.realDurationIdKey] as num?)?.toInt();

/// How long the session ran: its recording length at the speeds it was heard
/// at, else (no real time recorded) its length.
int _elapsedOf(Map<String, dynamic> payload) =>
    _realDurationOf(payload) ?? payload[TypeConstants.durationIdKey] as int;

/// Health gets the real time spent, not the recording's length: mindful
/// minutes are time sat, and a 60-minute talk heard at 2x took 30. The
/// interval ends when the completion was recorded.
@visibleForTesting
({DateTime start, DateTime end}) healthIntervalOf(
  Map<String, dynamic> payload,
) {
  final end = DateTime.fromMillisecondsSinceEpoch(
    payload[TypeConstants.timestampIdKey],
  );
  return (
    start: end.subtract(Duration(milliseconds: _elapsedOf(payload))),
    end: end,
  );
}

Future<bool> _updateHealthKit(Map<String, dynamic> payload) async {
  final interval = healthIntervalOf(payload);
  return await HealthKitManager().writeMindfulnessData(
    interval.start,
    interval.end,
  );
}

/// Checks if a session was manually added (not from a track)
bool isManualSession(LocalAudioCompleted session) {
  return session.id == TypeConstants.manual1 ||
      session.id == TypeConstants.manual2 ||
      session.id == TypeConstants.manual3 ||
      session.id == TypeConstants.manual4;
}

bool isFreezeSession(LocalAudioCompleted session) {
  return session.id == TypeConstants.streakFreeze;
}

/// Gets the display title for a manual session based on its ID
String getManualSessionTitle(String id, AppLocalizations l10n) {
  switch (id) {
    case TypeConstants.manual1:
      return l10n.morningMeditation;
    case TypeConstants.manual2:
      return l10n.afternoonMeditation;
    case TypeConstants.manual3:
      return l10n.eveningMeditation;
    case TypeConstants.manual4:
      return l10n.nightMeditation;
    default:
      return l10n.manuallyAddedSession;
  }
}

/// Gets the manual session ID based on the time of day
String _getManualSessionId(DateTime dateTime) {
  final hour = dateTime.hour;
  if (hour >= 5 && hour < 12) {
    return TypeConstants.manual1; // Morning
  } else if (hour >= 12 && hour < 18) {
    return TypeConstants.manual2; // Afternoon
  } else if (hour >= 18 && hour < 23) {
    return TypeConstants.manual3; // Evening
  } else {
    return TypeConstants.manual4; // Night
  }
}

/// Removes a previously recorded session from stats.
///
/// Matches on id + timestamp so that duplicate ids on different days are
/// unaffected. Recalculates streak + consistency, refreshes providers, and
/// updates the home widget.
Future<bool> deleteSession({
  required LocalAudioCompleted session,
  StatsManager? statsManager,
}) async {
  try {
    statsManager ??= StatsManager();
    await statsManager.initialize();
    await statsManager.removeAudioCompleted(session);

    await _refreshStatsAndUpNext();

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await _rescheduleReminders(endMs: nowMs, durationMs: 0);

    try {
      final updatedStats = await statsManager.localAllStats;
      HomeWidgetService.updateWidgetFromStats(updatedStats).catchError((e) {
        AppLogger.e('STATS', 'Failed to update home widget', e);
      });
    } catch (widgetError) {
      AppLogger.e(
        'STATS',
        'Failed to get stats for widget update',
        widgetError,
      );
    }

    return true;
  } catch (e) {
    AppLogger.e('STATS', 'Failed to delete session', e);
    await _refreshStatsAndUpNext();
    return false;
  }
}

/// Skips HealthKit sync as manual sessions shouldn't sync to HealthKit
Future<bool> addManualSession({
  required DateTime dateTime,
  required int durationMinutes,
  StatsManager? statsManager,
}) async {
  try {
    // Validate inputs
    if (dateTime.isAfter(DateTime.now())) {
      AppLogger.e('STATS', 'Cannot add session in the future');
      return false;
    }

    // Allow 0 duration (empty field defaults to 0)
    // Convert duration from minutes to milliseconds
    final durationMs = durationMinutes * 60 * 1000;
    final timestamp = dateTime.millisecondsSinceEpoch;

    // Get the appropriate manual session ID based on time of day
    final manualId = _getManualSessionId(dateTime);

    // Create manual session entry
    final manualSession = LocalAudioCompleted(
      id: manualId,
      timestamp: timestamp,
    );

    // Initialize stats manager if not provided
    statsManager ??= StatsManager();
    await statsManager.initialize();

    // Add the manual session (this will update streaks, consistency score, etc.)
    await statsManager.addAudioCompleted(
      manualSession,
      durationMs,
      kind: LocalAudioCompleted.kindPractice,
    );
    AppLogger.d(
      'STATS',
      'Manual session added successfully for ${dateTime.toString()}',
    );

    // Refresh stats from local; upNextProvider rebuilds reactively.
    await _refreshStatsAndUpNext();

    await _rescheduleReminders(
      endMs: timestamp,
      durationMs: durationMs,
      manualEdit: true,
    );

    // Update home widget with latest stats (fire-and-forget to avoid blocking)
    try {
      final updatedStats = await statsManager.localAllStats;
      HomeWidgetService.updateWidgetFromStats(updatedStats).catchError((e) {
        AppLogger.e('STATS', 'Failed to update home widget', e);
      });
      AppLogger.d('STATS', 'Home widget update initiated');
    } catch (widgetError) {
      // Don't fail the whole operation if widget update fails
      AppLogger.e(
        'STATS',
        'Failed to get stats for widget update',
        widgetError,
      );
    }

    return true;
  } catch (e) {
    AppLogger.e('STATS', 'Failed to add manual session', e);
    return false;
  }
}

/// Adds a manual session to each date in [dates] at noon, with the same
/// [durationMinutes] applied to every day. Stats are recalculated after every
/// insert (StatsManager requires it for streak math), but provider refresh and
/// home-widget update happen once at the end so the UI doesn't thrash.
///
/// Returns the count of dates successfully added. Future-dated entries are
/// silently skipped.
Future<int> addManualSessions({
  required List<DateTime> dates,
  required int durationMinutes,
  StatsManager? statsManager,
}) async {
  statsManager ??= StatsManager();
  await statsManager.initialize();
  final durationMs = durationMinutes * 60 * 1000;
  // Read "now" from the manager so test clock injection
  // (setCurrentDateForTesting) flows through here too.
  final now = statsManager.currentDate;
  var added = 0;
  int latestTimestamp = 0;

  for (final date in dates) {
    // Anchor at the shared manual-session hour so the calendar's streak
    // preview agrees with how this entry will actually be bucketed.
    final dateTime = DateTime(
      date.year,
      date.month,
      date.day,
      manualSessionAnchorHour,
    );
    if (dateTime.isAfter(now)) continue;

    try {
      final manualId = _getManualSessionId(dateTime);
      final entry = LocalAudioCompleted(
        id: manualId,
        timestamp: dateTime.millisecondsSinceEpoch,
      );
      await statsManager.addAudioCompleted(
        entry,
        durationMs,
        updateWidget: false,
        kind: LocalAudioCompleted.kindPractice,
      );
      added++;
      if (entry.timestamp > latestTimestamp) {
        latestTimestamp = entry.timestamp;
      }
    } catch (e) {
      AppLogger.e('STATS', 'Failed to add manual session in bulk for $date', e);
    }
  }

  if (added > 0) {
    await _refreshStatsAndUpNext();
    try {
      final updatedStats = await statsManager.localAllStats;
      HomeWidgetService.updateWidgetFromStats(updatedStats).catchError((e) {
        AppLogger.e('STATS', 'Failed to update home widget', e);
      });
    } catch (widgetError) {
      AppLogger.e(
        'STATS',
        'Failed to get stats for widget update',
        widgetError,
      );
    }

    await _rescheduleReminders(
      endMs: latestTimestamp,
      durationMs: durationMs,
      manualEdit: true,
    );
  }

  return added;
}

/// Loads past sessions from a history file's text ([HistoryImport]) into the
/// stats and returns how many were new. Throws a [FormatException] when the
/// text is not a history file. Importing the same file again adds nothing.
Future<int> importHistoryFile({
  required String source,
  StatsManager? statsManager,
}) async {
  statsManager ??= StatsManager();
  await statsManager.initialize();
  final sessions = HistoryImport.parse(
    source,
    dayBoundaryOffset: statsManager.dayBoundaryOffset,
  );
  final added = await statsManager.importHistory(sessions);
  if (added > 0) await _refreshStatsAndUpNext();
  return added;
}

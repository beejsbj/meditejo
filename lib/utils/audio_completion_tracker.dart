import 'dart:convert';

import 'package:medito/models/local_audio_completed.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/utils/day_boundary.dart';

class AudioCompletionTracker {
  /// Older histories moved midnight plays to their start without keeping
  /// their end on the row. Only repair that date when the original receipt
  /// independently confirms it and the displayed time has no own credit.
  static LocalAllStats restoreCreditTimes(LocalAllStats stats) {
    final rows = stats.audioCompleted;
    if (rows == null || stats.completionReceipts.isEmpty) return stats;
    final receipts = stats.completionReceipts.toSet();
    final claimed = {
      for (final row in rows)
        if (row.creditTimeMs != null) (row.id, row.creditTimeMs),
    };
    List<LocalAudioCompleted>? repaired;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final elapsed = row.initialElapsedMs ?? row.realOrDurationMs;
      if (row.creditTimeMs != null || elapsed == null || elapsed <= 0) continue;
      final end = row.timestamp + elapsed;
      bool credited(int ms) =>
          receipts.contains(jsonEncode(['completion', row.id, ms]));
      if (!credited(row.timestamp) &&
          credited(end) &&
          checkTrackCrossedMidnight(endTimestamp: end, duration: elapsed) &&
          // An aggregate that includes loops can end at a later, deleted
          // play's receipt. Wait for the original replay when ambiguous.
          creditForOrdering(row, receipts, rows) == end &&
          claimed.add((row.id, end))) {
        repaired ??= [...rows];
        repaired[i] = row.copyWith(creditTimeMs: end);
      }
    }
    return repaired == null ? stats : stats.copyWith(audioCompleted: repaired);
  }

  /// Checks if a track crossed the user-perceived day boundary.
  ///
  /// With `dayBoundaryOffset = Duration.zero` (default) this is the legacy
  /// midnight check. A positive offset (e.g. +4h) shifts the boundary later,
  /// so a late-night session no longer counts as "crossing".
  static bool checkTrackCrossedMidnight({
    required int endTimestamp,
    required int duration,
    Duration dayBoundaryOffset = Duration.zero,
  }) {
    var endTime = DateTime.fromMillisecondsSinceEpoch(endTimestamp);
    var startTime = DateTime.fromMillisecondsSinceEpoch(
      endTimestamp - duration,
    );

    final startDay = dayOf(startTime, dayBoundaryOffset);
    final endDay = dayOf(endTime, dayBoundaryOffset);

    return startDay.isBefore(endDay);
  }

  /// Updates stats with a new completed audio track
  static LocalAllStats updateStatsWithCompletedAudio({
    required LocalAllStats? stats,
    required LocalAudioCompleted audioCompleted,
    required int duration,
  }) {
    // tracksChecked marks catalogue tracks as done. Timer ids carry their
    // length, so each one would be a new, meaningless entry.
    final checksTrack = !isTimerSessionId(audioCompleted.id);
    if (stats == null) {
      return LocalAllStats.empty().copyWith(
        audioCompleted: [audioCompleted],
        tracksChecked: [if (checksTrack) audioCompleted.id],
        totalTracksCompleted: 1,
        totalTimeListened: duration,
        updated: DateTime.now().toUtc().millisecondsSinceEpoch,
      );
    }

    final newDuration = duration + (stats.totalTimeListened);
    final newTotalTracks = 1 + (stats.totalTracksCompleted);

    var updatedTracksCompleted = stats.tracksChecked ?? [];
    if (checksTrack && !updatedTracksCompleted.contains(audioCompleted.id)) {
      updatedTracksCompleted.add(audioCompleted.id);
    }

    return stats.copyWith(
      tracksChecked: updatedTracksCompleted,
      audioCompleted: [...?stats.audioCompleted, audioCompleted],
      totalTracksCompleted: newTotalTracks,
      updated: DateTime.now().toUtc().millisecondsSinceEpoch,
      totalTimeListened: newDuration,
    );
  }

  // An older midnight row can include several loops. Its displayed
  // duration is an upper bound, not its original elapsed time. Use the
  // sole unclaimed normal receipt inside that span for ordering only.
  // Leave the actual row and reminder anchor for its original replay.
  static int creditForOrdering(
    LocalAudioCompleted row,
    Set<String> receipts,
    List<LocalAudioCompleted> rows,
  ) => unambiguousCredit(row, receipts, rows) ?? row.timestamp;

  // A displayed end and one or more shifted ends can all fit a row.
  // The ordering fallback is not evidence that this row owns a receipt.
  static int? unambiguousCredit(
    LocalAudioCompleted row,
    Set<String> receipts,
    List<LocalAudioCompleted> rows,
  ) {
    final known = row.creditTimeMs;
    if (known != null) return known;
    final shown = row.timestamp;
    final length = row.realOrDurationMs;
    if (length == null ||
        !checkTrackCrossedMidnight(
          endTimestamp: shown + length,
          duration: length,
        )) {
      return shown;
    }
    int? candidate =
        receipts.contains(jsonEncode(['completion', row.id, shown]))
        ? shown
        : null;
    for (final id in receipts) {
      try {
        if (jsonDecode(id) case [
          'completion',
          final String track,
          final int time,
        ] when track == row.id && time > shown && time <= shown + length) {
          if (!checkTrackCrossedMidnight(
                endTimestamp: time,
                duration: time - shown,
              ) ||
              rows.any(
                (other) =>
                    other.id == track &&
                    (other.creditTimeMs ?? other.timestamp) == time,
              )) {
            continue;
          }
          if (candidate != null) return null;
          candidate = time;
        }
      } on FormatException {
        // Older receipts may be opaque.
        continue;
      }
    }
    return candidate ?? shown;
  }

  /// Adds the minutes of a repeated play-through (repeat once / forever).
  /// The first play-through is already recorded as the session via
  /// [updateStatsWithCompletedAudio]; repetitions only add listening time so
  /// looping one track does not inflate the session count.
  ///
  /// With [trackId], [duration] is also added to that track's most recent
  /// entry with a recorded length at or before [repeatEndMs], so it appears
  /// on the session day. No such entry (an older history, with no recorded length)
  /// leaves only the running total. If the session it repeats was deleted,
  /// the minutes go to the track's latest remaining session instead.
  ///
  /// [realDuration] is the real time the repeat took (its speed applied); it
  /// is added to the entry's real time, which an entry without one starts
  /// from its recorded length. Without it the repeat's real time is its
  /// length. With no entry to add to, only the running total (recording
  /// length) grows, so its real time reads as its length.
  static LocalAllStats addRepeatListeningTime({
    required LocalAllStats? stats,
    required int duration,
    int? repeatEndMs,
    int? realDuration,
    String? trackId,
  }) {
    final base = stats ?? LocalAllStats.empty();
    var entries = base.audioCompleted;
    if (trackId != null && entries != null) {
      var latest = -1;
      int? latestCredit;
      final receipts = base.completionReceipts.toSet();
      for (var i = 0; i < entries.length; i++) {
        final entry = entries[i];
        if (entry.id != trackId || entry.durationMs == null) continue;
        final credited = creditForOrdering(entry, receipts, entries);
        if ((repeatEndMs == null || credited <= repeatEndMs) &&
            (latestCredit == null || credited >= latestCredit)) {
          latest = i;
          latestCredit = credited;
        }
      }
      if (latest >= 0) {
        entries = [...entries];
        final entry = entries[latest];
        final realMs = entry.realMs == null && realDuration == null
            ? null
            : entry.realOrDurationMs! + (realDuration ?? duration);
        entries[latest] = entry.copyWith(
          initialElapsedMs: entry.initialElapsedMs ?? entry.realOrDurationMs,
          durationMs: entry.durationMs! + duration,
          realMs: realMs,
        );
      }
    }
    return base.copyWith(
      audioCompleted: entries,
      totalTimeListened: base.totalTimeListened + duration,
      updated: DateTime.now().toUtc().millisecondsSinceEpoch,
    );
  }
}

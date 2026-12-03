import 'dart:convert';

import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/local_audio_completed.dart';
import 'package:medito/utils/audio_completion_tracker.dart';
import 'package:medito/utils/day_boundary.dart';

/// Past sessions from another meditation app, loaded once from a history file
/// so the streaks, calendar and totals start where the practice did.
///
/// The file is JSON:
///
/// ```json
/// {
///   "format": "meditejo-history",
///   "version": 1,
///   "sessions": [
///     {"id": "wu-123", "source": "wakingUp", "end": "2022-04-07T20:03:13Z",
///      "seconds": 600, "title": "…", "kind": "practice"}
///   ]
/// }
/// ```
///
/// `end` is when the session ended, `seconds` how long it ran, `kind`
/// `practice` or `talks` (optional), `source` `wakingUp`, `insightTimer` or
/// anything else (shown as "Imported history"). `id` must be stable across
/// exports of the same history: it is what makes a second import of the same
/// file add nothing.
///
/// Each session is kept in the history under its own id, prefixed so the
/// stats can tell it from a session sat in this app: [wakingUpPrefix],
/// [insightTimerPrefix], else [historyPrefix].
abstract final class HistoryImport {
  static const format = 'meditejo-history';
  static const historyPrefix = 'hist-';
  static const wakingUpPrefix = 'hist-wu-';
  static const insightTimerPrefix = 'hist-it-';

  static bool isImported(String id) => id.startsWith(historyPrefix);

  /// Sessions ending before this, or a session longer than [maxSession], are
  /// taken for a bad export (an epoch 0 or a year 1 date, a length in the
  /// wrong unit) and skipped, rather than put into the stats for good.
  static final earliestEnd = DateTime.utc(2000);
  static const maxSession = Duration(hours: 24);

  /// The sessions in [source], a history file's text. Throws a
  /// [FormatException] when it is not one. Sessions with no time, no id, a
  /// date that does not parse, an end before 2000 or more than a day after
  /// [now] (the clock, by default), or a length of zero or over 24 hours are
  /// skipped.
  static List<LocalAudioCompleted> parse(
    String source, {
    Duration dayBoundaryOffset = Duration.zero,
    DateTime? now,
  }) {
    final Object? json;
    try {
      json = jsonDecode(source);
    } on FormatException {
      throw const FormatException('Not JSON');
    }
    if (json is! Map<String, dynamic> ||
        json['format'] != format ||
        json['sessions'] is! List) {
      throw const FormatException('Not a history file');
    }
    final latestEnd = (now ?? DateTime.now()).add(const Duration(days: 1));
    final out = <LocalAudioCompleted>[];
    for (final raw in json['sessions'] as List) {
      if (raw is! Map<String, dynamic>) continue;
      final entry = _session(raw, dayBoundaryOffset, latestEnd);
      if (entry != null) out.add(entry);
    }
    return out;
  }

  static LocalAudioCompleted? _session(
    Map<String, dynamic> raw,
    Duration dayBoundaryOffset,
    DateTime latestEnd,
  ) {
    final id = raw['id'];
    final end = DateTime.tryParse(raw['end'] is String ? raw['end'] : '');
    final seconds = raw['seconds'];
    if (id is! String || id.isEmpty || end == null || seconds is! num) {
      return null;
    }
    if (end.isBefore(earliestEnd) || end.isAfter(latestEnd)) return null;
    // Bound the raw value first: a finite but huge number (1e306) would
    // overflow to infinity when scaled and make round() throw.
    if (!seconds.isFinite || seconds <= 0) return null;
    if (seconds > maxSession.inSeconds) return null;
    final durationMs = (seconds * 1000).round();
    if (durationMs <= 0 || durationMs > maxSession.inMilliseconds) return null;

    final prefix = switch (raw['source']) {
      'wakingUp' => wakingUpPrefix,
      'insightTimer' => insightTimerPrefix,
      _ => historyPrefix,
    };
    final kind = switch (raw['kind']) {
      LocalAudioCompleted.kindTalks => LocalAudioCompleted.kindTalks,
      _ => LocalAudioCompleted.kindPractice,
    };
    final title = raw['title'];

    // Dated as a session sat here is: by when it ended, unless it ran over
    // midnight, when it belongs to the day it began.
    var timestamp = end.millisecondsSinceEpoch;
    if (AudioCompletionTracker.checkTrackCrossedMidnight(
      endTimestamp: timestamp,
      duration: durationMs,
      dayBoundaryOffset: dayBoundaryOffset,
    )) {
      timestamp -= durationMs;
    }

    return LocalAudioCompleted(
      timestamp: timestamp,
      id: '$prefix$id',
      durationMs: durationMs,
      kind: kind,
      title: title is String && title.isNotEmpty ? title : null,
    );
  }

  /// [stats] with every session of [incoming] it does not already hold
  /// added, and how many that was. A session is already held when an entry
  /// has its id, so importing the same file twice adds nothing, and a session
  /// deleted from the history comes back only on a fresh import.
  ///
  /// The totals grow by what was added, and the longest streak is the
  /// longest run of days in the whole history. The current streak and the
  /// consistency score are left to the caller, which owns the clock.
  static ({LocalAllStats stats, int added}) merge(
    LocalAllStats stats,
    List<LocalAudioCompleted> incoming, {
    Duration dayBoundaryOffset = Duration.zero,
    required DateTime now,
  }) {
    final existing = stats.audioCompleted ?? const <LocalAudioCompleted>[];
    final held = {for (final e in existing) e.id};
    final added = <LocalAudioCompleted>[];
    for (final entry in incoming) {
      if (held.add(entry.id)) added.add(entry);
    }
    if (added.isEmpty) return (stats: stats, added: 0);

    final history = [...existing, ...added]
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    final addedMs = added.fold<int>(0, (sum, e) => sum + (e.durationMs ?? 0));
    final longest = longestRun(
      history.map((e) => e.timestamp),
      dayBoundaryOffset: dayBoundaryOffset,
      now: now,
    );
    return (
      stats: stats.copyWith(
        audioCompleted: history,
        totalTimeListened: stats.totalTimeListened + addedMs,
        totalTracksCompleted: stats.totalTracksCompleted + added.length,
        streakLongest: longest > stats.streakLongest
            ? longest
            : stats.streakLongest,
        updated: now.toUtc().millisecondsSinceEpoch,
      ),
      added: added.length,
    );
  }

  /// The most consecutive days with a session among [timestamps], up to
  /// today.
  static int longestRun(
    Iterable<int> timestamps, {
    Duration dayBoundaryOffset = Duration.zero,
    required DateTime now,
  }) {
    final today = dayOf(now, dayBoundaryOffset);
    final days = <DateTime>{
      for (final ts in timestamps)
        dayOf(DateTime.fromMillisecondsSinceEpoch(ts), dayBoundaryOffset),
    }.where((d) => !d.isAfter(today)).toList()..sort();
    var best = 0, run = 0;
    DateTime? previous;
    for (final day in days) {
      final next = previous == null
          ? null
          : DateTime(previous.year, previous.month, previous.day + 1);
      run = next != null && day == next ? run + 1 : 1;
      if (run > best) best = run;
      previous = day;
    }
    return best;
  }
}

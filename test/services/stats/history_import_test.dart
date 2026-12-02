import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/local_audio_completed.dart';
import 'package:medito/services/stats/history_import.dart';
import 'package:medito/services/stats/practice_summary.dart';
import 'package:medito/utils/stats_manager.dart';
import 'package:medito/utils/stats_updater.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Synthetic history: made-up ids, titles and dates.
String _end(DateTime local) => local.toUtc().toIso8601String();

String _file(List<Object?> sessions) => jsonEncode({
  'format': 'meditejo-history',
  'version': 1,
  'sessions': sessions,
});

final _sessions = <Map<String, Object?>>[
  // Three days in a row in 2023: the longest run.
  {
    'id': 'a1',
    'source': 'wakingUp',
    'end': _end(DateTime(2023, 3, 1, 8, 20)),
    'seconds': 600,
    'title': 'Quiet Lake',
    'kind': 'practice',
  },
  {
    'id': 'a2',
    'source': 'wakingUp',
    'end': _end(DateTime(2023, 3, 2, 8, 30)),
    'seconds': 1200,
    'title': 'On Noticing',
    'kind': 'talks',
  },
  {
    'id': 'b1',
    'source': 'insightTimer',
    'end': _end(DateTime(2023, 3, 3, 21, 0)),
    'seconds': 900,
    'title': 'Evening Field',
  },
  // Ran over midnight: belongs to the 9th, the day it began.
  {
    'id': 'c1',
    'source': 'someOtherApp',
    'end': _end(DateTime(2023, 6, 10, 0, 10)),
    'seconds': 1800,
    'title': 'Late Sit',
  },
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parse', () {
    test('reads each session with a prefixed id, length, kind and title', () {
      final entries = HistoryImport.parse(_file(_sessions));
      expect(entries.map((e) => e.id), [
        'hist-wu-a1',
        'hist-wu-a2',
        'hist-it-b1',
        'hist-c1',
      ]);
      expect(entries.map((e) => e.durationMs), [
        600000,
        1200000,
        900000,
        1800000,
      ]);
      expect(entries.map((e) => e.kind), [
        LocalAudioCompleted.kindPractice,
        LocalAudioCompleted.kindTalks,
        LocalAudioCompleted.kindPractice, // no kind: practice
        LocalAudioCompleted.kindPractice,
      ]);
      expect(entries.first.title, 'Quiet Lake');
      expect(
        entries.first.timestamp,
        DateTime(2023, 3, 1, 8, 20).millisecondsSinceEpoch,
      );
      expect(entries.every((e) => e.courseId == null), isTrue);
    });

    test('a session over midnight is dated by when it began', () {
      final late = HistoryImport.parse(_file(_sessions)).last;
      expect(
        DateTime.fromMillisecondsSinceEpoch(late.timestamp),
        DateTime(2023, 6, 9, 23, 40),
      );
    });

    test('skips sessions with no id, no time or a bad date', () {
      final entries = HistoryImport.parse(
        _file([
          {'id': '', 'end': _end(DateTime(2023)), 'seconds': 60},
          {'id': 'x', 'end': 'not a date', 'seconds': 60},
          {'id': 'y', 'end': _end(DateTime(2023)), 'seconds': 0},
          {'id': 'z', 'end': _end(DateTime(2023))},
          'not a session',
          {'id': 'ok', 'end': _end(DateTime(2023)), 'seconds': 60},
        ]),
      );
      expect(entries.map((e) => e.id), ['hist-ok']);
    });

    test('skips sessions dated before 2000 or more than a day ahead', () {
      final entries = HistoryImport.parse(
        _file([
          {
            'id': 'epoch',
            'end': DateTime.fromMillisecondsSinceEpoch(
              0,
              isUtc: true,
            ).toIso8601String(),
            'seconds': 60,
          },
          {'id': 'year1', 'end': '0001-01-01T00:00:00Z', 'seconds': 60},
          {'id': 'y1999', 'end': '1999-12-31T23:59:59Z', 'seconds': 60},
          {
            'id': 'future',
            'end': _end(DateTime.now().add(const Duration(days: 30))),
            'seconds': 60,
          },
          {'id': 'ok', 'end': _end(DateTime(2023)), 'seconds': 60},
          {
            'id': 'today',
            'end': _end(DateTime.now().subtract(const Duration(minutes: 5))),
            'seconds': 60,
          },
        ]),
      );
      expect(entries.map((e) => e.id), ['hist-ok', 'hist-today']);
    });

    test('skips sessions with a length that is not 0 < s <= 24 h', () {
      final end = _end(DateTime(2023, 5, 5, 12));
      final entries = HistoryImport.parse(
        _file([
          {'id': 'zero', 'end': end, 'seconds': 0},
          {'id': 'negative', 'end': end, 'seconds': -30},
          {'id': 'over', 'end': end, 'seconds': 24 * 3600 + 1},
          {'id': 'huge', 'end': end, 'seconds': 10000000000},
          {'id': 'overflow', 'end': end, 'seconds': 1e306},
          {'id': 'max', 'end': end, 'seconds': 24 * 3600},
          {'id': 'short', 'end': end, 'seconds': 1},
        ]),
      );
      expect(entries.map((e) => e.id), ['hist-max', 'hist-short']);
    });

    test('rejects text that is not a history file', () {
      expect(() => HistoryImport.parse('{'), throwsFormatException);
      expect(() => HistoryImport.parse('[]'), throwsFormatException);
      expect(
        () => HistoryImport.parse(jsonEncode({'sessions': []})),
        throwsFormatException,
      );
    });
  });

  group('merge', () {
    final now = DateTime(2024, 1, 10, 12);
    final own = LocalAudioCompleted(
      timestamp: DateTime(2024, 1, 10, 9).millisecondsSinceEpoch,
      id: 'manual1',
      durationMs: 300000,
      kind: LocalAudioCompleted.kindPractice,
    );
    final base = LocalAllStats.empty().copyWith(
      audioCompleted: [own],
      totalTimeListened: 300000,
      totalTracksCompleted: 1,
      streakLongest: 1,
    );

    test('adds every new session and grows the totals by them', () {
      final result = HistoryImport.merge(
        base,
        HistoryImport.parse(_file(_sessions)),
        now: now,
      );
      expect(result.added, 4);
      expect(result.stats.audioCompleted, hasLength(5));
      expect(
        result.stats.totalTimeListened,
        300000 + (600 + 1200 + 900 + 1800) * 1000,
      );
      expect(result.stats.totalTracksCompleted, 5);
      // The history stays in time order.
      final ts = result.stats.audioCompleted!.map((e) => e.timestamp).toList();
      expect(ts, [...ts]..sort());
      // Imported sessions mark no track as done.
      expect(result.stats.tracksChecked, isEmpty);
    });

    test('the longest streak covers the imported days', () {
      final result = HistoryImport.merge(
        base,
        HistoryImport.parse(_file(_sessions)),
        now: now,
      );
      expect(result.stats.streakLongest, 3);
    });

    test('importing the same file twice adds nothing the second time', () {
      final entries = HistoryImport.parse(_file(_sessions));
      final once = HistoryImport.merge(base, entries, now: now);
      final twice = HistoryImport.merge(
        once.stats,
        HistoryImport.parse(_file(_sessions)),
        now: now,
      );
      expect(twice.added, 0);
      expect(twice.stats.audioCompleted, hasLength(5));
      expect(twice.stats.totalTimeListened, once.stats.totalTimeListened);
    });

    test('a later export adds only its new sessions', () {
      final once = HistoryImport.merge(
        base,
        HistoryImport.parse(_file(_sessions.take(2).toList())),
        now: now,
      );
      final later = HistoryImport.merge(
        once.stats,
        HistoryImport.parse(_file(_sessions)),
        now: now,
      );
      expect(once.added, 2);
      expect(later.added, 2);
      expect(later.stats.audioCompleted, hasLength(5));
    });
  });

  group('stats with imported history', () {
    test('totals, days and the breakdown include the imported sessions', () {
      final now = DateTime(2024, 1, 10, 12);
      final stats = HistoryImport.merge(
        LocalAllStats.empty(),
        HistoryImport.parse(_file(_sessions)),
        now: now,
      ).stats;
      final summary = PracticeSummary.from(stats, now: now);

      expect(summary.sessions, 4);
      expect(summary.allTime, const Duration(seconds: 4500));
      expect(summary.practiceTime, const Duration(seconds: 3300));
      expect(summary.talksTime, const Duration(seconds: 1200));
      expect(summary.firstDay, DateTime(2023, 3, 1));
      expect(summary.daysPractised, {
        DateTime(2023, 3, 1),
        DateTime(2023, 3, 2),
        DateTime(2023, 3, 3),
        DateTime(2023, 6, 9),
      });
      expect(
        {for (final s in summary.sources) s.source: s.time},
        {
          PracticeSource.wakingUp: const Duration(seconds: 1800),
          PracticeSource.importedHistory: const Duration(seconds: 1800),
          PracticeSource.insightTimer: const Duration(seconds: 900),
        },
      );
    });
  });

  group('importHistoryFile', () {
    late StatsManager statsManager;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      statsManager = StatsManager();
      await statsManager.initializeForTesting();
      statsManager.setCurrentDateForTesting(DateTime(2023, 3, 3, 22));
      statsManager.setStatsForTesting(LocalAllStats.empty());
    });

    tearDown(() => statsManager.resetForTesting());

    test(
      'saves once, sets the streaks, and a re-import adds nothing',
      () async {
        final file = _file(_sessions);
        final first = await importHistoryFile(
          source: file,
          statsManager: statsManager,
        );
        final second = await importHistoryFile(
          source: file,
          statsManager: statsManager,
        );
        final stats = statsManager.currentStats!;
        expect(first, 4);
        expect(second, 0);
        expect(stats.audioCompleted, hasLength(4));
        expect(stats.streakCurrent, 3);
        expect(stats.streakLongest, 3);
        expect(stats.consistencyScore, greaterThan(0));
      },
    );

    test(
      'a file that is not a history file throws and changes nothing',
      () async {
        await expectLater(
          importHistoryFile(source: '{"x": 1}', statsManager: statsManager),
          throwsFormatException,
        );
        expect(statsManager.currentStats!.audioCompleted, isEmpty);
      },
    );
  });
}

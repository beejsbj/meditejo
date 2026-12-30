import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/library/playlist_receipt.dart';
import 'package:medito/services/stats/session_label.dart';
import '../helpers/dharma_seed_fake_api.dart';
import 'package:medito/constants/strings/shared_preference_constants.dart';
import 'package:medito/constants/types/type_constants.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/local_audio_completed.dart';
import 'package:medito/utils/stats_manager.dart';
import 'package:medito/utils/stats_updater.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/stats_preferences_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(useSystemSqlite);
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

  tearDown(() {
    healthSyncOverride = null;
    manager.resetForTesting();
  });

  test('A fails to check, B finishes, both replay once after restart', () async {
    const course = 'yt-playlist-one';
    const a = (courseId: course, trackId: 'yt-video-a', ordinal: 1);
    const b = (courseId: course, trackId: 'yt-video-b', ordinal: 1);
    final dir = await Directory.systemTemp.createTemp('occurrence-replay');
    LibraryDatabase open() =>
        LibraryDatabase(NativeDatabase(File('${dir.path}/library.sqlite')));
    var db = open();
    addTearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });
    final library = LibraryStore(db);
    await library.add(
      LibraryDraft(sourceId: course, kind: LibraryKind.course, title: course),
    );
    library.dispose();
    await db
        .into(db.youtubePlaylists)
        .insert(
          YoutubePlaylistsCompanion.insert(
            playlistId: 'one',
            title: 'Playlist',
            uploader: '',
            thumbnail: '',
            videoIds: '["a","b","a","b"]',
            lastCheckedAt: now,
          ),
        );
    final owner = (await db.playlistOwner(course))!;
    final first = payload(id: PlaylistReceipt(a, owner).encode());
    final second = payload(
      id: PlaylistReceipt(b, owner).encode(),
      end: now.add(const Duration(minutes: 10)).millisecondsSinceEpoch,
    );
    await db.customStatement(
      "CREATE TRIGGER fail_a BEFORE INSERT ON occurrence_receipts BEGIN SELECT RAISE(ABORT, 'injected'); END",
    );
    expect(await handleStats(first, library: db), isFalse);
    expect(await db.completedOccurrences(course), isEmpty);
    expect((await manager.localAllStats).totalTimeListened, 600000);
    await db.customStatement('DROP TRIGGER fail_a');
    expect(await handleStats(second, library: db), isTrue);
    expect(await db.completedOccurrences(course), {b});

    // B's reply can be lost too. Redeliver each event across two cold opens.
    for (var i = 0; i < 2; i++) {
      await db.close();
      await restart();
      db = open();
      expect(await handleStats(first, library: db), isTrue);
      expect(await handleStats(second, library: db), isTrue);
      expect(await db.completedOccurrences(course), {a, b});
      expect(await db.select(db.occurrenceReceipts).get(), hasLength(2));
      final stats = await manager.localAllStats;
      expect(stats.totalTimeListened, 1200000);
      expect(stats.totalTracksCompleted, 2);
      expect(
        stats.audioCompleted!.map((r) => r.id),
        unorderedEquals([a.trackId, b.trackId]),
      );
      expect(stats.completionReceipts, hasLength(2));
      expect(stats.tracksChecked ?? [], isEmpty);
    }
  });

  test(
    'A/B/A delayed receipt, failed row write and cold retry stay independent',
    () async {
      const course = 'yt-playlist-one';
      const a = 'yt-video-a';
      const repeat = (courseId: course, trackId: a, ordinal: 1);
      final db = LibraryDatabase(NativeDatabase.memory());
      final library = LibraryStore(db);
      addTearDown(() async {
        SessionLabelRegistry.clear();
        library.dispose();
        await db.close();
      });
      await library.add(
        LibraryDraft(sourceId: course, kind: LibraryKind.course, title: course),
      );
      await db
          .into(db.youtubePlaylists)
          .insertOnConflictUpdate(
            YoutubePlaylistsCompanion.insert(
              playlistId: 'one',
              title: 'Playlist',
              uploader: '',
              thumbnail: '',
              videoIds: '["a","b","a"]',
              lastCheckedAt: DateTime.utc(2026),
            ),
          );
      final owner = (await db.playlistOwner(course))!;
      final delayed = payload(
        id: PlaylistReceipt(repeat, owner, kind: 'talks').encode(),
      );
      SessionLabelRegistry.remember(a, courseId: 'yt-playlist-later');
      await db.customStatement(
        "CREATE TRIGGER fail_ack BEFORE INSERT ON occurrence_receipts BEGIN SELECT RAISE(ABORT, 'injected'); END",
      );
      expect(await handleStats(delayed, library: db), isFalse);
      expect(await db.completedOccurrences(course), isEmpty);
      await restart();
      await db.customStatement('DROP TRIGGER fail_ack');
      expect(await handleStats(delayed, library: db), isTrue);
      final after = await manager.localAllStats;
      expect(after.totalTimeListened, 600000);
      expect(after.audioCompleted!.single.id, a);
      expect(after.audioCompleted!.single.courseId, course);
      expect(after.audioCompleted!.single.kind, 'talks');
      expect(after.tracksChecked ?? [], isEmpty);
      expect(await db.completedOccurrences(course), {repeat});

      await db.setOccurrenceCompleted(repeat, completed: false);
      expect(await handleStats(delayed, library: db), isTrue);
      expect(await db.completedOccurrences(course), isEmpty);

      // Even the same source and timestamp cannot alias the first and last row.
      for (final track in [a, 'yt-video-b']) {
        final target = PlaylistReceipt((
          courseId: course,
          trackId: track,
          ordinal: 0,
        ), null);
        expect(
          await handleStats(payload(id: target.encode()), library: db),
          isTrue,
        );
      }
      final finished = await manager.localAllStats;
      expect(finished.totalTracksCompleted, 3);
      expect(finished.tracksChecked, unorderedEquals([a, 'yt-video-b']));
      expect(await handleRepeatPlaythrough(delayed), isTrue);
      await restart();
      await manager.initialize();
      final sessions = (await manager.localAllStats).audioCompleted!;
      final replayed = sessions.singleWhere(
        (entry) => entry.playlistTarget == delayed[TypeConstants.trackIdKey],
      );
      expect(replayed.durationMs, 1200000);
      final first = sessions.singleWhere(
        (entry) =>
            entry.id == a && entry.playlistTarget != replayed.playlistTarget,
      );
      expect(first.durationMs, 600000);
      await manager.removeAudioCompleted(first);
      await restart();
      expect(await handleStats(delayed, library: db), isTrue);
      final retained = await manager.localAllStats;
      expect(retained.totalTracksCompleted, 2);
      expect(retained.totalTimeListened, 1800000);
      expect(retained.audioCompleted!, hasLength(2));
      expect(
        retained.audioCompleted!
            .singleWhere((entry) => entry.id == a)
            .playlistTarget,
        replayed.playlistTarget,
      );
      expect(await db.completedOccurrences(course), isEmpty);
    },
  );

  test(
    'captured kind survives a removed playlist and a later same-video start',
    () async {
      const id = 'yt-video-a';
      const course = 'yt-playlist-one';
      addTearDown(SessionLabelRegistry.clear);
      SessionLabelRegistry.remember(id, courseId: course, kind: 'talks');
      expect(
        (await labelSessionCompletion(id, capturedCourse: course)).kind,
        'talks',
      );
      SessionLabelRegistry.remember(
        id,
        courseId: 'yt-playlist-two',
        kind: 'practice',
      );
      expect(
        (await labelSessionCompletion(id, capturedCourse: course)).kind,
        isNull,
      );
      SessionLabelRegistry.clear();
      expect(
        (await labelSessionCompletion(
          id,
          capturedCourse: course,
          capturedKind: 'talks',
        )).kind,
        'talks',
      );
    },
  );

  test(
    'a removed repeat credits time without checking the first copy',
    () async {
      const id = 'yt-video-a';
      final event = payload(id: PlaylistReceipt.creditOnly(id));
      expect(await handleStats(event), isTrue);
      expect(await handleRepeatPlaythrough(event), isTrue);
      await restart();
      expect(await handleStats(event), isTrue);
      final stats = await manager.localAllStats;
      expect(stats.totalTracksCompleted, 1);
      expect(stats.tracksChecked ?? [], isEmpty);
      expect(stats.audioCompleted!.single.id, id);
      expect(stats.audioCompleted!.single.durationMs, 1200000);
    },
  );

  test('a legacy history collision removes only one entry', () async {
    final entry = LocalAudioCompleted(
      id: 'legacy',
      timestamp: now.millisecondsSinceEpoch,
    );
    await manager.initialize();
    await manager.addAudioCompleted(entry, 100000);
    await manager.addAudioCompleted(entry, 100000);
    await manager.removeAudioCompleted(entry);
    await restart();
    await manager.initialize();
    final retained = await manager.localAllStats;
    expect(retained.audioCompleted!, hasLength(1));
    expect(retained.totalTracksCompleted, 1);
    expect(retained.totalTimeListened, 100000);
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
      expect(await handleStats(payload(end: end)), isTrue);
      await restart();
      final stats = await manager.localAllStats;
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

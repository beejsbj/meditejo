import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/providers/player/android_playback_start.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/library/playback_position_tracker.dart';

import '../../helpers/library_fixtures.dart';

class _PositionDb extends LibraryDatabase {
  _PositionDb() : super(NativeDatabase.memory());

  int failingClears = 0;
  Future<void> Function()? beforeFailure;

  @override
  Future<void> clearPosition(String trackId) async {
    if (failingClears > 0) {
      failingClears--;
      await beforeFailure?.call();
      throw StateError('clear failed');
    }
    return super.clearPosition(trackId);
  }
}

class _SlowReadStore extends LibraryStore {
  _SlowReadStore(super.db);

  final reading = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ResumePoint?> resumePoint(String trackId) async {
    final point = await super.resumePoint(trackId);
    if (!reading.isCompleted) {
      reading.complete();
      await release.future;
    }
    return point;
  }
}

void main() {
  late LibraryDatabase db;
  late LibraryStore store;
  late PlaybackPositionTracker tracker;
  var now = DateTime.utc(2026, 10, 1);

  setUp(() async {
    db = memoryLibraryDb();
    now = DateTime.utc(2026, 10, 1);
    store = LibraryStore(db, clock: () => now);
    tracker = PlaybackPositionTracker(
      store,
      parentsOf: (id) async => id == 'lib-track-1' ? ['lib-course-1'] : [],
      ignore: (id) => id == 'timer',
    );
    await store.add(
      const LibraryDraft(
        sourceId: 'lib-course-1',
        kind: LibraryKind.course,
        title: 'C',
      ),
    );
    await store.add(
      const LibraryDraft(
        sourceId: 'other',
        kind: LibraryKind.course,
        title: 'O',
      ),
    );
  });
  tearDown(() => db.close());

  Future<void> play(
    int position, {
    bool playing = true,
    bool done = false,
    int durationMs = 600000,
    String id = 'lib-track-1',
  }) => tracker.onState(
    trackId: id,
    positionMs: position,
    durationMs: durationMs,
    isPlaying: playing,
    isCompleted: done,
  );

  test('Retry waits for a pending seek and respects later clears', () async {
    final lookup = Completer<List<String>>();
    tracker = PlaybackPositionTracker(store, parentsOf: (_) => lookup.future);
    final first = play(1000);
    final seek = play(354000);
    final retry = tracker.retryPosition('lib-track-1', 'file');
    lookup.complete([]);
    await Future.wait([first, seek]);
    expect(await retry, 354000);
    for (final cleared in [2000, 585000]) {
      await play(354000);
      final pause = play(cleared, playing: false);
      expect(await tracker.retryPosition('lib-track-1', 'file'), 0);
      await pause;
    }
    await store.savePosition('lib-track-1', 45000, 600000, fileId: 'other');
    expect(await tracker.retryPosition('lib-track-1', 'file'), 0);
    expect(await tracker.retryPosition('lib-track-1', 'other'), 45000);
  });

  test('Stop waits for a seek before the next native poll', () async {
    const id = 'lib-track-1';
    await play(30000);
    await play(33000, playing: false);
    final reply = Completer<({int positionMs, int durationMs})?>();
    final stop = tracker.onStop(id, '', reply.future);
    final retry = tracker.retryPosition(id, '');
    await play(31000); // Already in transit when Stop was dispatched.
    reply.complete((positionMs: 34700, durationMs: 600000));
    await stop;
    expect(await retry, 34700);
    await play(50000);
    expect(await tracker.retryPosition(id, ''), 34700);
    tracker.beginPlayback();
    await play(45000);
    expect(await tracker.retryPosition(id, ''), 45000);
  });

  test(
    'a terminal event in flight still clears the stopped recording',
    () async {
      const id = 'lib-track-1';
      await play(30000);
      final stop = tracker.onStop(id, '', Future.value(null));
      final end = play(600000, playing: false, done: true);
      await Future.wait([stop, end]);
      expect(await tracker.retryPosition(id, ''), 0);
    },
  );

  test(
    'an unstarted Stop preserves the row and a failed Stop blocks Retry',
    () async {
      const id = 'lib-track-1';
      await store.savePosition(id, 30000, 600000, fileId: 'a');
      await tracker.onStop(id, 'a', Future.value(null));
      expect(await tracker.retryPosition(id, 'a'), 30000);
      tracker.beginPlayback();
      final stop = tracker.onStop(
        id,
        'a',
        Future.error(StateError('lost reply')),
      );
      await expectLater(stop, throwsA(anything));
      await expectLater(tracker.retryPosition(id, 'a'), throwsStateError);
      expect(await tracker.retryPosition(id, 'a'), 30000);
      await store.clearPosition(id);
      tracker.beginPlayback();
      await expectLater(
        tracker.onStop(id, 'a', Future.error(StateError('no sample'))),
        throwsA(anything),
      );
      await expectLater(tracker.retryPosition(id, 'a'), throwsStateError);
      expect(await tracker.retryPosition(id, 'a'), 0);
    },
  );

  test(
    'a failed save cannot authorize an older row or an empty result',
    () async {
      await play(30000);
      await db.customStatement(
        "CREATE TRIGGER reject_save BEFORE INSERT ON playback_positions "
        "BEGIN SELECT RAISE(FAIL, 'save failed'); END",
      );
      for (final id in ['lib-track-1', 'lib-track-2']) {
        await expectLater(play(90000, id: id), throwsA(anything));
        await expectLater(tracker.retryPosition(id, 'a'), throwsStateError);
      }
      await db.customStatement('DROP TRIGGER reject_save');
      await play(90001, id: 'lib-track-2');
      expect(await tracker.retryPosition('lib-track-2', 'a'), 90001);
      // After SQLite recovers, the other pending write can commit too.
      expect(await tracker.retryPosition('lib-track-1', 'a'), 90000);
    },
  );

  test(
    'a clear retries once, then blocks Retry until a successful write',
    () async {
      final flaky = _PositionDb();
      addTearDown(flaky.close);
      store = LibraryStore(flaky);
      tracker = PlaybackPositionTracker(store, parentsOf: (_) async => []);
      await play(30000);
      flaky.failingClears = 1;
      await play(590000, playing: false);
      expect(await tracker.retryPosition('lib-track-1', 'a'), 0);
      await play(60000);
      flaky.failingClears = 2;
      final clear = play(600000, done: true, playing: false);
      final retry = tracker.retryPosition('lib-track-1', 'a');
      await Future.wait([
        expectLater(clear, throwsStateError),
        expectLater(retry, throwsStateError),
      ]);
      expect((await store.resumePoint('lib-track-1'))!.positionMs, 60000);
      expect(await tracker.retryPosition('lib-track-1', 'a'), 0);
      expect(await store.resumePoint('lib-track-1'), isNull);
    },
  );

  test('a late failed clear cannot be replayed over a newer write', () async {
    const id = 'lib-track-1';
    final flaky = _PositionDb();
    addTearDown(flaky.close);
    store = LibraryStore(flaky);
    tracker = PlaybackPositionTracker(store, parentsOf: (_) async => []);
    await play(30000);
    flaky.failingClears = 1;
    flaky.beforeFailure = () =>
        store.savePosition(id, 45000, 600000, fileId: 'b');
    await expectLater(play(590000, playing: false), throwsStateError);
    expect((await store.resumePoint(id))!.positionMs, 45000);
    await expectLater(tracker.retryPosition(id, 'b'), throwsStateError);
    expect(await tracker.retryPosition(id, 'b'), 45000);
  });

  test(
    'a late Stop can recover a seek but never replace a newer play',
    () async {
      const id = 'lib-track-1';
      for (final replaced in [false, true]) {
        tracker.beginPlayback();
        final reply = Completer<({int positionMs, int durationMs})?>();
        await expectLater(
          tracker.onStop(id, '', reply.future),
          throwsA(anything),
        );
        if (replaced) {
          tracker.beginPlayback();
          await play(46000);
        }
        reply.complete((positionMs: 30000, durationMs: 600000));
        await Future<void>.delayed(Duration.zero);
        expect(await tracker.retryPosition(id, ''), replaced ? 46000 : 30000);
      }
    },
  );

  test(
    'a late Stop invalidates recovery until a fresh Resume commits',
    () async {
      const id = 'lib-track-1';
      const duration = 3000000;
      await play(754000, durationMs: duration);
      final reply = Completer<({int positionMs, int durationMs})?>();
      await expectLater(
        tracker.onStop(id, '', reply.future),
        throwsA(anything),
      );
      await expectLater(tracker.readBookmark(id, ''), throwsStateError);
      final recovery = await tracker.readBookmark(id, '');
      expect(recovery.positionMs, 754000);
      expect(tracker.resumeChanged(recovery), isFalse);

      // The service replies while the replacement is loading. Even another
      // completed lookup must not make the captured request valid again.
      reply.complete((positionMs: 1450000, durationMs: duration));
      await Future<void>.delayed(Duration.zero);
      final retry = await tracker.readBookmark(id, '');
      expect(retry.positionMs, 1450000);
      expect(() => tracker.beginPlayback(resume: recovery), throwsStateError);
      await play(recovery.positionMs + 100, durationMs: duration);
      expect((await store.resumePoint(id))!.positionMs, 1450000);

      tracker.beginPlayback(resume: retry);
      await play(retry.positionMs + 100, durationMs: duration);
      expect((await store.resumePoint(id))!.positionMs, 1450100);
    },
  );

  test(
    'a stopped write invalidates zero before saving, but allows Restart',
    () async {
      const id = 'lib-track-1';
      final fresh = await tracker.readBookmark(id, '');
      expect(fresh.positionMs, 0);
      final reply = Completer<({int positionMs, int durationMs})?>();
      final stop = tracker.onStop(id, '', reply.future);
      expect(() => tracker.beginPlayback(resume: fresh), throwsStateError);
      reply.complete((positionMs: 30000, durationMs: 600000));
      await stop;
      tracker.beginPlayback(); // An explicit Restart bypasses Resume.
      expect((await store.resumePoint(id))!.positionMs, 30000);
    },
  );

  test('only accepted playback can retire a late Stop', () async {
    Future<void> check(
      String id, {
      int? during,
      bool accept = false,
      bool cancel = false,
    }) async {
      const duration = 3000000;
      final positions = PlaybackPositionTracker(
        store,
        parentsOf: (_) async => [],
      );
      await store.savePosition(id, 754000, duration, fileId: 'a');
      final stop = Completer<({int positionMs, int durationMs})?>();
      await expectLater(
        positions.onStop(id, 'a', stop.future),
        throwsA(anything),
      );
      await expectLater(positions.readBookmark(id, 'a'), throwsStateError);
      final recovery = await positions.readBookmark(id, 'a');
      expect(recovery.positionMs, 754000);

      var plays = 0;
      var seeks = 0;
      void lateReply() =>
          stop.complete((positionMs: 1450000, durationMs: duration));
      final attempt = AndroidPlaybackStart();
      final start = attempt.run(
        startService: () async {},
        isServiceReady: () async => true,
        configure: () async {},
        beforePlay: () => positions.validateResume(recovery),
        onAccepted: () => positions.beginPlayback(resume: recovery),
        playAudio: () async {
          if (cancel) attempt.cancel();
          if (++plays == during) {
            lateReply();
            await Future<void>.delayed(Duration.zero);
          }
          return accept;
        },
        resume: () async {
          seeks++;
        },
      );
      if (during == null) {
        await start;
        lateReply();
        await Future<void>.delayed(Duration.zero);
        expect(seeks, cancel ? 0 : 1);
        expect(
          await positions.retryPosition(id, 'a'),
          cancel ? 1450000 : 754000,
        );
      } else {
        await expectLater(start, throwsStateError);
        expect(plays, during);
        expect(seeks, 0);
        expect(positions.resumeChanged(recovery), isTrue);
        expect(await positions.retryPosition(id, 'a'), 1450000);
      }
    }

    await Future.wait([
      check('first rejection', during: 1),
      check('all three reject', during: 3),
      check('pending acceptance', during: 1, accept: true),
      check('already accepted', accept: true),
      check('cancelled before acceptance', accept: true, cancel: true),
    ]);
  });

  test('Retry discards a DB read overtaken by a same-file save', () async {
    final slow = _SlowReadStore(db);
    tracker = PlaybackPositionTracker(slow, parentsOf: (_) async => []);
    await play(30000);
    final retry = tracker.retryPosition('lib-track-1', 'a');
    await slow.reading.future;
    await play(354000);
    slow.release.complete();
    expect(await retry, 354000);
  });

  test('saves every few seconds of listening, quietly', () async {
    final before = store.positionsRevision.value;
    await play(1000);
    expect(
      await store.resumePoint('lib-track-1'),
      isNull,
      reason: 'too soon to be worth saving',
    );
    await play(12000);
    expect((await store.resumePoint('lib-track-1'))!.positionMs, 12000);
    await play(14000);
    expect(
      (await store.resumePoint('lib-track-1'))!.positionMs,
      12000,
      reason: 'under the interval since the last save',
    );
    await play(20000);
    expect((await store.resumePoint('lib-track-1'))!.positionMs, 20000);
    expect(
      store.positionsRevision.value,
      before,
      reason: 'lists are not re-read while playing',
    );
  });

  test('pausing saves the exact place and tells lists to re-read', () async {
    await play(30000);
    final before = store.positionsRevision.value;
    await play(33500, playing: false);
    expect((await store.resumePoint('lib-track-1'))!.positionMs, 33500);
    expect(store.positionsRevision.value, greaterThan(before));
  });

  test('finishing forgets the place', () async {
    await play(30000);
    await play(600000, playing: false, done: true);
    expect(await store.resumePoint('lib-track-1'), isNull);
  });

  test(
    'the first play brings the session and its course to the front',
    () async {
      now = DateTime.utc(2026, 10, 5);
      await play(2000);
      final order = (await store.entries()).map((e) => e.sourceId).toList();
      expect(order.first, 'lib-course-1');
      expect(order, ['lib-course-1', 'other']);
    },
  );

  test('the timer and empty states are left alone', () async {
    await play(50000, id: 'timer');
    await play(50000, id: '');
    expect(await db.positionOf('timer'), isNull);
  });

  test('a new session starts fresh', () async {
    await play(50000);
    await play(60000, id: 'lib-track-2');
    await play(1000, id: 'lib-track-2', playing: false);
    expect(
      await store.resumePoint('lib-track-2'),
      isNull,
      reason: '1 s is just an opening',
    );
    expect((await store.resumePoint('lib-track-1'))!.positionMs, 50000);
  });

  test('states that arrive close together are handled in order', () async {
    final playing = play(30000);
    final paused = play(33500, playing: false);
    await Future.wait([playing, paused]);
    expect(
      (await store.resumePoint('lib-track-1'))!.positionMs,
      33500,
      reason: 'the later pause is the last word',
    );
  });
}

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/services/library/library_database.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/library_store.dart';
import 'package:medito/services/library/playback_position_tracker.dart';

import '../../helpers/library_fixtures.dart';

class _SlowStore extends LibraryStore {
  _SlowStore(super.db);

  final writing = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> savePosition(
    String trackId,
    int positionMs,
    int durationMs, {
    String fileId = '',
    bool notify = true,
  }) async {
    if (!writing.isCompleted) {
      writing.complete();
      await release.future;
    }
    await super.savePosition(
      trackId,
      positionMs,
      durationMs,
      fileId: fileId,
      notify: notify,
    );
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
    String id = 'lib-track-1',
  }) => tracker.onState(
    session: PlaybackPositionSession(
      id: id.hashCode,
      trackId: id,
      fileId: '',
      restart: false,
    ),
    playbackId: id.hashCode,
    isRecordingPlaying: playing,
    trackId: id,
    positionMs: position,
    durationMs: 600000,
    isPlaying: playing,
    isCompleted: done,
  );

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

  test(
    'closing saves the last playing tick once and refreshes Resume',
    () async {
      const track = 'lib-track-1';
      final session = PlaybackPositionSession(
        id: track.hashCode,
        trackId: track,
        fileId: '',
        restart: false,
      );
      await play(30000);
      final before = store.positionsRevision.value;
      // Close while the final tick is still queued, without a native pause.
      final finalTick = play(33500);
      await tracker.onStop(session);
      await finalTick;
      expect((await store.resumePoint(track))!.positionMs, 33500);
      expect(store.positionsRevision.value, before + 1);

      await tracker.onStop(session);
      expect(store.positionsRevision.value, before + 1);
    },
  );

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

  group('Restart', () {
    const current = PlaybackPositionSession(
      id: 2,
      trackId: 'lib-track-1',
      fileId: 'file1',
      restart: true,
    );
    Future<void> report(
      int position, {
      PlaybackPositionSession? session = current,
      int playbackId = 2,
      String trackId = 'lib-track-1',
      String fileId = 'file1',
      bool playing = true,
      bool recording = true,
      bool silence = false,
      bool historicalStart = false,
      bool verifiedPausedSeek = false,
      bool completed = false,
    }) => tracker.onState(
      session: session,
      playbackId: playbackId,
      trackId: trackId,
      fileId: fileId,
      positionMs: position,
      durationMs: 3600000,
      isPlaying: playing,
      isRecordingPlaying: recording,
      isPlayingSilence: silence,
      historicalStart: historicalStart,
      verifiedPausedSeek: verifiedPausedSeek,
      isCompleted: completed,
    );

    Future<int?> position() async =>
        (await store.resumePoint(current.trackId))?.positionMs;

    setUp(() async {
      await store.savePosition(
        current.trackId,
        754000,
        3600000,
        fileId: current.fileId,
      );
    });

    test(
      'Resume in silent Extend saves progress and clears at the end',
      () async {
        const resume = PlaybackPositionSession(
          id: 2,
          trackId: 'lib-track-1',
          fileId: 'file1',
          restart: false,
          resume: true,
        );
        await report(820000, session: resume, recording: false, silence: true);
        await report(822000, session: resume, recording: false, silence: true);
        await tracker.onStop(resume);
        expect(await position(), 822000);
        await report(
          3600000,
          session: resume,
          recording: false,
          playing: false,
          completed: true,
        );
        expect(await position(), isNull);
      },
    );

    test(
      'the first matching end completes Resume but silence never proves Restart',
      () async {
        const resume = PlaybackPositionSession(
          id: 3,
          trackId: 'lib-track-1',
          fileId: 'file1',
          restart: false,
          resume: true,
        );
        await report(820000, recording: false, silence: true);
        await report(
          3600000,
          recording: false,
          playing: false,
          completed: true,
        );
        await report(
          3600000,
          session: resume,
          playbackId: 2,
          recording: false,
          playing: false,
          completed: true,
        );
        expect(await position(), 754000);
        await report(
          3600000,
          session: resume,
          playbackId: 3,
          recording: false,
          playing: false,
          completed: true,
        );
        expect(await position(), isNull);
      },
    );

    test('Resume waits for a real start after the seek', () async {
      const resume = PlaybackPositionSession(
        id: 2,
        trackId: 'lib-track-1',
        fileId: 'file1',
        restart: false,
        resume: true,
      );
      final before = store.positionsRevision.value;
      await report(754000, session: resume, recording: false);
      await report(0, session: resume, recording: false);
      await report(0, session: resume, recording: false, playing: false);
      expect(await position(), 754000);
      expect(store.positionsRevision.value, before);

      await report(754350, session: resume);
      await report(755000, session: resume, playing: false);
      await tracker.onStop(resume);
      expect(await position(), 755000);
    });

    test(
      'preserves 12:34 through preparation, countdown and cancellation',
      () async {
        final before = store.positionsRevision.value;
        await report(0, playing: false);
        await report(0, recording: false);
        await tracker.onStop(current);
        await report(0, playing: false, recording: false);
        await report(3600000, playing: false, completed: true);
        await report(0, session: null);
        expect(await position(), 754000);
        expect(store.positionsRevision.value, before);
      },
    );

    test(
      'requires the exact attempt, track and file before replacing a place',
      () async {
        await report(0, playbackId: 1);
        await report(0, trackId: 'different');
        await report(0, fileId: 'different');
        expect(await position(), 754000);
        final before = store.positionsRevision.value;
        await report(350);
        expect(await position(), isNull);
        expect(store.positionsRevision.value, before + 1);
        await report(400);
        await report(15500);
        expect(await position(), 15500);
        expect(store.positionsRevision.value, before + 1);
        await report(15800, playing: false);
        await report(928000, playbackId: 1);
        await report(3600000, playbackId: 1, completed: true);
        expect(await position(), 15800);
        expect((await store.resumePoint(current.trackId))!.fileId, 'file1');
      },
    );

    test(
      'a short recording between countdown and Close replaces 12:34',
      () async {
        await report(0, recording: false);
        await report(0, playing: false, recording: false);
        // The matching native start can arrive after the paused state or
        // between Android polls. Close must queue behind this first sample.
        final started = report(350);
        await tracker.onStop(current);
        await started;
        expect(await position(), isNull);
      },
    );

    test('a verified seek can correct Pause after a real Restart', () async {
      await report(350, historicalStart: true);
      await report(555);
      await report(555, playing: false, recording: false);
      await report(17500, playing: false, recording: false);
      expect(await position(), isNull, reason: 'a seek target is not proof');
      final landing = report(
        17510,
        playing: false,
        recording: false,
        verifiedPausedSeek: true,
      );
      await tracker.onStop(current);
      await landing;
      expect(await position(), 17510);
    });

    test('a seek cannot start, revive or replace a Restart', () async {
      Future<void> landing() => report(
        17510,
        playing: false,
        recording: false,
        verifiedPausedSeek: true,
      );
      await report(0, recording: false);
      await landing();
      expect(await position(), 754000);
      await report(350);
      await report(3600000, playing: false, recording: false, completed: true);
      await landing();
      expect(await position(), isNull);
      const retry = PlaybackPositionSession(
        id: 3,
        trackId: 'lib-track-1',
        fileId: 'file1',
        restart: true,
      );
      await report(18000, session: retry, playbackId: 3);
      await report(19000, session: retry, playbackId: 3);
      await landing();
      await tracker.onStop(retry);
      expect(await position(), 19000);
    });

    test('a delayed start cannot turn a stale pause into a rewind', () async {
      await report(17000, historicalStart: true);
      await report(0, playing: false, recording: false);
      await tracker.onStop(current);
      expect(await position(), 17000);
    });

    test('close uses the last matching tick after a stale callback', () async {
      await report(0);
      await report(30000);
      await report(33500);
      await report(754000, playbackId: 1);
      await tracker.onStop(current);
      expect(await position(), 33500);
    });

    test('keeps progress when the first playing state arrives late', () async {
      await report(17000);
      expect(await position(), 17000);
    });

    test(
      'a delayed previous write cannot overtake a same-file restart',
      () async {
        final slow = _SlowStore(db);
        addTearDown(slow.dispose);
        tracker = PlaybackPositionTracker(slow, parentsOf: (_) async => []);
        const old = PlaybackPositionSession(
          id: 1,
          trackId: 'lib-track-1',
          fileId: 'file1',
          restart: false,
        );
        final previous = report(755000, session: old, playbackId: 1);
        await slow.writing.future;
        final restarted = report(0);
        final progress = report(19000);
        slow.release.complete();
        await Future.wait([previous, restarted, progress]);
        expect(await position(), 19000);
      },
    );
  });
}

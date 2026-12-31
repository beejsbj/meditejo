import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/utils/pending_end_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/stats_preferences_store.dart';

void main() {
  const request = PlaybackRequest(
    trackId: 'track1',
    fileId: 'file1',
    title: 'Sleep',
    description: '',
    coverUrl: '',
    remoteUrl: 'https://example.com/a.mp3',
    duration: 3600000,
    hasBackgroundSound: false,
    guideName: 'None',
  );
  final started = DateTime(2026, 10, 12, 22);
  final finishedMs = started
      .add(const Duration(hours: 1))
      .millisecondsSinceEpoch;

  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    PendingEndScreen.readTerminal = null;
    await PendingEndScreen.clear(prefs);
  });

  for (final throws in [false, true]) {
    test(
      'a transient start failure retains native proof, throws=$throws',
      () async {
        final store = StatsPreferencesStore.install({});
        prefs = await SharedPreferences.getInstance();
        var attempts = 0;
        store.onWrite = (_, _, persist) async {
          if (++attempts != 1) return persist();
          if (throws) throw StateError('first start failed');
          return false;
        };
        await PendingEndScreen.start(prefs, request, null, now: started);
        final id = PendingEndScreen.sessionIdFor(request);
        await prefs.reload();
        final entry = await PendingEndScreen.claimCompleted(
          prefs,
          now: started.add(const Duration(hours: 2)),
          readTerminal: (key) async => key == id ? finishedMs : null,
        );
        expect(entry?.request, request);
        expect(attempts, 2);
        await entry!.presented();
        expect(await PendingEndScreen.claimCompleted(prefs), isNull);
      },
    );
  }

  test(
    'a rejected same-file retry cannot restore the previous Android end',
    () async {
      final store = StatsPreferencesStore.install({});
      prefs = await SharedPreferences.getInstance();
      await PendingEndScreen.start(prefs, request, null, now: started);
      final old = PendingEndScreen.sessionIdFor(request);
      PendingEndScreen.readTerminal = (id) async =>
          id == old ? finishedMs : null;
      var writes = 0;
      store.onWrite = (_, _, _) async {
        writes++;
        return false;
      };
      await PendingEndScreen.start(prefs, request, null, now: started);
      final retry = PendingEndScreen.sessionIdFor(request)!;
      expect(retry, isNot(old));
      expect(writes, 2);
      // The active player still owns its optimistic request.
      PendingEndScreen.readTerminal = (id) async =>
          id == retry ? finishedMs : null;
      final now = started.add(const Duration(hours: 2));
      expect(
        await PendingEndScreen.endedNatively(prefs, retry, now: now),
        isTrue,
      );
      // A fresh engine has only what reached the platform. Even a bookmark
      // saved in the same second as the old end must not be retired by it.
      PendingEndScreen.readTerminal = (id) async =>
          id == old ? finishedMs : null;
      for (var launch = 0; launch < 2; launch++) {
        await prefs.reload();
        expect(await PendingEndScreen.claimCompleted(prefs, now: now), isNull);
      }
    },
  );

  test(
    'a lost start acknowledgement keeps the accepted Android request',
    () async {
      final store = StatsPreferencesStore.install({});
      prefs = await SharedPreferences.getInstance();
      await PendingEndScreen.start(prefs, request, null, now: started);
      PendingEndScreen.readTerminal = (_) async => null;
      store.onWrite = (_, _, persist) async {
        await persist();
        throw StateError('lost acknowledgement');
      };
      await PendingEndScreen.start(prefs, request, null, now: started);
      final id = PendingEndScreen.sessionIdFor(request)!;
      await prefs.reload();
      PendingEndScreen.readTerminal = (key) async =>
          key == id ? finishedMs : null;
      final now = started.add(const Duration(hours: 2));
      final end = await PendingEndScreen.claimCompleted(prefs, now: now);
      expect(end?.current, isTrue);
      await end!.presented();
      await prefs.reload();
      expect(await PendingEndScreen.claimCompleted(prefs, now: now), isNull);
    },
  );

  for (final duringRemove in [false, true]) {
    test(
      'a newer play wins during failed-start cleanup, deleting=$duringRemove',
      () async {
        final store = StatsPreferencesStore.install({});
        prefs = await SharedPreferences.getInstance();
        await PendingEndScreen.start(prefs, request, null, now: started);
        PendingEndScreen.readTerminal = (_) async => null;
        store.onWrite = (_, _, _) async => false;
        final waiting = Completer<void>();
        final release = Completer<void>();
        Future<void> hold() {
          waiting.complete();
          return release.future;
        }

        if (duringRemove) {
          store.onRemove = (_, persist) async {
            await hold();
            await persist();
            throw StateError('lost removal acknowledgement');
          };
        } else {
          store.afterRead = hold;
        }
        final failed = PendingEndScreen.start(
          prefs,
          request,
          null,
          now: started,
        );
        await waiting.future;
        store.onWrite = null;
        store.onRemove = null;
        store.afterRead = null;
        await PendingEndScreen.start(prefs, request, null, now: started);
        final replacement = PendingEndScreen.sessionIdFor(request)!;
        await PendingEndScreen.markCompleted(
          prefs,
          sessionId: replacement,
          trackId: request.trackId,
          fileId: request.fileId,
          timestampMs: finishedMs,
        );
        release.complete();
        await failed;
        await prefs.reload();
        final saved = jsonDecode(prefs.getString(PendingEndScreen.prefsKey)!);
        expect(saved['sessionId'], replacement);
        expect(saved['completedAt'], finishedMs);
      },
    );
  }

  test('late start failure cannot overwrite a replacement', () async {
    final store = StatsPreferencesStore.install({});
    prefs = await SharedPreferences.getInstance();
    final reply = Completer<bool>();
    var attempts = 0;
    store.onWrite = (_, _, persist) =>
        ++attempts == 1 ? reply.future : persist();
    final first = PendingEndScreen.start(prefs, request, null, now: started);
    await PendingEndScreen.start(prefs, request, null, now: started);
    final next = PendingEndScreen.sessionIdFor(request);
    reply.complete(false);
    await first;
    await prefs.reload();
    expect(attempts, 2);
    expect(
      jsonDecode(prefs.getString(PendingEndScreen.prefsKey)!)['sessionId'],
      next,
    );
  });

  test('a completed session is returned once, with its prior stats', () async {
    final prior = LocalAllStats.empty();
    await PendingEndScreen.start(prefs, request, prior, now: started);
    await PendingEndScreen.markCompleted(
      prefs,
      sessionId: PendingEndScreen.sessionIdFor(request),
      trackId: request.trackId,
      fileId: 'file1',
      timestampMs: finishedMs,
    );

    final entry = await PendingEndScreen.claimCompleted(
      prefs,
      now: started.add(const Duration(hours: 8)),
    );
    expect(entry?.request, request);
    expect(entry?.priorStats?.toJson(), prior.toJson());
    expect(entry?.completedAt, DateTime.fromMillisecondsSinceEpoch(finishedMs));
    expect(prefs.getString(PendingEndScreen.prefsKey), isNotNull);
    await entry!.presented();
    expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
    expect(await PendingEndScreen.claimCompleted(prefs), isNull);
  });

  test('a session that never completed is not shown', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    expect(
      await PendingEndScreen.claimCompleted(
        prefs,
        now: started.add(const Duration(minutes: 5)),
      ),
      isNull,
    );
    // Still there for a completion replayed later in this launch.
    expect(prefs.getString(PendingEndScreen.prefsKey), isNotNull);
  });

  test('another file or an older play cannot claim it', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    await PendingEndScreen.markCompleted(
      prefs,
      sessionId: PendingEndScreen.sessionIdFor(request),
      trackId: request.trackId,
      fileId: 'other',
      timestampMs: finishedMs,
    );
    await PendingEndScreen.markCompleted(
      prefs,
      sessionId: 'older-play',
      trackId: request.trackId,
      fileId: 'file1',
      timestampMs: finishedMs,
    );
    expect(
      await PendingEndScreen.claimCompleted(
        prefs,
        now: started.add(const Duration(hours: 2)),
      ),
      isNull,
    );
  });

  const timer = PlaybackRequest(
    trackId: 'timer-600',
    fileId: 'timer-countdown-600000',
    title: 'Timer',
    description: '',
    coverUrl: '',
    remoteUrl: '/timer.wav',
    duration: 600000,
    hasBackgroundSound: false,
  );

  Future<void> endTimer(String id) => PendingEndScreen.markCompleted(
    prefs,
    sessionId: id,
    trackId: timer.trackId,
    fileId: timer.fileId,
    timestampMs: started.add(const Duration(minutes: 4)).millisecondsSinceEpoch,
  );

  for (final throws in [false, true]) {
    test(
      'a failed timer end retries the same marker (throws=$throws)',
      () async {
        final store = StatsPreferencesStore.install({});
        prefs = await SharedPreferences.getInstance();
        await PendingEndScreen.start(prefs, timer, null, now: started);
        final id = PendingEndScreen.sessionIdFor(timer)!;
        final before = PendingEndScreen.completions.value;
        final attempts = <Object>[];
        store.onWrite = (_, value, persist) async {
          attempts.add(value);
          if (attempts.length == 1) {
            if (throws) throw StateError('write failed');
            return false;
          }
          return persist();
        };
        await endTimer(id);
        expect(attempts, hasLength(2));
        expect(attempts.last, attempts.first);
        await endTimer(id);
        expect(attempts, hasLength(2));
        expect(PendingEndScreen.completions.value, before + 1);

        final now = started.add(const Duration(minutes: 5));
        await prefs.reload();
        final entry = await PendingEndScreen.claimCompleted(prefs, now: now);
        expect(entry?.completedAt, started.add(const Duration(minutes: 4)));
        await entry!.presented();
        await prefs.reload();
        expect(await PendingEndScreen.claimCompleted(prefs, now: now), isNull);
      },
    );
  }

  test(
    'unconfirmed cached ends can be retried after storage recovers',
    () async {
      final store = StatsPreferencesStore.install({});
      prefs = await SharedPreferences.getInstance();
      await PendingEndScreen.start(prefs, timer, null, now: started);
      final id = PendingEndScreen.sessionIdFor(timer)!;
      final before = PendingEndScreen.completions.value;
      store.onWrite = (_, _, _) async => false;
      await endTimer(id);
      expect(PendingEndScreen.completions.value, before);
      final now = started.add(const Duration(minutes: 5));
      expect(await PendingEndScreen.claimCompleted(prefs, now: now), isNull);

      final native = await PendingEndScreen.claimCompleted(
        prefs,
        now: now,
        readTerminal: (key) async =>
            key == id ? now.millisecondsSinceEpoch : null,
      );
      expect(native?.completedAt, now);
      native!.release();

      // The preferences cache still contains the rejected marker.
      store.onWrite = null;
      await endTimer(id);
      expect(PendingEndScreen.completions.value, before + 1);
      await prefs.reload();
      expect(await PendingEndScreen.claimCompleted(prefs, now: now), isNotNull);
    },
  );

  for (final replace in [false, true]) {
    test(
      'failed end write during a live claim, replacement=$replace',
      () async {
        final store = StatsPreferencesStore.install({});
        prefs = await SharedPreferences.getInstance();
        await PendingEndScreen.start(prefs, timer, null, now: started);
        final id = PendingEndScreen.sessionIdFor(timer)!;
        final before = PendingEndScreen.completions.value;
        final first = Completer<bool>();
        var writes = 0;
        store.onWrite = (_, _, persist) =>
            ++writes == 1 ? first.future : persist();
        final saving = endTimer(id);
        await endTimer(id);
        expect(writes, 1);
        final live = PendingEndScreen.claimForPlayer(prefs, id)!;
        if (replace) {
          await PendingEndScreen.start(prefs, timer, null, now: started);
        } else {
          await live.presented();
        }
        final expected = prefs.getString(PendingEndScreen.prefsKey);
        first.completeError(StateError('write failed'));
        await saving;
        expect(writes, replace ? 2 : 1);
        expect(PendingEndScreen.completions.value, before);
        await prefs.reload();
        expect(prefs.getString(PendingEndScreen.prefsKey), expected);
      },
    );
  }

  test(
    'an explicit timer end survives clock rewind and two relaunches',
    () async {
      await PendingEndScreen.start(prefs, timer, null, now: started);
      final old = PendingEndScreen.sessionIdFor(timer)!;
      await PendingEndScreen.start(prefs, timer, null, now: started);
      final current = PendingEndScreen.sessionIdFor(timer)!;
      // Four minutes elapsed, but the clock moved back ten minutes.
      final end = started.subtract(const Duration(minutes: 6));
      Future<void> finish(String id) => PendingEndScreen.markCompleted(
        prefs,
        sessionId: id,
        trackId: timer.trackId,
        fileId: timer.fileId,
        timestampMs: end.millisecondsSinceEpoch,
      );
      await finish(old);
      expect(await PendingEndScreen.claimCompleted(prefs, now: end), isNull);
      await finish(current);

      for (var launch = 0; launch < 3; launch++) {
        await prefs.reload();
        final saved = prefs.getString(PendingEndScreen.prefsKey);
        await PendingEndScreen.clear(prefs);
        SharedPreferences.setMockInitialValues({
          PendingEndScreen.prefsKey: ?saved,
        });
        prefs = await SharedPreferences.getInstance();
        final entry = await PendingEndScreen.claimCompleted(
          prefs,
          now: end.add(Duration(minutes: launch + 1)),
        );
        expect(entry?.completedAt, launch == 0 ? end : null);
        await entry?.presented();
      }
    },
  );

  test('a matching Dart end expires from the end, even after rewind', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    final end = started.subtract(const Duration(hours: 2));
    await PendingEndScreen.markCompleted(
      prefs,
      sessionId: PendingEndScreen.sessionIdFor(request),
      trackId: request.trackId,
      fileId: request.fileId,
      timestampMs: end.millisecondsSinceEpoch,
    );
    expect(
      await PendingEndScreen.claimCompleted(
        prefs,
        now: end.add(const Duration(hours: 25)),
      ),
      isNull,
    );
    expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
  });

  test('a stale completion is dropped', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    await PendingEndScreen.markCompleted(
      prefs,
      sessionId: PendingEndScreen.sessionIdFor(request),
      trackId: request.trackId,
      fileId: 'file1',
      timestampMs: finishedMs,
    );
    expect(
      await PendingEndScreen.claimCompleted(
        prefs,
        now: started.add(const Duration(days: 2)),
      ),
      isNull,
    );
    expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
  });

  test('marking completed notifies listeners', () async {
    var notified = 0;
    void listener() => notified++;
    PendingEndScreen.completions.addListener(listener);
    addTearDown(() => PendingEndScreen.completions.removeListener(listener));

    await PendingEndScreen.start(prefs, request, null, now: started);
    await PendingEndScreen.markCompleted(
      prefs,
      sessionId: PendingEndScreen.sessionIdFor(request),
      trackId: request.trackId,
      fileId: 'file1',
      timestampMs: finishedMs,
    );
    expect(notified, 1);
  });

  test('a locked-screen terminal event is read once after restart', () async {
    final prior = LocalAllStats.empty();
    await PendingEndScreen.start(prefs, request, prior, now: started);
    final id = PendingEndScreen.sessionIdFor(request)!;
    final persisted = prefs.getString(PendingEndScreen.prefsKey)!;
    // Only the native evidence and the on-disk Dart record survive.
    await PendingEndScreen.clear(prefs);
    SharedPreferences.setMockInitialValues({
      PendingEndScreen.prefsKey: persisted,
    });
    prefs = await SharedPreferences.getInstance();
    expect(PendingEndScreen.sessionIdFor(request), isNull);
    Future<PendingEndScreenEntry?> take() => PendingEndScreen.claimCompleted(
      prefs,
      now: started.add(const Duration(hours: 2)),
      readTerminal: (session) async => session == id ? finishedMs : null,
    );
    final restored = (await Future.wait([take(), take()])).nonNulls.single;
    expect(restored.completedAt.millisecondsSinceEpoch, finishedMs);
    expect(restored.request, request);
    expect(restored.priorStats?.toJson(), prior.toJson());
    expect(await take(), isNull);
  });

  test('abandoning a claim before its first frame keeps the request', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    final original = prefs.getString(PendingEndScreen.prefsKey)!;
    final now = started.add(const Duration(hours: 2));
    Future<PendingEndScreenEntry?> claim() => PendingEndScreen.claimCompleted(
      prefs,
      now: now,
      readTerminal: (_) async => finishedMs,
    );
    final first = (await claim())!;
    await prefs.reload();
    expect(prefs.getString(PendingEndScreen.prefsKey), original);
    expect(await claim(), isNull);
    first.release();
    final retry = (await claim())!;
    await first.presented();
    expect(retry.current, isTrue);
    await retry.presented();
    await prefs.reload();
    expect(await claim(), isNull);
  });

  test('a player replacing a claim owns the next same-file record', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    final first = (await PendingEndScreen.claimCompleted(
      prefs,
      now: started.add(const Duration(hours: 2)),
      readTerminal: (_) async => finishedMs,
    ))!;
    PendingEndScreen.playerMounted();
    addTearDown(PendingEndScreen.playerUnmounted);
    expect(first.current, isFalse);
    await PendingEndScreen.start(prefs, request, null, now: started);
    final replacement = prefs.getString(PendingEndScreen.prefsKey);
    await first.presented();
    await prefs.reload();
    expect(prefs.getString(PendingEndScreen.prefsKey), replacement);
  });

  for (final replace in [false, true]) {
    test(
      'failed presentation acknowledgement with replacement=$replace',
      () async {
        final store = StatsPreferencesStore.install({});
        prefs = await SharedPreferences.getInstance();
        await PendingEndScreen.start(prefs, request, null, now: started);
        final pending = (await PendingEndScreen.claimCompleted(
          prefs,
          now: started.add(const Duration(hours: 2)),
          readTerminal: (_) async => finishedMs,
        ))!;
        final first = Completer<bool>();
        var attempts = 0;
        store.onRemove = (key, persist) =>
            ++attempts == 1 ? first.future : persist();
        final ack = pending.presented();
        expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
        if (replace) {
          await PendingEndScreen.start(prefs, request, null, now: started);
        }
        final replacement = prefs.getString(PendingEndScreen.prefsKey);
        first.complete(false);
        await ack;
        expect(attempts, replace ? 1 : 2);
        await prefs.reload();
        expect(prefs.getString(PendingEndScreen.prefsKey), replacement);
      },
    );
  }

  test('a live terminal reply is valid only for the same session', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    final id = PendingEndScreen.sessionIdFor(request)!;
    final now = started.add(const Duration(hours: 2));
    final reply = Completer<int?>();
    PendingEndScreen.readTerminal = (key) => reply.future;
    final pending = PendingEndScreen.endedNatively(prefs, id, now: now);
    await PendingEndScreen.start(prefs, request, null, now: started);
    reply.complete(finishedMs);
    expect(await pending, isFalse);
    final next = PendingEndScreen.sessionIdFor(request)!;
    PendingEndScreen.readTerminal = (key) async => key == next ? 0 : null;
    expect(
      await PendingEndScreen.endedNatively(prefs, next, now: now),
      isFalse,
    );
    PendingEndScreen.readTerminal = (key) async =>
        key == next ? finishedMs : null;
    expect(await PendingEndScreen.endedNatively(prefs, next, now: now), isTrue);
  });

  test('live and Home recovery age the same end after clock rewind', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    final id = PendingEndScreen.sessionIdFor(request)!;
    final end = started.subtract(const Duration(hours: 2));
    PendingEndScreen.readTerminal = (key) async =>
        key == id ? end.millisecondsSinceEpoch : null;
    final cutoff = end.add(PendingEndScreen.maxAge);
    expect(
      await PendingEndScreen.endedNatively(prefs, id, now: cutoff),
      isTrue,
    );
    final restored = await PendingEndScreen.claimCompleted(prefs, now: cutoff);
    expect(restored?.completedAt, end);
    restored!.release();
    // The recorded start is still less than 24 hours ago. The end is stale.
    final expired = cutoff.add(const Duration(milliseconds: 1));
    expect(
      await PendingEndScreen.endedNatively(prefs, id, now: expired),
      isFalse,
    );
    expect(await PendingEndScreen.claimCompleted(prefs, now: expired), isNull);
    expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
  });

  for (final shown in [false, true]) {
    test(
      'restart from the live transition with a foreground frame=$shown',
      () async {
        await PendingEndScreen.start(prefs, request, null, now: started);
        final id = PendingEndScreen.sessionIdFor(request)!;
        PendingEndScreen.playerMounted();
        final claim = PendingEndScreen.claimForPlayer(prefs, id)!;
        expect(PendingEndScreen.claimForPlayer(prefs, id), isNull);
        if (shown) await claim.presented();

        // Snapshot the backing store before outgoing PlayerView.dispose.
        await prefs.reload();
        expect(PendingEndScreen.hasLivePlayer, isTrue);
        final saved = prefs.getString(PendingEndScreen.prefsKey);
        PendingEndScreen.playerUnmounted();
        await PendingEndScreen.clear(prefs);
        SharedPreferences.setMockInitialValues({
          PendingEndScreen.prefsKey: ?saved,
        });
        prefs = await SharedPreferences.getInstance();
        Future<PendingEndScreenEntry?> restore() =>
            PendingEndScreen.claimCompleted(
              prefs,
              now: started.add(const Duration(hours: 2)),
              readTerminal: (key) async => key == id ? finishedMs : null,
            );
        final restored = await restore();
        expect(restored?.request, shown ? isNull : request);
        await restored?.presented();
        await prefs.reload();
        expect(await restore(), isNull);
      },
    );
  }

  test(
    'a live claim survives disposal and yields to a same-file retry',
    () async {
      PendingEndScreen.playerMounted();
      await PendingEndScreen.start(prefs, request, null, now: started);
      final first = PendingEndScreen.sessionIdFor(request)!;
      final old = PendingEndScreen.claimForPlayer(prefs, first)!;
      PendingEndScreen.playerUnmounted();
      expect(old.current, isTrue);
      expect(
        await PendingEndScreen.claimCompleted(
          prefs,
          now: started.add(const Duration(hours: 2)),
          readTerminal: (_) async => finishedMs,
        ),
        isNull,
      );

      await PendingEndScreen.start(prefs, request, null, now: started);
      final replacement = PendingEndScreen.sessionIdFor(request)!;
      expect(PendingEndScreen.claimForPlayer(prefs, first), isNull);
      final next = PendingEndScreen.claimForPlayer(prefs, replacement)!;
      await old.presented();
      old.release();
      await prefs.reload();
      expect(next.current, isTrue);
      expect(PendingEndScreen.ownsSession(replacement), isTrue);
      await next.presented();
      expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
    },
  );

  test('a late end can win before the first foreground read returns', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    final now = started.add(const Duration(hours: 2));
    final reply = Completer<int?>();
    final first = PendingEndScreen.claimCompleted(
      prefs,
      now: now,
      readTerminal: (_) => reply.future,
    );
    final late = (await PendingEndScreen.claimCompleted(
      prefs,
      now: now,
      readTerminal: (_) async => finishedMs,
    ))!;
    reply.complete(null);
    expect(await first, isNull);
    expect(late.current, isTrue);
    await late.presented();
    expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
  });

  test('a delayed terminal reply cannot consume a same-file retry', () async {
    await PendingEndScreen.start(prefs, request, null, now: started);
    final first = PendingEndScreen.sessionIdFor(request)!;
    final reply = Completer<int?>();
    final now = started.add(const Duration(hours: 2));
    final pending = PendingEndScreen.claimCompleted(
      prefs,
      now: now,
      readTerminal: (_) => reply.future,
    );
    await PendingEndScreen.start(prefs, request, null, now: started);
    final second = PendingEndScreen.sessionIdFor(request)!;
    expect(second, isNot(first));
    reply.complete(finishedMs);
    expect(await pending, isNull);
    expect(
      await PendingEndScreen.claimCompleted(
        prefs,
        now: now,
        readTerminal: (id) async => id == first ? finishedMs : null,
      ),
      isNull,
    );
    expect(PendingEndScreen.sessionIdFor(request), second);
    expect(
      await PendingEndScreen.claimCompleted(
        prefs,
        now: now,
        readTerminal: (id) async => id == second ? finishedMs : null,
      ),
      isNotNull,
    );
  });

  for (final marker in [finishedMs, null]) {
    test(
      'retry a failed lookup after the start expires, marker=$marker',
      () async {
        await PendingEndScreen.start(prefs, request, null, now: started);
        final id = PendingEndScreen.sessionIdFor(request)!;
        final now = started.add(const Duration(hours: 24, minutes: 1));
        expect(
          await PendingEndScreen.claimCompleted(
            prefs,
            now: now,
            readTerminal: (_) async => throw StateError('service unavailable'),
          ),
          isNull,
        );
        await prefs.reload();
        expect(prefs.getString(PendingEndScreen.prefsKey), isNotNull);

        Future<PendingEndScreenEntry?> retry(DateTime at) =>
            PendingEndScreen.claimCompleted(
              prefs,
              now: at,
              readTerminal: (key) async => key == id ? marker : null,
            );
        final entry = await retry(now);
        expect(entry?.completedAt.millisecondsSinceEpoch, marker);
        entry?.release();
        if (marker != null) {
          expect(await retry(started.add(const Duration(days: 2))), isNull);
        } else {
          // A missing hint can mean the Android service is still playing.
          final late = started.add(const Duration(hours: 25));
          final ended = await PendingEndScreen.claimCompleted(
            prefs,
            now: late,
            readTerminal: (key) async =>
                key == id ? late.millisecondsSinceEpoch : null,
          );
          expect(ended?.request, request);
          await ended!.presented();
        }
        await prefs.reload();
        expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
      },
    );
  }

  test('a pre-upgrade 91% credit cannot restore an end screen', () async {
    final legacy = jsonEncode({
      'request': request.toJson(),
      'priorStats': LocalAllStats.empty().toJson(),
      'startedAt': started.millisecondsSinceEpoch,
      'completedAt':
          started.millisecondsSinceEpoch + request.duration * 91 ~/ 100,
    });
    final store = StatsPreferencesStore.install({
      PendingEndScreen.prefsKey: legacy,
    });
    prefs = await SharedPreferences.getInstance();
    Future<PendingEndScreenEntry?> restore() => PendingEndScreen.claimCompleted(
      prefs,
      now: started.add(const Duration(hours: 2)),
    );

    // Even if cleanup fails, the old marker cannot prove playback ended.
    store.onRemove = (_, _) async => false;
    expect(await restore(), isNull);
    await prefs.reload();
    expect(prefs.getString(PendingEndScreen.prefsKey), legacy);
    store.onRemove = null;
    expect(await restore(), isNull);
    await prefs.reload();
    expect(prefs.getString(PendingEndScreen.prefsKey), isNull);
  });
}

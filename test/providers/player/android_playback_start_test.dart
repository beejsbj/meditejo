import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:medito/exceptions/app_error.dart';
import 'package:medito/providers/player/android_playback_start.dart';

class _Engine {
  final calls = <String>[];
  _Engine({Duration Function()? elapsed})
    : start = AndroidPlaybackStart(elapsed: elapsed);

  final AndroidPlaybackStart start;

  Future<void> run({
    Future<void> Function()? startService,
    Future<bool> Function()? ready,
    Future<void> Function()? configure,
    Future<bool> Function()? play,
    Future<bool> Function()? resumeReady,
    Future<void> Function()? resume,
  }) => start.run(
    startService: () async {
      calls.add('service');
      await startService?.call();
    },
    isServiceReady: () async {
      calls.add('ready');
      return await ready?.call() ?? true;
    },
    configure: () async {
      calls.add('configure');
      await configure?.call();
    },
    playAudio: () async {
      calls.add('play');
      return await play?.call() ?? true;
    },
    resumeReady: resumeReady,
    resume: () async {
      calls.add('resume');
      await resume?.call();
    },
  );
}

void main() {
  const budget = AndroidPlaybackStart.budget;
  const success = ['service', 'ready', 'configure', 'play', 'resume'];

  testWidgets('Resume waits for a seekable length inside the deadline', (
    tester,
  ) async {
    final engine = _Engine();
    var available = false;
    final run = engine.run(resumeReady: () async => available);
    await tester.pump();
    expect(engine.calls, success.take(4));
    available = true;
    await tester.pump(const Duration(milliseconds: 250));
    await run;
    expect(engine.calls, success);
  });

  testWidgets('unknown length times out without accepting Resume', (
    tester,
  ) async {
    final engine = _Engine();
    final failed = expectLater(
      engine.run(resumeReady: () async => false),
      throwsA(isA<TimeoutError>()),
    );
    await tester.pump();
    await tester.pump(budget);
    await failed;
    expect(engine.calls, success.take(4));
    expect(engine.start.active, isFalse);
  });

  testWidgets('a warm service needs no initial sleep', (tester) async {
    final engine = _Engine();
    await engine.run();
    expect(engine.calls, success);
  });

  testWidgets('slow readiness can still succeed inside the budget', (
    tester,
  ) async {
    final engine = _Engine();
    final ready = Completer<bool>();
    var checks = 0;
    final started = engine.run(
      ready: () async => ++checks < 3 ? false : await ready.future,
    );
    await tester.pump();
    await tester.pump(budget - const Duration(milliseconds: 100));
    expect(engine.calls, ['service', 'ready', 'ready', 'ready']);
    ready.complete(true);
    await tester.pump();
    await started;
    expect(engine.calls, ['service', 'ready', 'ready', ...success.skip(1)]);
  });

  for (final step in ['backoff', 'play', 'resume']) {
    testWidgets('an overdue $step cannot beat the queued timeout', (
      tester,
    ) async {
      var elapsed = Duration.zero;
      final engine = _Engine(elapsed: () => elapsed);
      final failed = expectLater(
        engine.run(
          play: () async {
            if (step == 'play') elapsed = budget;
            return step != 'backoff';
          },
          resume: () async {
            elapsed = budget;
          },
        ),
        throwsA(isA<TimeoutError>()),
      );
      await tester.pump();
      if (step == 'backoff') {
        elapsed = budget + const Duration(seconds: 1);
        await tester.pump(const Duration(milliseconds: 300));
      }
      await failed;
      expect(engine.calls, step == 'resume' ? success : success.take(4));
      expect(engine.start.active, isFalse);
      await engine.start.cancelled;
    });
  }

  testWidgets('never ready stops polling and never tries playback', (
    tester,
  ) async {
    final engine = _Engine();
    final failed = expectLater(
      engine.run(ready: () async => false),
      throwsA(isA<TimeoutError>()),
    );
    await tester.pump();
    await tester.pump(budget);
    await failed;
    expect(engine.calls.skip(1), everyElement('ready'));
    final count = engine.calls.length;
    await tester.pump(budget);
    expect(engine.calls.length, count);
  });

  for (final step in success) {
    testWidgets('a pending $step shares the deadline and cannot resume late', (
      tester,
    ) async {
      final engine = _Engine();
      final blocked = Completer<bool>();
      final failed = expectLater(
        engine.run(
          startService: () async {
            if (step == 'service') {
              await blocked.future;
            } else {
              await Future<void>.delayed(const Duration(seconds: 3));
            }
          },
          ready: step == 'ready' ? () => blocked.future : null,
          configure: step == 'configure' ? () => blocked.future : null,
          play: step == 'play' ? () => blocked.future : null,
          resume: step == 'resume' ? () => blocked.future : null,
        ),
        throwsA(isA<TimeoutError>()),
      );
      await tester.pump();
      await tester.pump(budget);
      await failed;
      blocked.complete(true);
      await tester.pump(budget);
      expect(engine.calls, success.take(success.indexOf(step) + 1));
    });
  }

  testWidgets('service and readiness errors reach the caller', (tester) async {
    final error = StateError('channel unavailable');
    final service = _Engine();
    await expectLater(
      service.run(startService: () => throw error),
      throwsA(same(error)),
    );
    expect(service.calls, ['service']);
    final readiness = _Engine();
    await expectLater(
      readiness.run(ready: () => throw error),
      throwsA(same(error)),
    );
    expect(readiness.calls, ['service', 'ready']);
  });

  for (final throws in [false, true]) {
    testWidgets('playAudio ${throws ? 'throw' : 'false'} exhausts retries', (
      tester,
    ) async {
      final engine = _Engine();
      final error = StateError('channel unavailable');
      final failed = expectLater(
        engine.run(
          play: () async {
            if (throws) throw error;
            return false;
          },
        ),
        throwsA(throws ? same(error) : isA<StateError>()),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await failed;
      expect(engine.calls, [
        'service',
        'ready',
        'configure',
        'play',
        'play',
        'play',
      ]);
    });
  }

  testWidgets('a transient rejection retries before resuming once', (
    tester,
  ) async {
    final engine = _Engine();
    var attempts = 0;
    final playing = engine.run(play: () async => ++attempts == 2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await playing;
    expect(engine.calls, [
      'service',
      'ready',
      'configure',
      'play',
      'play',
      'resume',
    ]);
  });

  testWidgets('replacement cancels a pending call and ignores a late error', (
    tester,
  ) async {
    final first = _Engine();
    final pending = Completer<bool>();
    final previous = first.run(ready: () => pending.future);
    await tester.pump();
    first.start.cancel();
    await tester.pump();
    await previous;
    final replacement = _Engine();
    await replacement.run();
    pending.completeError(StateError('old service'));
    await tester.pump(budget);
    expect(first.calls, ['service', 'ready']);
    expect(replacement.calls, success);
  });

  testWidgets('stop during backoff prevents the next native attempt', (
    tester,
  ) async {
    final engine = _Engine();
    final started = engine.run(play: () async => false);
    await tester.pump();
    engine.start.cancel();
    await tester.pump();
    await started;
    await tester.pump(budget);
    expect(engine.calls, success.take(4));
  });
}

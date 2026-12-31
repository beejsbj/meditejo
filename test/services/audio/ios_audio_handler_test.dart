import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:medito/services/audio/ios_recording_source.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/providers/background_sounds/background_sounds_notifier.dart';
import 'package:medito/providers/player/audio_state_provider.dart';
import 'package:medito/providers/player/player_provider.dart'
    show iosAudioHandler;
import 'package:medito/providers/player/ios_audio_handler.dart';
import 'package:medito/services/audio/ios_session_bells.dart';
import 'package:medito/src/audio_pigeon.g.dart' as pigeon;
import 'package:mocktail/mocktail.dart';

class _Player extends Mock implements AudioPlayer {}

class _Bells extends Mock implements IosSessionBells {}

// Keep native session setup out of the source-selection regression test.
class _Handler extends IosAudioHandler {
  _Handler(AudioPlayer player) : super(player: player);

  final IosSessionBells _bells = _Bells();

  @override
  IosSessionBells get sessionBells => _bells;

  @override
  Future<void> ensureInitialized() async {}
}

/// The same handler with Swift cues, as on an iPhone.
class _NativeHandler extends _Handler {
  _NativeHandler(super.player);

  @override
  bool get usesNativeCues => true;
}

const _cueChannel = MethodChannel('meditejo/cues');

const _guided = PlaybackRequest(
  trackId: 'lib-talk',
  fileId: 'file',
  title: 'A talk',
  description: '',
  coverUrl: '',
  remoteUrl: 'https://source.example/talk.mp3',
  duration: 3600000,
  hasBackgroundSound: false,
);

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// A call from Swift to Dart on the cue channel.
Future<void> _fromSwift(String method, [Object? arguments]) =>
    _messenger.handlePlatformMessage(
      _cueChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall(method, arguments),
      ),
      (_) {},
    );

/// Records what Dart asks of Swift; [answers] stands in for its replies.
List<MethodCall> _mockSwift([Map<String, Object?> answers = const {}]) {
  final calls = <MethodCall>[];
  _messenger.setMockMethodCallHandler(_cueChannel, (call) async {
    calls.add(call);
    return answers[call.method];
  });
  for (final name in [
    'com.ryanheise.audio_session',
    'com.ryanheise.av_audio_session',
  ]) {
    _messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
  }
  addTearDown(() => _messenger.setMockMethodCallHandler(_cueChannel, null));
  return calls;
}

_Player _endedPlayer() {
  final player = _Player();
  when(() => player.duration).thenReturn(const Duration(hours: 1));
  when(() => player.playing).thenReturn(false);
  when(() => player.processingState).thenReturn(ProcessingState.completed);
  return player;
}

/// A handler with its real listeners, on a player whose streams the test drives.
class _WiredHandler extends IosAudioHandler {
  _WiredHandler(AudioPlayer player) : super(player: player);

  final IosSessionBells _bells = _Bells();

  @override
  IosSessionBells get sessionBells => _bells;

  @override
  bool get usesNativeCues => true;

  int sessions = 0;
  int repeats = 0;

  @override
  Future<void> recordSessionCompletion() async => sessions++;

  @override
  Future<void> recordRepeatPlaythrough() async => repeats++;
}

class _Streams {
  final position = StreamController<Duration>.broadcast();
  final playerState = StreamController<PlayerState>.broadcast();
  final processing = StreamController<ProcessingState>.broadcast();
  final discontinuity = StreamController<PositionDiscontinuity>.broadcast();

  _Player player() {
    final player = _endedPlayer();
    when(() => player.positionStream).thenAnswer((_) => position.stream);
    when(() => player.playerStateStream).thenAnswer((_) => playerState.stream);
    when(
      () => player.processingStateStream,
    ).thenAnswer((_) => processing.stream);
    when(
      () => player.positionDiscontinuityStream,
    ).thenAnswer((_) => discontinuity.stream);
    when(
      () => player.playbackEventStream,
    ).thenAnswer((_) => const Stream.empty());
    when(() => player.speedStream).thenAnswer((_) => const Stream.empty());
    when(
      () => player.bufferedPositionStream,
    ).thenAnswer((_) => const Stream.empty());
    when(() => player.durationStream).thenAnswer((_) => const Stream.empty());
    when(() => player.position).thenReturn(const Duration(hours: 1));
    when(() => player.speed).thenReturn(1);
    when(
      () => player.playerState,
    ).thenReturn(PlayerState(true, ProcessingState.completed));
    when(() => player.pause()).thenAnswer((_) async {});
    when(() => player.play()).thenAnswer((_) async {});
    return player;
  }

  /// Repeat forever wrapping back to the start of the same item.
  void loop() {
    final event = PlaybackEvent(
      processingState: ProcessingState.ready,
      duration: const Duration(hours: 1),
    );
    discontinuity.add(
      PositionDiscontinuity(
        PositionDiscontinuityReason.autoAdvance,
        event,
        event,
      ),
    );
  }

  void seek() => discontinuity.add(
    PositionDiscontinuity(
      PositionDiscontinuityReason.seek,
      PlaybackEvent(),
      PlaybackEvent(),
    ),
  );
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('an interruption during the extension', () {
    late List<MethodCall> calls;
    late _WiredHandler handler;

    setUp(() async {
      calls = _mockSwift();
      final streams = _Streams();
      handler = _WiredHandler(streams.player());
      await handler.ensureInitialized();
      await handler.configureCues(const CueSettings(extendMinutes: 5), _guided);
      streams.processing.add(ProcessingState.completed);
      await _settle();
      calls.clear();
    });

    // Ends the extension so its clock reader stops with the test.
    tearDown(
      () =>
          _fromSwift('sessionEnded', {'extensionFinished': false, 'tailMs': 0}),
    );

    List<Object?> held() => [
      for (final call in calls)
        if (call.method == 'setHeld') (call.arguments as Map)['held'],
    ];

    test('holds it and resumes only when the interruption ends', () async {
      handler.handleInterruption(
        AudioInterruptionEvent(true, AudioInterruptionType.pause),
      );
      await _settle();
      expect(held(), [true]);

      handler.handleInterruption(
        AudioInterruptionEvent(false, AudioInterruptionType.pause),
      );
      await _settle();
      expect(held(), [true, false]);
    });

    test('stays held when iOS does not ask to resume', () async {
      handler.handleInterruption(
        AudioInterruptionEvent(true, AudioInterruptionType.unknown),
      );
      handler.handleInterruption(
        AudioInterruptionEvent(false, AudioInterruptionType.unknown),
      );
      await _settle();
      expect(held(), [true]);
    });

    test('unplugging headphones holds it until the listener plays', () async {
      handler.handleBecomingNoisy();
      await _settle();
      expect(held(), [true]);
      handler.handleInterruption(
        AudioInterruptionEvent(false, AudioInterruptionType.pause),
      );
      await _settle();
      expect(held(), [true]);
    });
  });

  test(
    'the extension clock carries the ambient fade to the true end',
    () async {
      final calls = _mockSwift({
        'state': {'phase': 'extension', 'extensionRemainingMs': 8000},
      });
      final streams = _Streams();
      final handler = _WiredHandler(streams.player());
      await handler.ensureInitialized();
      await handler.configureCues(const CueSettings(extendMinutes: 1), _guided);
      final remaining = handler.extensionRemainingStream.first;
      // The ambient notifier follows this handler's fade, as on an iPhone.
      iosAudioHandler = handler;
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ambient = container.read(backgroundSoundsNotifierProvider.notifier);
      ambient.followIosFade();
      await iosBackgroundPlayer.setVolume(ambient.scaledVolume(50));

      streams.processing.add(ProcessingState.completed);
      expect(await remaining, 8000);
      await _settle();
      expect(handler.extending, isTrue);
      // Eight seconds from the true end, past the voice's end: fading, at 40%.
      expect(
        iosBackgroundPlayer.volume,
        closeTo(ambient.scaledVolume(40), 1e-9),
      );

      await _fromSwift('sessionEnded', {
        'extensionFinished': true,
        'tailMs': 0,
      });
      expect(handler.extending, isFalse);
      final polls = calls.where((c) => c.method == 'state').length;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        calls.where((c) => c.method == 'state').length,
        polls,
        reason: 'the clock is read only while the extension runs',
      );
    },
  );

  test('Swift hears of state changes, not every position tick', () async {
    final calls = _mockSwift({'sampleListening': false});
    final streams = _Streams();
    final player = streams.player();
    when(() => player.setSpeed(any())).thenAnswer((_) async {});
    final handler = _WiredHandler(player);
    await handler.ensureInitialized();
    await handler.configureCues(const CueSettings(), _guided);
    await handler.play();
    await _settle();
    calls.clear();
    int count(String method) => calls.where((c) => c.method == method).length;

    // Five position ticks within a second: one listening sample, no transport.
    for (var i = 1; i <= 5; i++) {
      streams.position.add(Duration(milliseconds: 200 * i));
      await _settle();
    }
    expect(count('transport'), 0);
    expect(count('sampleListening'), 1);

    // A state change, a seek and a speed change each go to Swift.
    streams.playerState.add(PlayerState(false, ProcessingState.ready));
    await _settle();
    streams.seek();
    await _settle();
    await handler.setSpeed(1.5);
    await _settle();
    expect(count('transport'), 3);
  });

  test(
    'a completion records the real time playback took at its speed',
    () async {
      _mockSwift({'sampleListening': false});
      final streams = _Streams();
      final player = streams.player();
      when(() => player.playing).thenReturn(true);
      when(() => player.processingState).thenReturn(ProcessingState.ready);
      when(() => player.speed).thenReturn(2);
      final handler = _WiredHandler(player);
      await handler.ensureInitialized();

      // Ten minutes of the hour-long talk at 2x, a position tick each second.
      for (var ms = 0; ms <= 600000; ms += 2000) {
        streams.position.add(Duration(milliseconds: ms));
        await _settle();
      }
      expect(handler.completionRealDurationMs, 1800000);

      // Paused: ticks add nothing.
      when(() => player.playing).thenReturn(false);
      streams.position.add(const Duration(milliseconds: 602000));
      await _settle();
      expect(handler.completionRealDurationMs, 1800000);
    },
  );

  group('real time cannot be made up', () {
    const timer = PlaybackRequest(
      trackId: 'timer-1200',
      fileId: 'timer-1200',
      title: 'Timer',
      description: '',
      coverUrl: '',
      remoteUrl: 'asset:///timer.mp3',
      duration: 1200000,
      hasBackgroundSound: false,
    );

    late _Streams streams;
    late _Player player;

    setUp(() {
      _mockSwift({'sampleListening': false});
      streams = _Streams();
      player = streams.player();
      when(() => player.playing).thenReturn(true);
      when(() => player.processingState).thenReturn(ProcessingState.ready);
      // A speed a timer never plays at: it must not leak into its time.
      when(() => player.speed).thenReturn(2);
      when(() => player.duration).thenReturn(const Duration(minutes: 20));
    });

    test('a timer that never started is its length', () async {
      final handler = _WiredHandler(player);
      await handler.ensureInitialized();
      await handler.configureCues(const CueSettings(), timer);
      expect(handler.completionRealDurationMs, 1200000);
    });

    test('a timer that played is its length too', () async {
      final handler = _WiredHandler(player);
      await handler.ensureInitialized();
      await handler.configureCues(const CueSettings(), timer);
      for (var ms = 0; ms <= 60000; ms += 2000) {
        streams.position.add(Duration(milliseconds: ms));
        await _settle();
      }
      expect(handler.completionRealDurationMs, 1200000);
    });

    test('a timer\'s countdown is sitting time too', () async {
      _mockSwift({'sampleListening': false, 'begin': 10000});
      final handler = _WiredHandler(player);
      await handler.ensureInitialized();
      await handler.configureCues(
        const CueSettings(countdownSeconds: 10, extendMinutes: 5),
        timer,
      );
      // Not before it has begun, and a timer has no Extend.
      expect(handler.completionRealDurationMs, 1200000);
      await handler.play();
      expect(handler.completionRealDurationMs, 1210000);
    });

    test('Extend, the ending bell\'s silence and the countdown count once, '
        'beside the recording at its speed', () async {
      _mockSwift({'sampleListening': false, 'begin': 5000});
      when(() => player.duration).thenReturn(const Duration(hours: 1));
      final handler = _WiredHandler(player);
      await handler.ensureInitialized();
      await handler.configureCues(
        const CueSettings(
          countdownSeconds: 5,
          extendMinutes: 10,
          endSilenceMinutes: 2,
        ),
        _guided,
      );
      await handler.play();
      // The hour at 2x is 30 minutes; 12 of silence and 5 s are added whole.
      expect(handler.completionRealDurationMs, 1800000 + 720000 + 5000);
      // Once a completion has carried them, a repeat adds none.
      handler.markAddedRealCounted();
      expect(handler.completionRealDurationMs, 1800000);
      // The next session starts fresh.
      await handler.configureCues(
        const CueSettings(extendMinutes: 10),
        _guided,
      );
      expect(handler.completionRealDurationMs, 1800000 + 600000);
    });

    test('no length, or an empty one, records none', () async {
      final handler = _WiredHandler(player);
      await handler.ensureInitialized();
      when(() => player.duration).thenReturn(null);
      expect(handler.completionRealDurationMs, isNull);
      when(() => player.duration).thenReturn(Duration.zero);
      expect(handler.completionRealDurationMs, isNull);
    });
  });

  group('repeat play-throughs follow the 90% rule', () {
    late Map<String, Object?> swift;
    late _Streams streams;
    late _WiredHandler handler;

    setUp(() async {
      swift = {'sampleListening': false};
      _mockSwift(swift);
      streams = _Streams();
      final player = streams.player();
      for (final mode in LoopMode.values) {
        when(() => player.setLoopMode(mode)).thenAnswer((_) async {});
      }
      when(() => player.seek(Duration.zero)).thenAnswer((_) async {});
      handler = _WiredHandler(player);
      await handler.ensureInitialized();
      await handler.configureCues(const CueSettings(), _guided);
      await handler.play();
      await _settle();
    });

    Future<void> heardNinetyPercent() async {
      swift['sampleListening'] = true;
      streams.playerState.add(PlayerState(true, ProcessingState.ready));
      await _settle();
    }

    test(
      'repeat once: a session earned in pass two is not also a repeat',
      () async {
        await handler.setCustomRepeatMode(pigeon.RepeatMode.once);
        // Pass one: seeked to the middle, then heard to its end (50%).
        streams.processing.add(ProcessingState.completed);
        await _settle();
        expect((handler.sessions, handler.repeats), (0, 0));

        // Pass two: 90% is reached part-way and recorded as the session.
        await heardNinetyPercent();
        expect((handler.sessions, handler.repeats), (1, 0));

        // Its end is the session's own end, not another repeat.
        streams.processing.add(ProcessingState.completed);
        await _settle();
        await _fromSwift('sessionEnded', {
          'extensionFinished': false,
          'tailMs': 0,
        });
        expect((handler.sessions, handler.repeats), (1, 0));
      },
    );

    test(
      'repeat forever: wraps count only after the session was earned',
      () async {
        await handler.setCustomRepeatMode(pigeon.RepeatMode.infinite);
        // Seeked near the end twice: nothing heard, nothing counted.
        streams.loop();
        streams.loop();
        await _settle();
        expect((handler.sessions, handler.repeats), (0, 0));

        // The third pass is heard: the session, once.
        await heardNinetyPercent();
        streams.loop();
        await _settle();
        expect((handler.sessions, handler.repeats), (1, 0));

        // Only a further full pass is a repeat.
        swift['endPass'] = true;
        streams.loop();
        await _settle();
        expect((handler.sessions, handler.repeats), (1, 1));
      },
    );

    test(
      'repeat forever: a pass that was not 90% heard adds nothing',
      () async {
        await handler.setCustomRepeatMode(pigeon.RepeatMode.infinite);
        await heardNinetyPercent();
        streams.loop();
        await _settle();
        expect((handler.sessions, handler.repeats), (1, 0));

        // Seeked to the end of the loop: Swift says the pass was not heard.
        swift['endPass'] = false;
        streams.loop();
        streams.loop();
        await _settle();
        expect((handler.sessions, handler.repeats), (1, 0));

        // The next pass is heard in full.
        swift['endPass'] = true;
        streams.loop();
        await _settle();
        expect((handler.sessions, handler.repeats), (1, 1));
      },
    );

    test(
      'every finished pass starts a fresh listening record in Swift',
      () async {
        final calls = _mockSwift(swift);
        await handler.setCustomRepeatMode(pigeon.RepeatMode.infinite);
        await heardNinetyPercent();
        streams.loop();
        streams.loop();
        await _settle();
        expect(calls.where((c) => c.method == 'endPass'), hasLength(2));
      },
    );
  });

  test('the ambient fade is full until the last ten seconds', () {
    expect(ambientFadeVolume(50, 600000), 50);
    expect(ambientFadeVolume(50, 10000), 50);
    expect(ambientFadeVolume(50, 5000), 25);
    expect(ambientFadeVolume(50, 0), 0);
    expect(ambientFadeVolume(50, -300), 0);
  });

  test('seeking back during the extension ends the Swift hold', () async {
    final calls = _mockSwift();
    final streams = _Streams();
    final handler = _WiredHandler(streams.player());
    await handler.ensureInitialized();
    await handler.configureCues(const CueSettings(extendMinutes: 5), _guided);

    // The voice reaches its end: the silent extension begins in Swift.
    streams.processing.add(ProcessingState.completed);
    await _settle();
    expect(calls.map((c) => c.method), contains('voiceEnded'));
    expect(handler.nativeHold, isTrue);

    // Scrub back two minutes: the narration plays again.
    streams.seek();
    await _settle();
    expect(handler.nativeHold, isFalse);

    // Pause now pauses the voice, not a hold that no longer runs.
    calls.clear();
    await handler.pause();
    expect(calls.map((c) => c.method), isNot(contains('setHeld')));
  });

  test(
    'the true end is terminal even when the session did not earn its stats',
    () async {
      _mockSwift();
      final handler = _NativeHandler(_endedPlayer());
      await handler.configureCues(const CueSettings(), _guided);

      // A resumed or scrubbed talk: well under 90% heard, no extension.
      await _fromSwift('sessionEnded', {
        'extensionFinished': false,
        'tailMs': 0,
      });

      expect(handler.sessionCompleted, isTrue);
    },
  );

  test('with autoplay Swift holds the interlude until Dart ends it', () async {
    final calls = _mockSwift();
    final handler = _NativeHandler(_endedPlayer());
    await handler.configureCues(
      const CueSettings(autoplay: true, interludeSeconds: 10),
      _guided,
    );
    await _fromSwift('sessionEnded', {
      'extensionFinished': false,
      'tailMs': 0,
      'interlude': true,
    });
    expect(handler.sessionCompleted, isTrue);

    // The course has no next session: release the hold.
    await handler.endInterlude();
    expect(calls.map((c) => c.method), contains('endInterlude'));
  });

  test(
    'a finished extension after a seek to the end does not earn the stats',
    () async {
      _mockSwift({'sampleListening': false});
      final handler = _NativeHandler(_endedPlayer());
      await handler.configureCues(const CueSettings(extendMinutes: 1), _guided);

      await _fromSwift('sessionEnded', {
        'extensionFinished': true,
        'tailMs': 0,
      });

      expect(handler.completionEarned, isFalse);
      expect(handler.sessionCompleted, isTrue);
    },
  );

  for (final terminalOnly in [false, true]) {
    test(
      'iOS Resume in Extend, ${terminalOnly ? "end before first tick" : "running clock"}',
      () async {
        const voice = Duration(minutes: 12);
        const path = '/documents/file.mp3';
        final clock = Completer<Map<String, int>>();
        _mockSwift({'begin': 5000, 'state': clock.future});
        final streams = _Streams();
        final player = streams.player();
        when(() => player.speedStream).thenAnswer((_) => Stream.value(1.0));
        when(
          () => player.bufferedPositionStream,
        ).thenAnswer((_) => Stream.value(voice));
        when(
          () => player.durationStream,
        ).thenAnswer((_) => Stream.value(voice));
        when(
          () => player.setFilePath(path, tag: any(named: 'tag')),
        ).thenAnswer((_) async => voice);
        when(() => player.setLoopMode(LoopMode.off)).thenAnswer((_) async {});
        final handler = _WiredHandler(player);
        final container = ProviderContainer(
          overrides: [
            audioStateProvider.overrideWith(
              () => AudioStateNotifier(iosHandler: handler),
            ),
          ],
        );
        addTearDown(container.dispose);
        pigeon.PlaybackState sample() => container.read(audioStateProvider);
        sample();

        final request = _guided.copyWith(startPositionMs: 754000);
        await handler.setUrl(
          path,
          request,
          pigeon.Track(
            id: request.trackId,
            fileId: request.fileId,
            title: request.title,
            description: '',
            imageUrl: '',
            playbackId: 42,
          ),
        );
        await handler.configureCues(
          const CueSettings(countdownSeconds: 5, extendMinutes: 3),
          request,
        );
        await handler.play();
        streams.position.add(voice);
        streams.playerState.add(PlayerState(false, ProcessingState.ready));
        await _settle();
        expect(sample().isPlaying, isTrue);
        expect(sample().isPlayingSilence, isNot(isTrue), reason: 'countdown');

        // A Resume seek can go straight to voice end, without a voice start.
        await _fromSwift('countdownFinished');
        streams.playerState.add(PlayerState(true, ProcessingState.completed));
        streams.processing.add(ProcessingState.completed);
        await _settle();
        if (!terminalOnly) {
          clock.complete({'extensionRemainingMs': 78000});
          await _settle();
          expect(sample().track.playbackId, 42);
          expect(sample().position, 822000);
          expect(sample().isPlaying, isTrue);
          expect(sample().isPlayingSilence, isTrue);
          expect(sample().isRecordingPlaying, isFalse);
        }

        // just_audio may still have playing=true at the terminal sample.
        await _fromSwift('sessionEnded', {
          'extensionFinished': true,
          'tailMs': 0,
        });
        if (terminalOnly) clock.complete({'extensionRemainingMs': 78000});
        await _settle();
        expect(sample().isCompleted, isTrue);
        expect(sample().position, 900000);
        expect(sample().duration, 900000);
        expect(sample().isPlaying, isFalse);
        expect(sample().isPlayingSilence, isFalse);
      },
    );
  }

  test('the native load and recording tag share the exact source ID', () async {
    _messenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.just_audio.methods'),
      (_) async => null,
    );
    String? loaded;
    _messenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.just_audio.methods.voice'),
      (call) async {
        final source = (call.arguments as Map)['audioSource'] as Map;
        loaded = ((source['children'] as List).single as Map)['id'] as String;
        return {'duration': 1000000};
      },
    );
    final player = await IosRecordingPlatform().init(InitRequest(id: 'voice'));
    final tag = IosRecordingSource();
    await player.load(
      LoadRequest(
        audioSourceMessage: ConcatenatingAudioSourceMessage(
          id: '',
          children: [
            ProgressiveAudioSourceMessage(
              id: 'recording-1',
              uri: 'file:///a.mp3',
              tag: tag,
            ),
          ],
          useLazyPreparation: true,
          shuffleOrder: [0],
        ),
      ),
    );
    expect(loaded, 'recording-1');
    expect(tag.id, loaded);
  });

  test('a cancelled native Resume seek cannot play from zero', () async {
    _mockSwift();
    final player = _Streams().player();
    final handler = _NativeHandler(player);
    const path = '/documents/file.mp3';
    const target = Duration(seconds: 754);
    when(
      () => player.setFilePath(path, tag: any(named: 'tag')),
    ).thenAnswer((_) async => const Duration(hours: 1));
    when(() => player.setLoopMode(LoopMode.off)).thenAnswer((_) async {});
    when(() => player.seek(target)).thenAnswer((_) async {});
    when(() => player.position).thenReturn(Duration.zero);
    final request = _guided.copyWith(startPositionMs: 754000);
    await handler.setUrl(
      path,
      request,
      pigeon.Track(
        id: request.trackId,
        fileId: request.fileId,
        title: request.title,
        description: '',
        imageUrl: '',
      ),
    );
    await expectLater(handler.seek(target), throwsStateError);
    await handler.play();
    verifyNever(() => player.play());
    await expectLater(
      handler.configureCues(
        const CueSettings(),
        _guided.copyWith(restart: true),
      ),
      throwsStateError,
    );
  });

  test('Resume rejects the requested position echoed by Darwin', () async {
    final calls = _mockSwift({'recordingPosition': 350});
    final player = _Streams().player();
    final handler = _NativeHandler(player);
    const path = '/documents/file.mp3';
    const target = Duration(seconds: 754);
    when(() => player.setFilePath(path, tag: any(named: 'tag'))).thenAnswer((
      call,
    ) async {
      (call.namedArguments[#tag] as IosRecordingSource).id = 'voice';
      return const Duration(hours: 1);
    });
    when(() => player.setLoopMode(LoopMode.off)).thenAnswer((_) async {});
    when(() => player.seek(target)).thenAnswer((_) async {});
    when(() => player.position).thenReturn(target);
    await handler.setUrl(
      path,
      _guided.copyWith(startPositionMs: 754000),
      pigeon.Track(
        id: _guided.trackId,
        fileId: _guided.fileId,
        title: _guided.title,
        description: '',
        imageUrl: '',
      ),
    );
    await expectLater(handler.seek(target), throwsStateError);
    expect(calls.single.method, 'recordingPosition');
    expect(calls.single.arguments, {'sourceId': 'voice'});
    when(() => player.position).thenReturn(const Duration(milliseconds: 350));
    await handler.play();
    verifyNever(() => player.play());
  });

  registerFallbackValue(AudioSource.uri(Uri.parse(_guided.remoteUrl)));
  for (final (countdown, local) in [
    (0, true),
    (0, false),
    (5, true),
    (5, false),
  ]) {
    final source = local ? 'file' : 'stream';
    for (final delivery in [
      'early',
      'earlyDuring',
      'earlyCloseDuring',
      'lateCloseDuring',
      'stopCloseDuring',
      'cancelledCloseDuring',
      'earlyRetryDuring',
      'lateRetryDuring',
      'stopRetryDuring',
      'earlyClosePlugin',
      'lateClosePlugin',
      'stopClosePlugin',
      'cancelledEarlyClosePlugin',
      'earlyRetryPlugin',
      'cancelledEarlyDuring',
      'late',
      'stop',
      'short',
      'cancelled',
      'cancelledStop',
      'during',
      'cancelledDuring',
      'rejected',
      'stale',
    ]) {
      test('Restart $source ${countdown}s, $delivery receipt', () async {
        final start = {'sourceId': 'voice', 'positionMs': 350};
        final cancelled = delivery.startsWith('cancelled');
        final during = delivery.toLowerCase().endsWith('during');
        final early = delivery.toLowerCase().contains('early');
        final plugin = delivery.endsWith('Plugin');
        final retry = delivery.contains('Retry');
        final reading = Completer<int>();
        final seekReply = Completer<void>();
        final actual = cancelled ? 350 : 17510;
        final calls = _mockSwift({
          'begin': countdown * 1000,
          'recordingPosition': during ? reading.future : actual,
          if (delivery != 'rejected')
            'stop': delivery == 'stale' ? {...start, 'sourceId': 'old'} : start,
        });
        final player = _Streams().player();
        final handler = _NativeHandler(player);
        final path = local ? '/documents/file.mp3' : null;
        const seek = Duration(milliseconds: 17500);
        var loads = 0;
        Future<Duration> load(Object? tag) async {
          (tag as IosRecordingSource).id = ++loads == 1 ? 'voice' : 'retry';
          return const Duration(hours: 1);
        }

        if (path != null) {
          when(
            () => player.setFilePath(path, tag: any(named: 'tag')),
          ).thenAnswer((call) => load(call.namedArguments[#tag]));
        } else {
          when(() => player.setAudioSource(any())).thenAnswer((call) {
            final source = call.positionalArguments.single as UriAudioSource;
            return load(source.tag);
          });
        }
        when(() => player.setLoopMode(LoopMode.off)).thenAnswer((_) async {});
        when(() => player.seek(seek)).thenAnswer((_) async {
          if (plugin) await seekReply.future;
        });
        when(() => player.stop()).thenAnswer((_) async {});
        when(() => handler.sessionBells.disable()).thenAnswer((_) async {});
        final request = _guided.copyWith(restart: true);
        final track = pigeon.Track(
          id: request.trackId,
          fileId: request.fileId,
          title: request.title,
          description: '',
          imageUrl: '',
          playbackId: 42,
        );
        final starts = <int>[];
        final pausedSeeks = <(int?, int)>[];
        await handler.setUrl(path, request, track);
        await handler.configureCues(
          CueSettings(countdownSeconds: countdown),
          request,
          onRestart: (_, position) => starts.add(position),
          onPausedSeek: (track, position) =>
              pausedSeeks.add((track.playbackId, position)),
        );
        await handler.play();
        if (countdown > 0) {
          await _fromSwift('recordingStarted', start);
          expect(starts, isEmpty);
          await _fromSwift('countdownFinished');
        }
        when(() => player.playing).thenReturn(true);
        if (early) await _fromSwift('recordingStarted', start);
        if (delivery != 'short') {
          when(() => player.position).thenReturn(seek);
          final seeking = handler.seek(seek);
          // Hold either Swift's playhead read or just_audio's seek reply.
          if (during || plugin) {
            await _settle();
            await player.pause();
            when(() => player.playing).thenReturn(false);
            if (!early && !delivery.startsWith('stop')) {
              await _fromSwift('recordingStarted', start);
            }
            if (delivery.contains('Close') || retry) {
              await handler.stop();
              expect(
                calls.where((c) => c.method == 'recordingPosition'),
                hasLength(1),
              );
              if (retry) await handler.setUrl(path, request, track);
            }
            if (!early) expect(starts, isEmpty);
            expect(pausedSeeks, isEmpty, reason: 'still verifying the seek');
            if (plugin) seekReply.complete();
            if (during) reading.complete(actual);
          }
          await seeking;
          if (cancelled) {
            when(
              () => player.position,
            ).thenReturn(const Duration(milliseconds: 510));
          }
          await player.pause();
        }
        if (delivery == 'late' || delivery == 'cancelled') {
          await _fromSwift('recordingStarted', start);
        }
        if (delivery == 'stop') expect(starts, isEmpty);
        await handler.stop();
        await _fromSwift('recordingStarted', start);
        expect(pausedSeeks, switch (delivery) {
          'earlyDuring' ||
          'earlyCloseDuring' ||
          'earlyClosePlugin' => [(42, 17510)],
          _ => isEmpty,
        });
        expect(starts, switch (delivery) {
          'early' ||
          'earlyDuring' ||
          'earlyCloseDuring' ||
          'earlyRetryDuring' ||
          'earlyClosePlugin' ||
          'earlyRetryPlugin' ||
          'cancelledEarlyClosePlugin' ||
          'cancelledCloseDuring' ||
          'cancelledEarlyDuring' ||
          'short' ||
          'cancelled' ||
          'cancelledStop' ||
          'cancelledDuring' => [350],
          'late' ||
          'stop' ||
          'during' ||
          'lateCloseDuring' ||
          'stopCloseDuring' ||
          'lateClosePlugin' ||
          'stopClosePlugin' => [17510],
          _ => <int>[],
        });
      });
    }
  }

  Future<void> checkRecordingStart(int countdown) async {
    final calls = _mockSwift({'begin': countdown * 1000});
    final streams = _Streams();
    final player = streams.player();
    const path = '/documents/file.mp3';
    const duration = Duration(hours: 1);
    when(() => player.speedStream).thenAnswer((_) => Stream.value(1.0));
    when(
      () => player.bufferedPositionStream,
    ).thenAnswer((_) => Stream.value(Duration.zero));
    when(() => player.durationStream).thenAnswer((_) => Stream.value(duration));
    when(() => player.playing).thenReturn(true);
    when(() => player.processingState).thenReturn(ProcessingState.ready);
    var loads = 0;
    final loading = Completer<Duration?>();
    when(() => player.setFilePath(path, tag: any(named: 'tag'))).thenAnswer((
      call,
    ) async {
      (call.namedArguments[#tag] as IosRecordingSource).id =
          'source-${++loads}';
      if (loads == 2) return loading.future;
      return duration;
    });
    when(() => player.setLoopMode(LoopMode.off)).thenAnswer((_) async {});
    final handler = _NativeHandler(player);
    final events = <IosStateData>[];
    final subscription = handler.iosStateStream.listen(events.add);
    addTearDown(subscription.cancel);
    pigeon.Track attempt(int id) => pigeon.Track(
      id: _guided.trackId,
      fileId: _guided.fileId,
      title: _guided.title,
      description: '',
      imageUrl: '',
      playbackId: id,
    );

    final starts = <(int?, int)>[];
    Future<void> started(int id) => _fromSwift('recordingStarted', {
      'sourceId': 'source-$id',
      'positionMs': id == 1 ? 0 : 350,
    });
    Future<void> play() async {
      await handler.configureCues(
        CueSettings(countdownSeconds: countdown),
        _guided.copyWith(restart: loads == 2),
        onRestart: (track, position) =>
            starts.add((track.playbackId, position)),
      );
      expect((calls.last.arguments as Map)['sourceId'], 'source-$loads');
      await handler.play();
      if (countdown > 0) {
        await started(loads);
        await _fromSwift('countdownFinished');
      }
    }

    await handler.setUrl(path, _guided, attempt(1));
    await play();
    streams.position.add(const Duration(seconds: 754));
    streams.playerState.add(PlayerState(true, ProcessingState.ready));
    await _settle();
    expect(events.last.isRecordingPlaying, isFalse);
    // Resume has already sought to 12:34. A late native zero must not
    // rewind this timeline, even if Close is the very next action.
    await started(1);
    await _settle();
    expect(events.last.position.inMilliseconds, 754000);
    expect(starts, isEmpty);
    streams.position.add(const Duration(milliseconds: 754350));
    await _settle();
    expect(events.last.isRecordingPlaying, isTrue);

    // Keep the old playing sample cached across a same-file restart.
    final replacement = handler.setUrl(path, _guided, attempt(2));
    await _settle();
    streams.position.add(Duration.zero);
    await _settle();
    expect(events.map((e) => e.track.playbackId), everyElement(1));

    loading.complete(duration);
    await replacement;
    await _settle();
    expect(events.last.track.playbackId, 2);
    expect(events.last.playerState.playing, isFalse);
    expect(events.last.isRecordingPlaying, isFalse);

    // just_audio publishes playing before activation. Its position can
    // advance until activation is denied and the ready player pauses.
    await play();
    streams.playerState.add(PlayerState(true, ProcessingState.ready));
    await _settle();
    streams.position.add(const Duration(seconds: 9));
    await started(1);
    await _settle();
    streams.playerState.add(PlayerState(false, ProcessingState.ready));
    await _settle();
    expect(events.last.playerState.playing, isFalse);
    expect(
      events.where((e) => e.track.playbackId == 2 && e.isRecordingPlaying),
      isEmpty,
    );

    expect(starts, isEmpty);

    // On Retry, the matching one-shot sample survives either ordering.
    final paused = countdown == 0;
    final processing = paused
        ? ProcessingState.ready
        : ProcessingState.buffering;
    when(() => player.playing).thenReturn(!paused);
    when(() => player.processingState).thenReturn(processing);
    streams.playerState.add(PlayerState(!paused, processing));
    await _settle();
    await started(2);
    await started(2);
    await _settle();
    expect(starts, [(2, 350)]);
    expect(events.last.track.playbackId, 2);
    expect(events.last.playerState.playing, !paused);
    expect(events.last.position.inMilliseconds, 9000);
  }

  test(
    'iOS distinguishes rejection from a start reported after pause',
    () => checkRecordingStart(0),
  );
  test(
    'iOS accepts a start reported while buffering after countdown',
    () => checkRecordingStart(5),
  );

  test(
    'downloaded audio loads from its filesystem path, not the asset bundle',
    () async {
      final player = _Player();
      const path = '/documents/my downloads/lib-track-file.mp3';
      when(
        () => player.setFilePath(path, tag: any(named: 'tag')),
      ).thenAnswer((_) async => const Duration(minutes: 5));
      when(() => player.setLoopMode(LoopMode.off)).thenAnswer((_) async {});
      when(() => player.pause()).thenAnswer((_) async {});
      final handler = _Handler(player);
      const request = PlaybackRequest(
        trackId: 'lib-track',
        fileId: 'file',
        title: 'Downloaded session',
        description: '',
        coverUrl: '',
        remoteUrl: 'https://source.example/session.mp3',
        duration: 300000,
        hasBackgroundSound: false,
      );
      final track = pigeon.Track(
        id: request.trackId,
        fileId: request.fileId,
        title: request.title,
        description: '',
        imageUrl: '',
        artist: '',
      );

      await handler.setUrl(path, request, track);

      // Paused first: a previous session left just_audio "playing", and the
      // new source must not start under a countdown.
      verifyInOrder([
        () => player.pause(),
        () => player.setFilePath(path, tag: any(named: 'tag')),
      ]);
      verifyNever(() => player.setAsset(any()));
      expect(handler.trackState, same(track));
    },
  );
}

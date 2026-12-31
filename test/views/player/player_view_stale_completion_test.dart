import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/models/player/playback_request.dart';
import 'package:medito/providers/background_sounds/background_sounds_notifier.dart';
import 'package:medito/providers/cues/cue_settings_provider.dart';
import 'package:medito/providers/library/library_providers.dart';
import 'package:medito/providers/player/android_playback_start.dart';
import 'package:medito/providers/player/sleep_timer_provider.dart';
import 'package:medito/providers/providers.dart';
import 'package:medito/providers/review_service_provider.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/services/library/library_models.dart';
import 'package:medito/services/library/playback_position_tracker.dart';
import 'package:medito/services/review_service.dart';
import 'package:medito/src/audio_pigeon.g.dart';
import 'package:medito/views/end_screen/end_screen_view.dart';
import 'package:medito/views/home/previews/stats_fixtures.dart';
import 'package:medito/views/player/player_view.dart';
import 'package:medito/views/previews/preview_support.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/memory_session_store.dart';

class _DisplacedStore extends MemorySessionStore {
  _DisplacedStore({this.hasPoint = true});
  final bool hasPoint;
  int position = 754000;
  var lookup = Completer<void>();

  @override
  Future<void> retryPositionWrite(String id) async {}

  @override
  Future<void> savePosition(
    String trackId,
    int positionMs,
    int durationMs, {
    String fileId = '',
    bool notify = true,
  }) async {
    position = positionMs;
  }

  @override
  Future<ResumePoint?> resumePoint(String trackId) async {
    await lookup.future;
    return hasPoint && trackId == _welcome.trackId
        ? ResumePoint(
            positionMs: position,
            durationMs: 3600000,
            fileId: 'welcome-file',
          )
        : null;
  }
}

const _welcome = PlaybackRequest(
  trackId: 'welcome',
  fileId: 'welcome-file',
  title: 'Welcome',
  description: '',
  coverUrl: '',
  remoteUrl: 'https://example.test/welcome.mp3',
  duration: 48024,
  hasBackgroundSound: false,
  guideName: 'Will',
);

PlaybackState _state({
  required bool completed,
  required int positionMs,
  bool playing = false,
  String trackId = 'welcome',
}) {
  return PlaybackState(
    isPlaying: playing,
    isBuffering: false,
    isSeeking: false,
    isCompleted: completed,
    position: positionMs,
    duration: positionMs,
    speed: Speed(speed: 1),
    volume: 100,
    track: Track(
      id: trackId,
      title: '',
      fileId: '',
      description: '',
      imageUrl: '',
      artist: '',
    ),
  );
}

/// What the onboarding meditation leaves behind: finished, never stopped.
class _PreviousSessionCompleted extends AudioStateNotifier {
  @override
  PlaybackState build() => _state(
    completed: true,
    positionMs: 164028,
    playing: true,
    trackId: 'onboarding',
  );
}

class _FakePlayer extends PlayerProvider {
  final loaded = Completer<void>();
  int stops = 0;

  @override
  PlaybackRequest? build() => _welcome;

  @override
  Future<void> play(PlaybackRequest request) => loaded.future;

  @override
  void stop() {
    stops++;
    onStop?.call();
  }

  VoidCallback? onStop;

  @override
  void setSpeed(double speed) {}
}

class _SleepEngine implements SleepTimerEngine {
  Duration? armed;

  @override
  Future<void> arm(Duration after) async {
    armed = after;
  }

  @override
  Future<void> cancel() async {
    armed = null;
  }

  @override
  Future<void> expired() async {}
}

class _RetryPlayer extends _FakePlayer {
  _RetryPlayer([this.request = _welcome]);
  final PlaybackRequest request;
  @override
  PlaybackRequest? build() => request;

  final requests = <PlaybackRequest>[];
  var accepted = false;
  var seekable = false;
  Future<void>? firstSource;

  @override
  Future<void> play(PlaybackRequest request) {
    requests.add(request);
    if (requests.length == 1 && firstSource != null) return firstSource!;
    return AndroidPlaybackStart().run(
      startService: () async {},
      isServiceReady: () async => true,
      configure: () async {},
      resumeReady: () =>
          seekable ? Future.value(true) : Completer<bool>().future,
      resume: request.startPositionMs > 0 ? () async {} : null,
      playAudio: () async {
        if (request.startPositionMs > 0) return true;
        if (request.trackId == 'timer-60' && !accepted) {
          return Completer<bool>().future;
        }
        return accepted;
      },
    );
  }
}

class _SilentBackgroundSounds extends BackgroundSoundsNotifier {
  @override
  void applyCueSettings(CueSettings settings) => applied++;
  int applied = 0;

  @override
  void stopBackgroundSound() {}

  @override
  void playBackgroundSoundFromPref() {}
}

class _Stats extends StatsNotifier {
  @override
  Future<LocalAllStats> build() async => previewStats;
}

class _Review implements ReviewService {
  @override
  Future<bool> onHappyFeedback({bool suppress = false}) async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (call) async => 0,
    );
  });

  testWidgets(
    'a new player ignores the previous session\'s completed state and opens '
    'the end screen only for its own',
    (tester) async {
      var healthPermissionRequests = 0;
      const healthChannel = MethodChannel('flutter_health');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(healthChannel, (call) async {
        if (call.method == 'requestAuthorization') healthPermissionRequests++;
        return false;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(healthChannel, null),
      );
      final player = _FakePlayer();
      await tester.pumpWidget(
        PreviewShell(
          prefs: prefsDark,
          overrides: [
            playerProvider.overrideWith(() => player),
            cueScopeForRequestProvider.overrideWith(
              (ref, request) async => const CueScope(CueKind.practice),
            ),
            audioStateProvider.overrideWith(_PreviousSessionCompleted.new),
            backgroundSoundsNotifierProvider.overrideWith(
              _SilentBackgroundSounds.new,
            ),
            statsProvider.overrideWith(_Stats.new),
            reviewServiceProvider.overrideWithValue(_Review()),
          ],
          child: const PlayerView(skipCustomize: true),
        ),
      );
      final audio = ProviderScope.containerOf(
        tester.element(find.byType(PlayerView)),
      ).read(audioStateProvider.notifier);

      // Opening: the stale completed state is already there.
      await tester.pump();
      await tester.pump();
      expect(find.byType(EndScreenView), findsNothing);
      expect(find.byType(PlayerScreenLayout), findsOneWidget);
      expect(player.stops, 0);

      // While the new track loads: play() resets the state, then iOS
      // re-emits the old completed state until setUrl clears it.
      audio.resetState();
      await tester.pump();
      audio.updatePlaybackState(
        _state(completed: true, positionMs: 164028, trackId: 'onboarding'),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(EndScreenView), findsNothing);
      expect(player.stops, 0);

      // The new track loads and plays.
      audio.updatePlaybackState(
        _state(completed: false, positionMs: 0, playing: true),
      );
      player.loaded.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byType(EndScreenView), findsNothing);
      expect(find.byType(PlayerScreenLayout), findsOneWidget);

      expect(
        healthPermissionRequests,
        0,
        reason:
            'Opening and starting a session must never request Health permission',
      );

      // It finishes: now the end screen opens.
      audio.updatePlaybackState(_state(completed: true, positionMs: 48024));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(EndScreenView), findsOneWidget);
      expect(
        player.stops,
        0,
        reason: 'Native teardown lets the end bell ring out',
      );

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  for (final stage in [
    'before build',
    'during lookup',
    'after play',
    'live handoff',
  ]) {
    testWidgets('ignore a second result from a covered screen $stage', (
      tester,
    ) async {
      final scope = Completer<CueScope>();
      final store = _DisplacedStore();
      late WidgetRef ref;
      final player = _RetryPlayer()..accepted = true;
      final key = GlobalKey();
      await tester.pumpWidget(
        PreviewShell(
          prefs: prefsDark,
          overrides: [
            playerProvider.overrideWith(() => player),
            playbackPositionTrackerProvider.overrideWithValue(
              PlaybackPositionTracker(store, parentsOf: (_) async => []),
            ),
            cueScopeForRequestProvider.overrideWith(
              (ref, request) => scope.future,
            ),
            audioStateProvider.overrideWith(AudioStateNotifier.new),
            backgroundSoundsNotifierProvider.overrideWith(
              _SilentBackgroundSounds.new,
            ),
            statsProvider.overrideWith(_Stats.new),
            reviewServiceProvider.overrideWithValue(_Review()),
          ],
          child: Consumer(
            builder: (context, value, _) {
              ref = value;
              return SizedBox(key: key);
            },
          ),
        ),
      );
      final navigator = Navigator.of(key.currentContext!);
      final container = ProviderScope.containerOf(
        key.currentContext!,
        listen: false,
      );
      final notifier = container.read(playerProvider.notifier);
      final source = ModalRoute.of(key.currentContext!);
      final expected = notifier.preparation;
      final route = PlayerView.prepareRoute(
        source,
        notifier,
        _welcome,
        expected: expected,
        skipCustomize: true,
      )!;
      unawaited(navigator.push(route));
      if (stage != 'before build') await tester.pump();
      if (stage == 'after play' || stage == 'live handoff') {
        scope.complete(const CueScope(CueKind.practice));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(player.requests, [_welcome]);
      }

      if (stage == 'live handoff') {
        final top = ModalRoute.of(tester.element(find.byType(PlayerView)));
        player.onStop = () {
          store.position = 1450000;
          store.lookup.complete();
        };
        final handoff = PlayerView.resumeRequest(
          top,
          ref,
          _welcome,
          notifier.preparation,
        );
        expect(player.stops, 1);
        await tester.pump();
        expect((await handoff).startPositionMs, 1450000);
        player.onStop = null;
      }
      final owner = player.preparation;
      expect(
        PlayerView.prepareRoute(
          source,
          notifier,
          _welcome.copyWith(trackId: 'late'),
          expected: expected,
        ),
        isNull,
      );
      expect(player.preparation, same(owner));
      if (!scope.isCompleted) scope.complete(const CueScope(CueKind.practice));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(player.requests, [_welcome]);
      expect(find.byType(PlayerView, skipOffstage: false), findsOneWidget);
      if (stage != 'before build') {
        navigator.pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(player.stops, 1);
        expect(find.byType(PlayerView, skipOffstage: false), findsNothing);
        expect(source!.isCurrent, isTrue);
        expect(
          PlayerView.prepareRoute(
            source,
            notifier,
            _welcome,
            expected: expected,
          ),
          isNull,
        );
        expect(player.requests, [_welcome]);
        await tester.pumpWidget(const SizedBox());
        return;
      }
      final audio = container.read(audioStateProvider.notifier);
      audio.updatePlaybackState(
        _state(completed: false, positionMs: 1, playing: true),
      );
      await tester.pump();
      audio.updatePlaybackState(_state(completed: true, positionMs: 48024));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(EndScreenView), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  }

  for (final stage in ['Back', 'lookup error', 'Back during startup']) {
    testWidgets(
      'an abandoned Resume leaves the stopped player retryable on $stage',
      (tester) async {
        final store = _DisplacedStore();
        final source = Completer<void>();
        final player = _RetryPlayer()
          ..accepted = true
          ..seekable = true
          ..firstSource = stage == 'Back during startup' ? source.future : null
          ..onStop = () => store.position = 1450000;
        await tester.pumpWidget(
          PreviewShell(
            prefs: prefsDark,
            overrides: [
              playerProvider.overrideWith(() => player),
              playbackPositionTrackerProvider.overrideWithValue(
                PlaybackPositionTracker(store, parentsOf: (_) async => []),
              ),
              cueScopeForRequestProvider.overrideWith(
                (ref, request) async => const CueScope(CueKind.practice),
              ),
              audioStateProvider.overrideWith(AudioStateNotifier.new),
              backgroundSoundsNotifierProvider.overrideWith(
                _SilentBackgroundSounds.new,
              ),
              statsProvider.overrideWith(_Stats.new),
              reviewServiceProvider.overrideWithValue(_Review()),
            ],
            child: const PlayerView(skipCustomize: true),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final nav = Navigator.of(tester.element(find.byType(PlayerView)));
        late WidgetRef ref;
        final link = MaterialPageRoute<void>(
          builder: (_) => Consumer(
            builder: (_, value, _) {
              ref = value;
              return const SizedBox();
            },
          ),
        );
        unawaited(nav.push(link));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final owner = player.preparation;
        final handoff = PlayerView.resumeRequest(link, ref, _welcome, owner);
        expect(player.stops, 1);
        await tester.pump();
        if (stage == 'lookup error') {
          final error = expectLater(handoff, throwsStateError);
          store.lookup.completeError(StateError('bookmark unavailable'));
          await tester.pump();
          await error;
          store.lookup = Completer<void>()..complete();
        }
        nav.pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        if (stage != 'lookup error') {
          store.lookup.complete();
          await tester.pump();
          expect(
            PlayerView.prepareRoute(
              link,
              player,
              await handoff,
              expected: owner,
            ),
            isNull,
          );
        }
        source.complete();
        await tester.pump();
        expect(player.preparation, same(owner));
        expect(player.requests, [_welcome]);
        expect(find.byType(PlayerScreenLayout), findsNothing);
        expect(find.text('Retry'), findsOneWidget);

        await tester.tap(find.text('Retry'));
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(player.requests, [
          _welcome,
          _welcome.copyWith(startPositionMs: 1450000),
        ]);
        expect(player.stops, 1);
        expect(find.byType(PlayerScreenLayout), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      },
    );
  }

  testWidgets(
    'Retry after source failure rechecks a late Stop on its own route',
    (tester) async {
      final store = _DisplacedStore()..lookup.complete();
      final tracker = PlaybackPositionTracker(
        store,
        parentsOf: (_) async => [],
      );
      final source = Completer<void>();
      final player = _RetryPlayer()
        ..accepted = true
        ..seekable = true
        ..firstSource = source.future;
      late WidgetRef ref;
      final key = GlobalKey();
      await tester.pumpWidget(
        PreviewShell(
          prefs: prefsDark,
          overrides: [
            playerProvider.overrideWith(() => player),
            playbackPositionTrackerProvider.overrideWithValue(tracker),
            cueScopeForRequestProvider.overrideWith(
              (ref, request) async => const CueScope(CueKind.practice),
            ),
            audioStateProvider.overrideWith(AudioStateNotifier.new),
            backgroundSoundsNotifierProvider.overrideWith(
              _SilentBackgroundSounds.new,
            ),
            statsProvider.overrideWith(_Stats.new),
            reviewServiceProvider.overrideWithValue(_Review()),
          ],
          child: Consumer(
            builder: (_, value, _) {
              ref = value;
              return SizedBox(key: key);
            },
          ),
        ),
      );
      final context = key.currentContext!;
      final route = ModalRoute.of(context);
      final navigator = Navigator.of(context);
      final owner = player.preparation;
      final reply = Completer<({int positionMs, int durationMs})?>();
      final stop = expectLater(
        tracker.onStop(_welcome.trackId, _welcome.fileId, reply.future),
        throwsA(anything),
      );
      await tester.pump(const Duration(seconds: 6));
      await stop;
      final failed = expectLater(
        PlayerView.resumeRequest(route, ref, _welcome, owner),
        throwsStateError,
      );
      await tester.pump();
      await failed;
      final recovery = PlayerView.resumeRequest(route, ref, _welcome, owner);
      await tester.pump();
      final request = await recovery;
      expect(request.startPositionMs, 754000);
      unawaited(
        navigator.push(
          PlayerView.prepareRoute(
            route,
            player,
            request,
            expected: owner,
            skipCustomize: true,
          )!,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(player.requests, [request]);
      source.completeError(StateError('source unavailable'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Retry'), findsOneWidget);
      reply.complete((positionMs: 1450000, durationMs: 3600000));
      await tester.pump();
      expect(store.position, 1450000);

      await tester.tap(find.text('Retry'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(player.requests, [
        request,
        _welcome.copyWith(startPositionMs: 1450000),
      ]);
      expect(find.byType(PlayerScreenLayout), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'a cancelled replacement cannot leave the first recording playing',
    (tester) async {
      final store = _DisplacedStore();
      final player = _RetryPlayer()
        ..accepted = true
        ..seekable = true;
      final held = Completer<CueScope>();
      final key = GlobalKey();
      await tester.pumpWidget(
        PreviewShell(
          prefs: prefsDark,
          overrides: [
            playerProvider.overrideWith(() => player),
            libraryStoreProvider.overrideWithValue(store),
            playbackPositionTrackerProvider.overrideWithValue(
              PlaybackPositionTracker(store, parentsOf: (_) async => []),
            ),
            cueScopeForRequestProvider.overrideWith((ref, request) async {
              if (request.trackId == 'replacement') return held.future;
              return const CueScope(CueKind.practice);
            }),
            audioStateProvider.overrideWith(AudioStateNotifier.new),
            backgroundSoundsNotifierProvider.overrideWith(
              _SilentBackgroundSounds.new,
            ),
            statsProvider.overrideWith(_Stats.new),
            reviewServiceProvider.overrideWithValue(_Review()),
          ],
          child: SizedBox(key: key),
        ),
      );
      final context = key.currentContext!;
      final nav = Navigator.of(context);
      final notifier = ProviderScope.containerOf(
        context,
        listen: false,
      ).read(playerProvider.notifier);
      unawaited(
        nav.push(
          PlayerView.prepareRoute(
            ModalRoute.of(context),
            notifier,
            _welcome,
            expected: notifier.preparation,
            skipCustomize: true,
          )!,
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(player.requests, [_welcome]);
      expect(player.stops, 0);
      final route = PlayerView.prepareRoute(
        ModalRoute.of(tester.element(find.byType(PlayerView))),
        notifier,
        _welcome.copyWith(trackId: 'replacement'),
        expected: notifier.preparation,
        skipCustomize: true,
      )!;
      unawaited(nav.push(route));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      nav.pop();
      held.complete(const CueScope(CueKind.practice));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Retry'), findsOneWidget);
      expect(player.stops, 1);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      store.lookup.complete();
      await tester.pump();
      expect(player.requests, [_welcome]);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(player.requests, [
        _welcome,
        _welcome.copyWith(startPositionMs: 754000),
      ]);
      nav.pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(PlayerView, skipOffstage: false), findsNothing);
      expect(player.stops, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Retry replaces a displaced autoplay interlude', (tester) async {
    final player = _RetryPlayer()..accepted = true;
    final pending = Completer<PackModel>();
    await tester.pumpWidget(
      PreviewShell(
        prefs: {
          ...prefsDark,
          'cues.v1.practice': '{"version":1,"autoplay":true}',
        },
        overrides: [
          playerProvider.overrideWith(() => player),
          playbackPositionTrackerProvider.overrideWithValue(
            PlaybackPositionTracker(
              _DisplacedStore(hasPoint: false)..lookup.complete(),
              parentsOf: (_) async => [],
            ),
          ),
          cueScopeForRequestProvider.overrideWith(
            (ref, request) async =>
                const CueScope(CueKind.practice, courseId: 'course'),
          ),
          packDataProvider(
            packId: 'course',
          ).overrideWith((ref) => pending.future),
          audioStateProvider.overrideWith(AudioStateNotifier.new),
          backgroundSoundsNotifierProvider.overrideWith(
            _SilentBackgroundSounds.new,
          ),
          statsProvider.overrideWith(_Stats.new),
          reviewServiceProvider.overrideWithValue(_Review()),
        ],
        child: const PlayerView(skipCustomize: true),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final context = tester.element(find.byType(PlayerView));
    final nav = Navigator.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    final audio = container.read(audioStateProvider.notifier);
    Future<void> finish() async {
      audio.updatePlaybackState(
        _state(completed: false, positionMs: 1, playing: true),
      );
      await tester.pump();
      audio.updatePlaybackState(_state(completed: true, positionMs: 48024));
      await tester.pump();
      await tester.pump();
    }

    await finish();
    expect(find.text('Next session'), findsOneWidget);
    final route = PlayerView.prepareRoute(
      ModalRoute.of(context),
      player,
      _welcome.copyWith(trackId: 'timer-60'),
      expected: player.preparation,
      skipCustomize: true,
    )!;
    unawaited(nav.push(route));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    nav.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    pending.complete(const PackModel(id: 'course', title: 'Course'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(PlayerScreenLayout), findsOneWidget);
    expect(find.text('Next session'), findsNothing);
    expect(find.byType(EndScreenView), findsNothing);
    expect(player.requests.last, _welcome);
    await finish();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(EndScreenView), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  for (final exit in ['Back', 'replacement', 'same recording']) {
    testWidgets('pending cue scope loses ownership on $exit', (tester) async {
      final scope = Completer<CueScope>();
      final player = _RetryPlayer();
      final key = GlobalKey();
      await tester.pumpWidget(
        PreviewShell(
          prefs: prefsDark,
          overrides: [
            playerProvider.overrideWith(() => player),
            cueScopeForRequestProvider.overrideWith(
              (ref, request) => scope.future,
            ),
            audioStateProvider.overrideWith(AudioStateNotifier.new),
            backgroundSoundsNotifierProvider.overrideWith(
              _SilentBackgroundSounds.new,
            ),
            statsProvider.overrideWith(_Stats.new),
            reviewServiceProvider.overrideWithValue(_Review()),
          ],
          child: SizedBox(key: key),
        ),
      );
      final navigator = Navigator.of(key.currentContext!);
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(
            builder: (_) => const PlayerView(skipCustomize: true),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      if (exit == 'Back') {
        navigator.pop();
      } else {
        player.prepare(
          exit == 'replacement'
              ? _welcome.copyWith(trackId: 'replacement')
              : _welcome,
        );
      }
      scope.complete(const CueScope(CueKind.practice));
      await tester.pump();
      expect(player.requests, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'identical preparation while play is pending cannot restore sound',
    (tester) async {
      final player = _FakePlayer();
      final sounds = _SilentBackgroundSounds();
      await tester.pumpWidget(
        PreviewShell(
          prefs: prefsDark,
          overrides: [
            playerProvider.overrideWith(() => player),
            cueScopeForRequestProvider.overrideWith(
              (ref, request) async => const CueScope(CueKind.practice),
            ),
            audioStateProvider.overrideWith(AudioStateNotifier.new),
            backgroundSoundsNotifierProvider.overrideWith(() => sounds),
            statsProvider.overrideWith(_Stats.new),
            reviewServiceProvider.overrideWithValue(_Review()),
          ],
          child: const PlayerView(skipCustomize: true),
        ),
      );
      await tester.pump();
      await tester.pump();
      final previous = sounds.applied;
      player.prepare(_welcome);
      player.loaded.complete();
      await tester.pump();
      expect(sounds.applied, previous);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('an armed player cannot close a replacement on completion', (
    tester,
  ) async {
    final player = _FakePlayer();
    await tester.pumpWidget(
      PreviewShell(
        prefs: prefsDark,
        overrides: [
          playerProvider.overrideWith(() => player),
          cueScopeForRequestProvider.overrideWith(
            (ref, request) async => const CueScope(CueKind.practice),
          ),
          audioStateProvider.overrideWith(AudioStateNotifier.new),
          backgroundSoundsNotifierProvider.overrideWith(
            _SilentBackgroundSounds.new,
          ),
          statsProvider.overrideWith(_Stats.new),
          reviewServiceProvider.overrideWithValue(_Review()),
        ],
        child: const PlayerView(skipCustomize: true),
      ),
    );
    await tester.pump();
    final context = tester.element(find.byType(PlayerView));
    final audio = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(audioStateProvider.notifier);
    player.loaded.complete();
    audio.updatePlaybackState(
      _state(completed: false, positionMs: 1, playing: true),
    );
    await tester.pump();
    await tester.pump();
    player.prepare(_welcome.copyWith(trackId: 'other'));
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('Replacement')),
        ),
      ),
    );
    audio.updatePlaybackState(_state(completed: true, positionMs: 48024));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Replacement'), findsOneWidget);
    expect(find.byType(EndScreenView), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('unseekable Resume keeps Retry and offers an explicit start', (
    tester,
  ) async {
    final request = _welcome.copyWith(startPositionMs: 23000);
    final player = _RetryPlayer(request);
    await tester.pumpWidget(
      PreviewShell(
        prefs: prefsDark,
        overrides: [
          playerProvider.overrideWith(() => player),
          sleepTimerEngineProvider.overrideWithValue(_SleepEngine()),
          cueScopeForRequestProvider.overrideWith(
            (ref, request) async => const CueScope(CueKind.practice),
          ),
          audioStateProvider.overrideWith(AudioStateNotifier.new),
          backgroundSoundsNotifierProvider.overrideWith(
            _SilentBackgroundSounds.new,
          ),
          statsProvider.overrideWith(_Stats.new),
          reviewServiceProvider.overrideWithValue(_Review()),
        ],
        child: const PlayerView(skipCustomize: true),
      ),
    );
    await tester.pump();
    for (var count = 1; count <= 2; count++) {
      await tester.pump(AndroidPlaybackStart.budget);
      await tester.pump();
      expect(player.requests, List.filled(count, request));
      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('From the beginning'), findsOneWidget);
      if (count == 1) {
        await tester.tap(find.text('Retry'));
        await tester.pump();
        await tester.pump();
      }
    }
    await tester.tap(find.text('From the beginning'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(player.requests.last.startPositionMs, 0);
    expect(player.requests.last.fileId, request.fileId);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('From the beginning'), findsNothing);
    player.accepted = true;
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();
    expect(player.requests.map((r) => r.startPositionMs), [23000, 23000, 0, 0]);
    expect(find.byType(PlayerScreenLayout), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  for (final scenario in [
    'recording',
    'timer',
    'replacement',
    'pending',
    'download',
    'cleared',
  ]) {
    final timer = scenario == 'timer';
    final pending = scenario == 'pending';
    final download = scenario == 'download';
    final cleared = scenario == 'cleared';
    final replacement =
        scenario == 'replacement' || pending || download || cleared;
    final next = download || cleared
        ? _welcome
        : _welcome.copyWith(trackId: 'timer-60');
    testWidgets(
      timer
          ? 'a timed-out timer with countdown can Retry'
          : pending
          ? 'Back from a Timer replacing a pending recording offers Retry'
          : cleared
          ? 'Retry after a failed Resume respects a later Downloads clear'
          : download
          ? 'Retry after rejection resumes a newer play from Downloads'
          : replacement
          ? 'Retry reclaims the recording after Open Timer and Back'
          : 'Android rejection shows Retry for the same session',
      (tester) async {
        final request = timer
            ? _welcome.copyWith(
                trackId: 'timer-60',
                fileId: 'timer-countdown-60000',
                duration: 60000,
              )
            : cleared
            ? _welcome.copyWith(startPositionMs: 754000)
            : _welcome;
        final player = _RetryPlayer(request)..seekable = download;
        final store = _DisplacedStore(hasPoint: download)..lookup.complete();
        final sleep = _SleepEngine();
        var clock = DateTime(2026, 11, 25, 23);
        await tester.pumpWidget(
          PreviewShell(
            prefs: {
              ...prefsDark,
              if (timer) 'cues.v1.practice': '{"countdownSeconds":5}',
            },
            overrides: [
              playerProvider.overrideWith(() => player),
              playbackPositionTrackerProvider.overrideWithValue(
                PlaybackPositionTracker(store, parentsOf: (_) async => []),
              ),
              sleepTimerEngineProvider.overrideWithValue(sleep),
              cueScopeForRequestProvider.overrideWith(
                (ref, request) async => const CueScope(CueKind.practice),
              ),
              audioStateProvider.overrideWith(AudioStateNotifier.new),
              backgroundSoundsNotifierProvider.overrideWith(
                _SilentBackgroundSounds.new,
              ),
              statsProvider.overrideWith(_Stats.new),
              reviewServiceProvider.overrideWithValue(_Review()),
            ],
            child: const PlayerView(skipCustomize: true),
          ),
        );
        await tester.pump();
        if (scenario == 'recording') {
          final timer = ProviderScope.containerOf(
            tester.element(find.byType(PlayerView)),
          ).read(sleepTimerProvider.notifier);
          timer.now = () => clock;
          await timer.setMinutes(5);
          expect(sleep.armed, const Duration(minutes: 5));
        }
        if (!pending) {
          await tester.pump(
            timer || cleared
                ? AndroidPlaybackStart.budget
                : const Duration(seconds: 1),
          );
          await tester.pump();
          expect(find.text('Retry'), findsOneWidget);
          expect(find.byType(PlayerScreenLayout), findsNothing);
        }
        expect(player.requests, [request]);

        if (replacement) {
          player.accepted = true;
          final navigator = Navigator.of(
            tester.element(find.byType(PlayerView)),
          );
          player.prepare(next);
          unawaited(
            navigator.push<void>(
              MaterialPageRoute(
                builder: (_) => const PlayerView(skipCustomize: true),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          navigator.pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(player.requests.last.trackId, next.trackId);
          expect(find.text('Retry'), findsOneWidget);
        }
        if (scenario == 'recording') {
          await sleep.cancel(); // Android abortStart stops native Sleep.
          clock = clock.add(const Duration(minutes: 1));
        }
        player.accepted = true;
        await tester.tap(find.text('Retry'));
        await tester.pump();
        await tester.pump();
        if (replacement) {
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.byType(PlayerView, skipOffstage: false), findsOneWidget);
        }
        expect(player.requests, [
          request,
          if (replacement) next,
          cleared
              ? _welcome
              : download
              ? request.copyWith(startPositionMs: 754000)
              : request,
        ]);
        expect(find.text('Retry'), findsNothing);
        if (scenario == 'recording') {
          expect(sleep.armed, const Duration(minutes: 4));
        }
        expect(find.byType(PlayerScreenLayout), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      },
    );
  }
}

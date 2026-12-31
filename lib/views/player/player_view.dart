import 'package:medito/providers/cues/cue_runtime_provider.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/providers/cues/cue_settings_provider.dart';
import 'package:medito/services/audio/native_cue_controller.dart';
import 'package:medito/views/cues/customize_sheet.dart';
import 'package:medito/providers/player/sleep_timer_provider.dart';
import 'package:medito/views/timer/start_timer.dart' show timerCueScope;
import 'package:medito/providers/meditation/track_provider.dart';
import 'package:medito/models/pack/pack_model.dart';
import 'package:medito/providers/library/library_providers.dart';
// ignore_for_file: use_build_context_synchronously

import 'package:medito/models/soundscape/sound_mix.dart';

import 'dart:async';

import 'package:medito/widgets/adaptive/adaptive_player_layout.dart';
import 'package:medito/models/player/playback_request.dart';

import 'dart:io';

import 'package:medito/constants/constants.dart';
import 'package:medito/exceptions/app_error.dart';
import 'package:medito/models/local_all_stats.dart';
import 'package:medito/models/timer/timer_session.dart';
import 'package:medito/utils/stats_updater.dart' show handleStats;
import 'package:medito/utils/logger.dart';
import 'package:medito/utils/resume_request.dart';
import 'package:medito/utils/pending_end_screen.dart';
import 'package:medito/utils/utils.dart';
import 'package:medito/providers/providers.dart';
import 'package:medito/providers/stats_provider.dart';
import 'package:medito/views/end_screen/end_screen_view.dart';
import 'package:medito/views/player/session_completion_gate.dart';
import 'package:medito/models/attribution/source_attribution.dart';
import 'package:medito/views/player/widgets/artist_title_widget.dart';
import 'package:medito/views/player/widgets/autoplay_control.dart';
import 'package:medito/widgets/attribution_notice.dart';
import 'package:medito/widgets/art/art_cover.dart';
import 'package:medito/widgets/art/art_subject.dart';
import 'package:medito/widgets/cover_art.dart';
import 'package:medito/views/player/widgets/bottom_actions/player_action_bar.dart';
import 'package:medito/views/player/widgets/duration_indicator_widget.dart';
import 'package:medito/views/player/widgets/stopwatch_elapsed_widget.dart';
import 'package:medito/views/player/widgets/player_buttons/player_buttons_widget.dart';
import 'package:medito/views/player/widgets/mark_above.dart';
import 'package:medito/views/player/widgets/player_mark.dart';
import 'package:medito/views/player/widgets/sleep_timer_control.dart';
import 'package:medito/services/audio/session_bell_preview.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../providers/background_sounds/background_sounds_notifier.dart';
import '../../providers/soundscape/soundscape_provider.dart';
import '../../widgets/errors/medito_error_widget.dart';

/// Whether the player's sound button shows sound playing (its spinning
/// disc): the Sounds mixer (which follows the session's play/pause itself),
/// or, while the session plays, the legacy ambient layer or a Rhythm pulse.
/// The pulse counts so a timer whose only sound is its rhythm spins too
/// (owner, 14 Nov: "show the spinning-disc sound icon inside the timer
/// player too").
bool isPlayerSoundActive({
  required bool sessionPlaying,
  required bool legacyAmbient,
  required bool mixerPlaying,
  bool rhythm = false,
}) => mixerPlaying || (sessionPlaying && (legacyAmbient || rhythm));

/// Whether the countdown screen covers the player. It shows from the moment
/// a countdown is expected (owner, 14 Nov: "It should go straight from one
/// to the other"), before the native side has started counting, so the
/// player never flashes between Start and the countdown.
bool showCountdownCover({
  required int countdownMs,
  required bool countdownExpected,
}) => countdownMs > 0 || countdownExpected;

/// The seconds the countdown screen shows: the native countdown's, or the
/// whole of it while that has not begun.
int countdownCoverSeconds({
  required int countdownMs,
  required int configuredSeconds,
}) => countdownMs > 0 ? (countdownMs / 1000).ceil() : configuredSeconds;

class PlayerView extends ConsumerStatefulWidget {
  const PlayerView({super.key, this.skipCustomize = false, this.preparation});

  final Object? preparation;
  static final _retire = Expando<VoidCallback>();

  // Reserve the live player's Stop before reading the replacement's place.
  // prepareRoute checks the same owner again after the asynchronous read.
  static Future<PlaybackRequest> resumeRequest(
    ModalRoute<dynamic>? source,
    WidgetRef ref,
    PlaybackRequest request,
    Object expected,
  ) {
    if (source?.isCurrent == false ||
        !identical(expected, ref.read(playerProvider.notifier).preparation)) {
      throw StateError('Playback was replaced');
    }
    _retire[expected]?.call();
    return withResumePosition(ref, request);
  }

  // Two lookups from one screen may finish frames apart. Once that
  // screen is covered, a late result must not replace the active player.
  static MaterialPageRoute<void>? prepareRoute(
    ModalRoute<dynamic>? source,
    PlayerProvider player,
    PlaybackRequest request, {
    required Object expected,
    bool restart = false,
    bool skipCustomize = false,
  }) {
    if (source?.isCurrent == false ||
        !identical(expected, player.preparation)) {
      return null;
    }
    // A deep link can open another player above a live recording. Retire
    // it while it still owns stop, even if the next Customize is cancelled.
    _retire[expected]?.call();
    // Only an explicit choice changes the starting point. Opening the route
    // must never erase a saved place, even if the next attempt fails.
    player.prepare(restart ? request.copyWith(startPositionMs: 0) : request);
    final owner = player.preparation;
    return MaterialPageRoute<void>(
      builder: (_) =>
          PlayerView(preparation: owner, skipCustomize: skipCustomize),
    );
  }

  final bool skipCustomize;

  @override
  ConsumerState<PlayerView> createState() => _PlayerViewState();
}

class _PlayerViewState extends ConsumerState<PlayerView>
    with WidgetsBindingObserver {
  bool _endScreenOpened = false;
  bool _isClosing = false;
  bool _popped = false;
  late Object _preparation;
  static Object? _pendingOwner;

  bool _retired = false;
  bool get _ownsPreparation =>
      mounted &&
      !_retired &&
      identical(ref.read(playerProvider.notifier).preparation, _preparation);
  // Set when play() throws (e.g. offline, native audio failed to start). The
  // caller no longer awaits play() before navigating — we own starting
  // playback here — so this is how a start failure surfaces to the user.
  AppError? _startError;
  PlaybackRequest? _retryRequest;
  bool _readingPosition = false;

  /// Whether playback has actually started on this screen. Until it has, the
  /// play button shows a spinner regardless of the shared audio state, which
  /// can still hold the previous session's values or briefly read "loaded but
  /// not playing" between load and play — both made the button flicker
  /// play → spinner → pause on open.
  bool _playbackStarted = false;
  Timer? _playbackStartFallback;
  Timer? _countdownPoll;
  Duration? _pollEvery;
  int _countdownMs = 0;
  bool _foreground = true;
  bool _cueStateFailed = false;
  bool _countdownExpected = false;
  int _countdownSeconds = 0;
  bool _skipCountdownPending = false;
  CueScope? _cueScope;
  ProviderSubscription<CueSettings>? _cueSubscription;
  bool _customized = false;
  bool _playRequested = false;
  // A stopped queue can share both IDs with a new timer. Wait for a fresh
  // position after play has accepted this request, even on a warm restart.
  Object? _timerStateAtLoad;
  bool _dndRequested = false;
  bool _autoplayPending = false;
  bool _finishing = false;
  bool _cancelAutoplay = false;

  /// Keeps a previous session's completed state from opening the end screen.
  final _completionGate = SessionCompletionGate();
  // Snapshot of stats taken when the player opens, before the session can
  // affect them. EndScreenView uses this as the "before" value so its
  // AnimatedSwitcher actually animates from old streak -> new streak.
  LocalAllStats? _statsAtSessionStart;
  // Read once: dispose() clears the pending end screen and may not use ref.
  late final SharedPreferences _prefs;

  @override
  void initState() {
    super.initState();
    _preparation =
        widget.preparation ?? ref.read(playerProvider.notifier).preparation;
    if (_ownsPreparation) {
      _retryRequest = ref.read(playerProvider);
      PlayerView._retire[_preparation] = _retirePlayback;
    }
    PendingEndScreen.playerMounted();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _prefs = ref.read(sharedPreferencesProvider);
    _statsAtSessionStart = ref.read(statsProvider).value;
    // Bells are remembered per scope (on by default for a timer, off under
    // tracks); set before _initializePlayer restores them.
    ref
        .read(backgroundSoundsNotifierProvider.notifier)
        .setTimerScope(ref.read(playerProvider)?.isTimer ?? false);
    // A listener rather than build(): build only sees the latest value, and a
    // not-completed reading between two completed ones must still arm the gate.
    ref.listenManual(audioStateProvider.select((s) => s.isCompleted), (
      _,
      isCompleted,
    ) {
      if (!_ownsPreparation || _popped || _isClosing) return;
      _completionGate.completionChanged(isCompleted);
      // Here, not in build(): with the screen locked no frame is built, and
      // the end of a session must still start autoplay.
      if (!_finishing &&
          _completionGate.isSessionComplete(ref.read(audioStateProvider))) {
        unawaited(_finishOrAutoplay());
      }
    });
    // The voice reaching its end is when an extension may begin.
    ref.listenManual(
      audioStateProvider.select(
        (s) => s.duration > 0 && s.position >= s.duration - 1000,
      ),
      (_, _) => _syncCuePoll(),
    );
    // A timer goes straight to its countdown: no first frame of the player.
    final request = ref.read(playerProvider);
    if (request != null && request.isTimer) {
      _expectCountdown(ref.read(cueSettingsProvider(timerCueScope)));
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ownsPreparation || _popped) return;
      // A new player is a new listen: no sleep timer carried over.
      unawaited(ref.read(sleepTimerProvider.notifier).cancel());
      _startPlayback();
    });
  }

  /// Covers the player with the countdown before the native side starts it,
  /// where it will (Android and iOS run the countdown natively).
  void _expectCountdown(CueSettings settings) {
    _countdownSeconds = settings.countdownSeconds;
    _countdownExpected =
        settings.countdownSeconds > 0 && (Platform.isAndroid || Platform.isIOS);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    // Back on screen: read once, in case the countdown or extension moved meanwhile.
    if (_foreground && _playRequested && !_cueStateFailed) {
      if (Platform.isAndroid || Platform.isIOS) unawaited(_pollCueState());
    }
    _syncCuePoll();
  }

  /// A guided session's added silence (Extend and the Ending bell's).
  int _extraMs(PlaybackRequest request) {
    final scope = _cueScope;
    if (request.isTimer || scope == null) return 0;
    return ref.watch(cueSettingsProvider(scope)).extraMinutes * 60000;
  }

  /// Polls the native cue state only while this screen is in the foreground
  /// and a countdown or the extension runs or may begin, or the session has
  /// added silence: the seek bar says "Silence" while a hold or the tail
  /// runs, and only the native phase knows when one does.
  void _syncCuePoll() {
    final audio = ref.read(audioStateProvider);
    final phase = ref.read(cueRuntimeProvider).phase;
    final request = ref.read(playerProvider);
    final scope = _cueScope;
    final silenceExpected =
        request != null &&
        !request.isTimer &&
        scope != null &&
        ref.read(cueSettingsProvider(scope)).extraMinutes > 0;
    final wanted =
        (Platform.isAndroid || Platform.isIOS) &&
        mounted &&
        _playRequested &&
        !_cueStateFailed &&
        shouldPollCueState(
          foreground: _foreground,
          phase: phase,
          countdownExpected: _countdownExpected,
          voiceAtEnd:
              audio.duration > 0 && audio.position >= audio.duration - 1000,
          silenceExpected: silenceExpected,
        );
    final voiceAtEnd =
        audio.duration > 0 && audio.position >= audio.duration - 1000;
    final every =
        phase == 'countdown' ||
            phase == 'extension' ||
            _countdownExpected ||
            voiceAtEnd
        ? const Duration(milliseconds: 200)
        // A hold's beginning and end, seen within half a second.
        : const Duration(milliseconds: 500);
    if (!wanted) {
      _countdownPoll?.cancel();
      _countdownPoll = null;
      _pollEvery = null;
    } else if (_countdownPoll == null || _pollEvery != every) {
      _countdownPoll?.cancel();
      _pollEvery = every;
      _countdownPoll = Timer.periodic(every, (_) => unawaited(_pollCueState()));
    }
  }

  Future<void> _pollCueState() async {
    final owner = _preparation;
    bool current() =>
        _ownsPreparation &&
        identical(owner, _preparation) &&
        !_popped &&
        !_isClosing &&
        _playRequested;
    if (!current()) return;
    try {
      final cueState = await NativeCueController.state();
      if (!current()) return;
      ref.read(cueRuntimeProvider.notifier).updateFromMap(cueState);
      // The screen may have missed the whole countdown while locked.
      // Resume can go straight into a hold or tail without playing voice.
      final phase = cueState['phase'];
      var changed = false;
      if (phase == 'countdown' && _skipCountdownPending) {
        _skipCountdownPending = false;
        unawaited(NativeCueController.skipCountdown());
      }
      if (_countdownExpected &&
          (phase == 'countdown' ||
              phase == 'hold' ||
              phase == 'extension' ||
              (phase == 'playing' && ref.read(audioStateProvider).isPlaying))) {
        _countdownExpected = false;
        changed = true;
      }
      final remaining =
          (cueState['countdownRemainingMs'] as num?)?.toInt() ?? 0;
      if (remaining != _countdownMs || changed) {
        setState(() => _countdownMs = remaining);
      }
      _syncCuePoll();
    } catch (e) {
      if (!current()) return;
      AppLogger.e('CUES', 'Countdown state unavailable: $e');
      _cueStateFailed = true;
      if (mounted) {
        // Nothing will say when the countdown ends: show the player.
        setState(() {
          _countdownExpected = false;
          _countdownMs = 0;
        });
        _syncCuePoll();
      }
    }
  }

  /// Starts playback for the request the caller prepared. Runs here (rather
  /// than at the call site, awaited before navigation) so the screen opens
  /// instantly and shows a loading state while the audio spins up. A failure
  /// flips [_startError] so build() can show a retryable error instead of a
  /// silent, stuck player.
  Future<void> _startPlayback() async {
    if (!_ownsPreparation) return;
    final request = ref.read(playerProvider);
    if (request == null || _popped || _isClosing) return;
    _retryRequest = request;
    final owner = _preparation;
    bool ownsStart() =>
        _ownsPreparation &&
        identical(owner, _preparation) &&
        !_popped &&
        !_isClosing &&
        identical(ref.read(playerProvider), request);
    _timerStateAtLoad = null;
    _completionGate.reset();
    ref.read(cueRuntimeProvider.notifier).reset();
    try {
      // Resolved afresh for each start: the course a session was opened from
      // can change between two plays of the same request.
      ref.invalidate(cueScopeForRequestProvider(request));
      final scope = await ref.read(cueScopeForRequestProvider(request).future);
      if (!ownsStart()) return;
      _cueScope = scope;
      // The backdrop's course art and Autoplay follow the resolved course.
      setState(() {});
      final settings = ref.read(cueSettingsProvider(_cueScope!));
      if (!_customized &&
          !widget.skipCustomize &&
          !request.isTimer &&
          !settings.hideBeforePractice) {
        _customized = true;
        final start = await showCustomizeSheet(
          context,
          request: request,
          beforeStart: true,
        );
        if (!ownsStart()) return;
        if (!start) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (ownsStart()) Navigator.of(context).pop();
          });
          return;
        }
      }
      if (mounted) {
        setState(
          () => _expectCountdown(ref.read(cueSettingsProvider(_cueScope!))),
        );
      }
    } catch (e, st) {
      AppLogger.e('CUES', 'Could not load customization', e, st);
      if (ownsStart()) {
        _stopAudio();
        setState(() => _startError = const UnknownError());
      }
      return;
    }
    // So the end screen can be rebuilt if the app is killed before this
    // session's completion gets to open it.
    _pendingOwner = owner;
    unawaited(PendingEndScreen.start(_prefs, request, _statsAtSessionStart));
    try {
      _playRequested = true;
      await ref.read(playerProvider.notifier).play(request);
      // Back can cancel a pending start while this route is still mounted.
      if (!ownsStart() || !_playRequested) return;
      if (!request.isTimer && ref.read(sleepTimerProvider).endsAt != null) {
        unawaited(ref.read(sleepTimerProvider.notifier).rearmAfterStart());
      }
      if (request.isTimer) _timerStateAtLoad = ref.read(audioStateProvider);
      _completionGate.trackLoaded(
        isCompleted: ref.read(audioStateProvider).isCompleted,
      );
      // If audio never reports playing (e.g. an interruption right at start),
      // stop waiting and show the play button so the user can start it.
      _playbackStartFallback?.cancel();
      _playbackStartFallback = Timer(const Duration(seconds: 3), () {
        if (ownsStart() && !_playbackStarted) {
          setState(() => _playbackStarted = true);
        }
      });
      _cueSubscription?.close();
      _cueSubscription = ref.listenManual(cueSettingsProvider(_cueScope!), (
        previous,
        settings,
      ) {
        if (!ownsStart()) return;
        unawaited(
          ref
              .read(playerProvider.notifier)
              .updateCueSettings(settings)
              .catchError((Object e) {
                AppLogger.e('CUES', 'Could not update cues: $e');
              }),
        );
        ref
            .read(backgroundSoundsNotifierProvider.notifier)
            .applyCueSettings(settings);
        // Extend moved into (or out of) the pauses: start or stop watching for rests.
        _syncCuePoll();
        // A new Background sound choice for this scope plays at once.
        if (previous?.soundscape != settings.soundscape) {
          _playSessionSounds(
            _cueScope?.kind != CueKind.talks,
            settings.soundscapeSelection,
          );
        }
      });
      _countdownPoll?.cancel();
      _countdownPoll = null;
      _cueStateFailed = false;
      // The countdown starts once the voice is ready, however long that takes:
      // keep looking until it is seen.
      _expectCountdown(ref.read(cueSettingsProvider(_cueScope!)));
      _syncCuePoll();
      // The native service must be ready before restoring background audio.
      if (mounted && !_isClosing) unawaited(_initializePlayer());
    } catch (e, st) {
      if (!ownsStart() || !_playRequested) return;
      AppLogger.e('PLAYER', 'Failed to start playback', e, st);
      // Android already aborted this attempt. On iOS retain the existing
      // stop-on-Back behavior if a resume seek failed after playback began.
      _releaseDnd();
      if (!Platform.isIOS) {
        _playRequested = false;
        // Android aborted the players, but a failed autoplay can still
        // own the Dart mixer from the previous session.
        if (Platform.isAndroid &&
            ref.exists(backgroundSoundsNotifierProvider)) {
          ref
              .read(backgroundSoundsNotifierProvider.notifier)
              .stopBackgroundSound();
        } else if (ref.exists(soundscapeProvider)) {
          ref.read(soundscapeProvider.notifier).endSession();
        }
      }
      _countdownPoll?.cancel();
      _countdownPoll = null;
      _countdownExpected = false;
      _skipCountdownPending = false;
      setState(() => _startError = e is AppError ? e : const UnknownError());
    }
  }

  void _skipCountdown() {
    if (_countdownMs > 0) {
      unawaited(NativeCueController.skipCountdown());
      return;
    }
    // Not begun natively yet: skip it as soon as it does, and show the
    // player now.
    setState(() {
      _skipCountdownPending = true;
      _countdownExpected = false;
    });
  }

  Future<void> _retryPlayback({bool restart = false}) async {
    var request = _retryRequest;
    if ((_startError == null && _ownsPreparation) ||
        request == null ||
        _popped ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    // Open Timer can push another player from the error screen. A deliberate
    // Retry after Back belongs to this route's failed recording.
    final player = ref.read(playerProvider.notifier);
    // A late Stop may have landed even before a source failure, without a
    // replacement ever taking this route's preparation.
    if (restart || !_ownsPreparation || player.resumeChanged) {
      final expected = player.preparation;
      // Downloads can play this same file even while the rejected route
      // stays on the stack. Recheck every displaced recording on Retry.
      if (!restart && !request.isTimer) {
        if (_readingPosition) return;
        setState(() => _readingPosition = true);
        try {
          request = await PlayerView.resumeRequest(
            ModalRoute.of(context),
            ref,
            request,
            expected,
          );
        } catch (e) {
          // A read failure is not permission to start at zero.
          AppLogger.w('PLAYER', 'Could not read the current bookmark: $e');
          return;
        } finally {
          if (mounted) setState(() => _readingPosition = false);
        }
      }
      if (!mounted || _popped || _isClosing) return;
      // Reusing this State would also reuse its cancelled interlude,
      // polling, completion gate and continuations for the old recording.
      final route = PlayerView.prepareRoute(
        ModalRoute.of(context),
        player,
        request,
        expected: expected,
        restart: restart,
        skipCustomize: widget.skipCustomize || _customized,
      );
      if (route != null) {
        unawaited(Navigator.of(context).pushReplacement<void, void>(route));
      }
      return;
    }
    setState(() {
      _startError = null;
      _playbackStarted = false;
    });
    _startPlayback();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _precacheCurrentTrackImage();
  }

  @override
  void dispose() {
    // Gone with this screen either way: the end screen opened, or the
    // session was closed before it finished.
    PlayerView._retire[_preparation] = null;
    PendingEndScreen.playerUnmounted();
    WidgetsBinding.instance.removeObserver(this);
    if (identical(_pendingOwner, _preparation)) {
      _pendingOwner = null;
      unawaited(PendingEndScreen.clear(_prefs));
    }
    _playbackStartFallback?.cancel();
    _countdownPoll?.cancel();
    _cueSubscription?.close();
    _cancelAutoplay = true;
    super.dispose();
  }

  void _precacheCurrentTrackImage() {
    final currentlyPlayingTrack = ref.read(playerProvider);
    if (currentlyPlayingTrack != null) {
      _precacheImage(
        shownCoverUrl(
          singleArt(currentlyPlayingTrack.trackId),
          currentlyPlayingTrack.coverUrl,
        ),
      );
    }
  }

  void _precacheImage(String imageUrl) {
    if (imageUrl.isNotEmpty && Uri.tryParse(imageUrl)?.hasScheme == true) {
      try {
        final networkImage = NetworkImage(imageUrl);
        // onError, not catchError: without it a failed load is reported to
        // FlutterError, and the backdrop falls back to the art anyway.
        unawaited(
          precacheImage(
            networkImage,
            context,
            onError: (error, _) => AppLogger.d(
              'PlayerView',
              'Failed to precache image: \$imageUrl, error: \$error',
            ),
          ),
        );
      } catch (e) {
        AppLogger.d(
          'PlayerView',
          'Failed to create or precache image: \$imageUrl, error: \$e',
        );
      }
    }
  }

  Future<void> _initializePlayer() async {
    final scope = _cueScope;
    if (scope != null) {
      ref
          .read(backgroundSoundsNotifierProvider.notifier)
          .applyCueSettings(ref.read(cueSettingsProvider(scope)));
    }
    // The session's soundscape follows the same Practice/Talks scope as its
    // cues (a course's classification wins over the recording's label).
    final practice =
        (scope?.kind ??
            (ref.read(playerProvider)?.hasBackgroundSound ?? false
                ? CueKind.practice
                : CueKind.talks)) ==
        CueKind.practice;
    // A start that named its own background sound (a preset from Home)
    // plays it; otherwise the scope's Customize choice, else the default.
    _playSessionSounds(
      practice,
      ref.read(playerProvider)?.soundscapeSelection ??
          (scope == null
              ? null
              : ref.read(cueSettingsProvider(scope)).soundscapeSelection),
    );

    // The notifier checks permission and the user's preference. Enqueue
    // now so a handoff always releases after this request.
    if (Platform.isAndroid && _ownsPreparation && !_popped && !_isClosing) {
      _dndRequested = true;
      await ref.read(dndProvider.notifier).setDndMode(true);
    }
  }

  void _releaseDnd() {
    if (!_dndRequested) return;
    _dndRequested = false;
    unawaited(ref.read(dndProvider.notifier).setDndMode(false));
  }

  @override
  Widget build(BuildContext context) {
    final currentlyPlayingTrack = ref.watch(playerProvider);

    ref.listen(playerProvider.select((p) => p?.coverUrl), (_, next) {
      if (next != null) {
        _precacheImage(next);
      }
    });

    if (currentlyPlayingTrack == null) {
      return MeditoErrorWidget(
        error: const UnknownError(),
        onTap: () => Navigator.pop(context),
      );
    }

    // A Timer deep link can replace a player during startup. Back must
    // offer a fresh attempt for this recording, not the Timer's controls.
    final failure =
        _startError ??
        (!_ownsPreparation && _retryRequest != null
            ? const UnknownError()
            : null);
    if (failure case final error?) {
      return PopScope<void>(
        onPopInvokedWithResult: _onPop,
        child: _readingPosition
            ? const Center(child: CircularProgressIndicator())
            : MeditoErrorWidget(
                error: error,
                onTap: _retryPlayback,
                onStartFromBeginning:
                    error is TimeoutError &&
                        Theme.of(context).platform == TargetPlatform.android &&
                        (_retryRequest?.startPositionMs ?? 0) > 0 &&
                        !_retryRequest!.isTimer
                    ? () => _retryPlayback(restart: true)
                    : null,
              ),
      );
    }

    final isPlaying = ref.watch(audioStateProvider.select((s) => s.isPlaying));
    ref.listen(audioStateProvider.select((s) => s.isPlaying), (_, playing) {
      if (playing && !_playbackStarted) {
        _playbackStartFallback?.cancel();
        setState(() => _playbackStarted = true);
      }
    });

    // The transport (play/pause + progress) is genuinely loading until the
    // native player reports it's playing or knows the duration. Everything
    // else on screen is already final, so only the play button shows a spinner.
    // Buffering (initial spin-up OR a mid-session re-buffer on a slow network)
    // counts as loading too — the spinner in place of the play button is the
    // right signal there, so we don't gate it to the start.
    final audioState = ref.watch(audioStateProvider);
    final isAudioLoading =
        !audioState.isCompleted &&
        (!_playbackStarted || audioState.isBuffering);
    final l10n = AppLocalizations.of(context)!;
    final countdown =
        showCountdownCover(
          countdownMs: _countdownMs,
          countdownExpected: _countdownExpected,
        )
        ? countdownCoverSeconds(
            countdownMs: _countdownMs,
            configuredSeconds: _countdownSeconds,
          )
        : null;

    return PopScope<void>(
      onPopInvokedWithResult: _onPop,
      child: Stack(
        children: [
          PlayerScreenLayout(
            currentlyPlayingTrack: currentlyPlayingTrack,
            isPlaying: isPlaying,
            isAudioLoading: isAudioLoading,
            isBackgroundSoundSelected: _isBackgroundSoundSelected(),
            onPlayPausePressed: onPlayPausePressed,
            onSpeedChanged: (speed) =>
                ref.read(playerProvider.notifier).setSpeed(speed),
            onClosePressed: () => _handleClose(),
            onEndSession: _endTimerSession,
            courseId: _cueScope?.courseId,
            autoplayScope:
                !currentlyPlayingTrack.isTimer && _cueScope?.courseId != null
                ? _cueScope
                : null,
            extraMs: _extraMs(currentlyPlayingTrack),
          ),
          if (countdown != null)
            Positioned.fill(
              child: Material(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: SafeArea(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '$countdown',
                          semanticsLabel: l10n.customizeSecondsSpoken(
                            countdown,
                          ),
                          style: Theme.of(context).textTheme.displayLarge,
                        ),
                        const SizedBox(height: 24),
                        TextButton(
                          onPressed: _skipCountdown,
                          child: Text(l10n.playerSkipCountdown),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_autoplayPending)
            Positioned.fill(
              child: Material(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(l10n.playerNextSession),
                      const SizedBox(height: 16),
                      TextButton(
                        onPressed: () {
                          _cancelAutoplay = true;
                          _stopAudio();
                          _openEndScreen();
                        },
                        child: Text(l10n.timerEndSession),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _finishOrAutoplay() async {
    _finishing = true;
    final request = ref.read(playerProvider);
    final scope = _cueScope;
    final settings = scope == null
        ? null
        : ref.read(cueSettingsProvider(scope));
    // A sleep timer set to the end of the track ends here.
    final sleepAtEnd = ref.read(sleepTimerProvider).endOfTrack;
    if (request == null ||
        request.isTimer ||
        sleepAtEnd ||
        settings?.autoplay != true ||
        scope?.courseId == null) {
      _releaseInterlude();
      _openEndScreen();
      return;
    }
    _autoplayPending = true;
    if (mounted) setState(() {});
    try {
      // The course as its page shows it (kept until its sources change), so a
      // personal course does not re-read every session from its source here.
      final courseId = scope!.courseId!;
      final pack = await ref.read(packDataProvider(packId: courseId).future);
      // The listener may have left, or started another session, meanwhile:
      // a late interlude must not hold that one.
      if (!_ownsPreparation || _cancelAutoplay || _isClosing) return;
      // A session its source no longer has is skipped, as on the course page.
      final items = pack.playableTracks;
      final index = items.indexWhere((item) => item.id == request.trackId);
      if (index < 0 || index + 1 >= items.length) {
        _releaseInterlude();
        _openEndScreen();
        return;
      }
      if (Platform.isAndroid) {
        await NativeCueController.holdInterlude(settings!.interludeSeconds);
      } else if (Platform.isIOS) {
        await iosAudioHandler.waitForInterlude(settings!.interludeSeconds);
      } else {
        await Future<void>.delayed(
          Duration(seconds: settings!.interludeSeconds),
        );
      }
      if (!_ownsPreparation || _cancelAutoplay || _isClosing) return;
      final track = await ref.read(
        tracksProvider(trackId: items[index + 1].id).future,
      );
      if (!_ownsPreparation || _cancelAutoplay || _isClosing) return;
      // The next session belongs to this course too, for its cue scope and
      // for Continue.
      try {
        await ref
            .read(libraryStoreProvider)
            .noteSessionContext(track.id, courseId);
      } catch (e, st) {
        AppLogger.e('CUES', 'Could not note the next session\'s course', e, st);
      }
      if (!_ownsPreparation || _cancelAutoplay || _isClosing) return;
      final voice = track.voices.first;
      final next = PlaybackRequest.fromTrack(
        track,
        voice,
        voice.audioFiles.first,
      );
      // Start it now rather than from a new route's first frame: with the
      // screen locked none is built until the user returns, and the native
      // interlude hold is bounded. This screen carries on with the next
      // session; _startPlayback restarts its gate and per-session state.
      _statsAtSessionStart = ref.read(statsProvider).value;
      _customized = true;
      _playbackStarted = false;
      _autoplayPending = false;
      _finishing = false;
      final previous = _preparation;
      ref.read(playerProvider.notifier).prepare(next);
      _preparation = ref.read(playerProvider.notifier).preparation;
      // This same route still owes the previous session its DND release
      // and pending-screen cleanup while the next cue scope is loading.
      PlayerView._retire[previous] = null;
      PlayerView._retire[_preparation] = _retirePlayback;
      if (identical(_pendingOwner, previous)) _pendingOwner = _preparation;
      if (mounted) setState(() {});
      await _startPlayback();
    } catch (e, st) {
      AppLogger.e('CUES', 'Autoplay could not start next session', e, st);
      if (_ownsPreparation && !_cancelAutoplay) {
        _releaseInterlude();
        _openEndScreen();
      }
    }
  }

  /// No autoplay after all: the native side stops holding the interlude it
  /// began at the session end (a no-op when autoplay was off).
  void _releaseInterlude() {
    if (Platform.isAndroid) {
      unawaited(
        NativeCueController.endInterlude().catchError((Object e) {
          AppLogger.e('CUES', 'Could not end the interlude: $e');
        }),
      );
    } else if (Platform.isIOS) {
      unawaited(iosAudioHandler.endInterlude());
    }
  }

  /// End session on a timer: records the time sat so far as a session (a
  /// stopwatch only ever ends this way) and opens the end screen, like a
  /// track finishing. Under a minute it is discarded, like closing a track.
  void _endTimerSession() {
    final request = ref.read(playerProvider);
    if (request == null || !request.isTimer) return;
    if (_endScreenOpened || _isClosing) return;

    if (!_ownsPreparation || _popped) return;
    final sample = ref.read(audioStateProvider);
    if (!_playRequested ||
        _timerStateAtLoad == null ||
        identical(sample, _timerStateAtLoad) ||
        sample.track.id != request.trackId ||
        sample.track.fileId != request.fileId) {
      _handleClose();
      return;
    }
    final elapsed = Duration(seconds: sample.position ~/ 1000);
    final recorded = elapsed >= kMinRecordedTimerSession;

    if (!recorded) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context)!.timerTooShort)),
      );
      _handleClose();
      return;
    }

    // End must stop the native timer even if the phone locks before the
    // replacement route can paint. A second tap cannot record it again.
    _stopAudio();
    // Same path as a native completion, so stats, history, streak, Health,
    // reminders and the home widget all update, offline included.
    unawaited(
      handleStats({
        TypeConstants.trackIdKey: timerSessionId(elapsed),
        TypeConstants.durationIdKey: elapsed.inMilliseconds,
        TypeConstants.fileIdKey: request.fileId,
        TypeConstants.guideIdKey: '',
        TypeConstants.timestampIdKey: DateTime.now().millisecondsSinceEpoch,
      }),
    );

    // A countdown that runs out rings its end cue natively; ending early (or
    // finishing a stopwatch) rings the same Customize end cue, at the bell
    // volume, as the end screen opens.
    final cues = ref.read(
      cueSettingsProvider(_cueScope ?? const CueScope(CueKind.practice)),
    );
    final bell = ref.read(sessionBellPreviewProvider);
    _openEndScreen(
      // Rung just after the player has stopped: on iOS stop() releases the
      // audio session asynchronously, which would clip a bell started in the
      // same frame. The bell's own player reactivates the session.
      afterStop: cues.endSound.isEmpty
          ? null
          : () => Future.delayed(
              const Duration(milliseconds: 400),
              () => bell.play(cues.bellVolume, asset: cues.endSound),
            ),
    );
  }

  /// Practice or Talks: each plays its own soundscape default (both
  /// start with nothing chosen: decision 17), unless Customize chose a [selection]
  /// for the session's scope.
  void _playSessionSounds(bool practice, SoundscapeSelection? selection) {
    ref.read(backgroundSoundsNotifierProvider.notifier)
      ..setSessionKind(
        practice ? SoundscapeSessionKind.practice : SoundscapeSessionKind.talks,
        selection: selection,
      )
      ..playBackgroundSoundFromPref();
  }

  void onPlayPausePressed() {
    final isPlaying = ref.read(audioStateProvider).isPlaying;

    // Control primary track
    ref.read(playerProvider.notifier).playPause();

    // For iOS, we need to explicitly toggle background sound too
    // Android will handle it in the native implementation
    if (Platform.isIOS) {
      ref
          .read(backgroundSoundsNotifierProvider.notifier)
          .togglePlayPause(isPlaying);
    }
  }

  bool _isBackgroundSoundSelected() {
    final bgSoundNotifier = ref.watch(backgroundSoundsNotifierProvider);
    final isPlaying = ref.watch(audioStateProvider.select((s) => s.isPlaying));
    final mixerPlaying = ref.watch(
      soundscapeProvider.select((s) => s.active && s.playing),
    );

    final scope =
        _cueScope ??
        (ref.read(playerProvider)?.isTimer ?? false ? timerCueScope : null);
    final rhythm =
        scope != null &&
        ref.watch(
          cueSettingsProvider(
            scope,
          ).select((c) => c.pulseSound.isNotEmpty && c.pulseVolume > 0),
        );
    return isPlayerSoundActive(
      sessionPlaying: isPlaying,
      legacyAmbient: bgSoundNotifier.hasAnySound,
      mixerPlaying: mixerPlaying,
      rhythm: rhythm,
    );
  }

  void _handleClose({bool shouldPop = true}) {
    if (_isClosing) {
      return;
    }
    _isClosing = true;
    // A readiness reply can beat the next frame, or the phone can lock.
    // Cancel the owned start before queuing navigation.
    _stopAudio();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ownsPreparation || _popped) return;
      _resetState();

      _endScreenOpened = false;

      if (shouldPop && Navigator.canPop(context)) {
        Navigator.pop(context);
      }

      _isClosing = false;
    });
  }

  void _onPop(bool didPop, Object? result) {
    if (!didPop) return;
    _popped = true;
    _resetState();
    _stopAudio();
  }

  // The next route may never open (Back or a failed bookmark lookup).
  // Leave this screen retryable and disarm its listeners immediately.
  void _retirePlayback() {
    if (!_ownsPreparation || _popped) return;
    _stopAudio();
    PlayerView._retire[_preparation] = null;
    _playbackStartFallback?.cancel();
    _countdownPoll?.cancel();
    _cueSubscription?.close();
    _cueSubscription = null;
    setState(() => _retired = true);
  }

  void _stopAudio() {
    if (!_ownsPreparation) return;
    _releaseDnd();
    if (!_playRequested) return;
    _playRequested = false;
    // Leaving during an autoplay interlude: the native hold goes now.
    if (_autoplayPending) {
      // Back skips _handleClose, so nothing else marks this as left: the
      // released interlude must not go on to start the next session.
      _cancelAutoplay = true;
      _releaseInterlude();
    }
    ref.read(playerProvider.notifier).stop();
    unawaited(ref.read(sleepTimerProvider.notifier).cancel());
    ref.read(backgroundSoundsNotifierProvider.notifier).stopBackgroundSound();
  }

  void _resetState() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ownsPreparation) return;
      ref.read(audioStateProvider.notifier).resetState();
    });
  }

  void _openEndScreen({VoidCallback? afterStop}) {
    if (!_ownsPreparation || _popped || _isClosing) return;
    final owner = _preparation;
    // The end screen waits for a frame, and none comes while the screen is
    // locked. The mix must not wait with it: end its session now, so it
    // finishes its fade and releases the audio output.
    if (mounted &&
        ref.read(audioStateProvider).isCompleted &&
        ref.exists(soundscapeProvider)) {
      ref.read(soundscapeProvider.notifier).endSession();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ownsPreparation ||
          !identical(owner, _preparation) ||
          _popped ||
          _isClosing) {
        return;
      }
      if (!_endScreenOpened) {
        final endedNatively = ref.read(audioStateProvider).isCompleted;
        unawaited(ref.read(sleepTimerProvider.notifier).cancel());
        _resetState();
        // Native teardown owns the end bell tail; stopping here cuts it off.
        // The soundscape is not part of that teardown. It began fading out
        // when the voice stopped (the mixer fades before it pauses); ending
        // its session here lets that fade finish, then stops it.
        if (!endedNatively) {
          _stopAudio();
        } else if (ref.exists(soundscapeProvider)) {
          ref.read(soundscapeProvider.notifier).endSession();
        }
        afterStop?.call();
        final currentlyPlayingTrack = ref.read(playerProvider);
        if (currentlyPlayingTrack == null) return;

        // handleStats (run from the platform on completion) has already
        // written the new completion to local stats and pushed it through
        // statsProvider via refreshFromLocal — so no refresh() is needed
        // here. We pass the pre-session snapshot so EndScreenView can
        // animate from the old streak to the current one.
        _releaseDnd();

        // pushReplacement swaps whatever route is on top. If a sheet (repeat,
        // speed, background sound) is open when the session ends, that would
        // replace the sheet and leave the player underneath, so back from the
        // end screen returned to the player. Close anything above the player
        // first so the end screen always replaces the player itself.
        final navigator = Navigator.of(context);
        final playerRoute = ModalRoute.of(context);
        if (playerRoute != null && playerRoute.isActive) {
          navigator.popUntil((route) => route == playerRoute);
        }

        navigator.pushReplacement(
          MaterialPageRoute(
            builder: (context) => EndScreenView(
              request: currentlyPlayingTrack,
              priorStats: _statsAtSessionStart,
            ),
          ),
        );

        _endScreenOpened = true;
      }
    });
  }
}

/// The production player surface, separated from playback lifecycle for previews.
/// Existing controls and their callbacks are shared at every window size.
class PlayerScreenLayout extends StatelessWidget {
  const PlayerScreenLayout({
    super.key,
    required this.currentlyPlayingTrack,
    required this.isPlaying,
    required this.isAudioLoading,
    required this.isBackgroundSoundSelected,
    required this.onPlayPausePressed,
    required this.onSpeedChanged,
    required this.onClosePressed,
    this.onEndSession,
    this.courseId,
    this.autoplayScope,
    this.extraMs = 0,
  });

  final PlaybackRequest currentlyPlayingTrack;

  /// The session's added silence, so the length shown before the player has
  /// reported its own already reads recording + Extend.
  final int extraMs;
  final bool isPlaying;
  final bool isAudioLoading;
  final bool isBackgroundSoundSelected;
  final VoidCallback onPlayPausePressed;
  final ValueChanged<double> onSpeedChanged;
  final VoidCallback onClosePressed;

  /// Ends a timer session early and records it. Unused for tracks.
  final VoidCallback? onEndSession;

  /// The course the session is playing in, when it belongs to one; its art
  /// is the backdrop when the session has no cover.
  final String? courseId;

  /// A course session's scope: the player then offers Autoplay, which
  /// starts the course's next session when this one ends.
  final CueScope? autoplayScope;

  @override
  Widget build(BuildContext context) {
    final title = currentlyPlayingTrack.title;
    final artistName = currentlyPlayingTrack.guideName;
    final artistUrl = currentlyPlayingTrack.artist?.path;
    final trackArt = singleArt(currentlyPlayingTrack.trackId);
    final art = courseId != null ? courseArt(courseId!) : trackArt;
    // A cover the art outranks (a Dharma Seed teacher's photo, a shipped
    // course or session) is no cover here.
    final imageUrl = shownCoverUrl(
      trackArt,
      shownCoverUrl(art, currentlyPlayingTrack.coverUrl),
    );
    final attribution = currentlyPlayingTrack.attribution;
    final isTimer = currentlyPlayingTrack.isTimer;
    final isStopwatch =
        isTimer && currentlyPlayingTrack.timerMode == TimerMode.stopwatch;
    // A timer ends with the stop button; tracks keep their repeat control.
    final onStop = isTimer ? onEndSession : null;
    // Autoplay moves through a course; a timer is not in one.
    final autoplay = autoplayScope == null || isTimer
        ? null
        : AutoplayButton(
            scope: autoplayScope!,
            trackId: currentlyPlayingTrack.trackId,
          );
    // Under the transport: a course session's Autoplay, and every
    // recording's sleep timer. A timer has its own length, so no sleep timer.
    final extras = isTimer
        ? null
        : Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [?autoplay, const SleepTimerButton()],
          );
    // One look for every session (owner, 14 Nov): "The guided player
    // should look like the timer player: controls at the bottom, no
    // wallpaper." A timer's figure is the day's mark; a recording's is its
    // cover, or its art.
    Widget figure(double side) => isTimer
        ? PlayerMark(isPlaying: isPlaying, size: side)
        : _PlayerFigure(imageUrl: imageUrl, art: art, size: side);
    return Scaffold(
      extendBody: true,
      extendBodyBehindAppBar: true,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final expanded =
              constraints.maxWidth >= 700 && constraints.maxHeight >= 440;
          return Stack(
            fit: StackFit.expand,
            children: [
              // A dark backdrop, whatever the theme, so the white controls
              // read the same for every session.
              const RepaintBoundary(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        ColorConstants.onyx,
                        ColorConstants.greyIsTheNewBlack,
                      ],
                    ),
                  ),
                ),
              ),
              RepaintBoundary(
                child: SafeArea(
                  child: LayoutBuilder(
                    builder: (context, safe) => Stack(
                      children: [
                        Center(
                          child: SingleChildScrollView(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 32.0,
                              ),
                              child: constraints.maxHeight >= 440
                                  ? _PortraitPlayerLayout(
                                      expanded: expanded,
                                      title: title,
                                      artistName: artistName,
                                      artistUrl: artistUrl,
                                      attribution: attribution,
                                      totalDurationMs:
                                          currentlyPlayingTrack.duration +
                                          extraMs,
                                      isPlaying: isPlaying,
                                      isLoading: isAudioLoading,
                                      onPlayPause: onPlayPausePressed,
                                      isStopwatch: isStopwatch,
                                      onStop: onStop,
                                      extras: extras,
                                      markMinHeight: safe.maxHeight,
                                      figure: figure,
                                    )
                                  : ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 1040,
                                      ),
                                      child: _LandscapePlayerLayout(
                                        title: title,
                                        artistName: artistName,
                                        artistUrl: artistUrl,
                                        attribution: attribution,
                                        totalDurationMs:
                                            currentlyPlayingTrack.duration +
                                            extraMs,
                                        isPlaying: isPlaying,
                                        isLoading: isAudioLoading,
                                        onPlayPause: onPlayPausePressed,
                                        isStopwatch: isStopwatch,
                                        onStop: onStop,
                                        extras: extras,
                                      ),
                                    ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.endDocked,
      bottomNavigationBar: PlayerActionBar(
        request: currentlyPlayingTrack,
        isBackgroundSoundSelected: isBackgroundSoundSelected,
        onSpeedChanged: onSpeedChanged,
        onClosePressed: onClosePressed,
      ),
    );
  }
}

class _PortraitPlayerLayout extends ConsumerWidget {
  const _PortraitPlayerLayout({
    this.expanded = false,
    required this.title,
    required this.artistName,
    required this.artistUrl,
    this.attribution,
    required this.totalDurationMs,
    required this.isPlaying,
    required this.isLoading,
    required this.onPlayPause,
    this.isStopwatch = false,
    this.onStop,
    this.extras,
    required this.markMinHeight,
    required this.figure,
  });

  /// The room inside the safe area. The title and controls sit at its
  /// bottom; the figure takes what height they leave, just above the title.
  final double markMinHeight;

  /// The session's figure, built into a square of the given side.
  final Widget Function(double side) figure;

  final bool expanded;
  final String title;
  final String? artistName;
  final String? artistUrl;
  final SourceAttribution? attribution;
  final int totalDurationMs;
  final bool isPlaying;
  final bool isLoading;
  final VoidCallback onPlayPause;
  final bool isStopwatch;
  final VoidCallback? onStop;

  /// Autoplay and the sleep timer, under the transport.
  final Widget? extras;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final heading = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ArtistTitleWidget(
          trackTitle: title,
          artistName: artistName ?? '',
          artistUrlPath: artistUrl,
          isPlayerScreen: true,
        ),
        if (attribution != null) _PlayerAttribution(attribution!),
      ],
    );
    final controls = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isStopwatch)
          const StopwatchElapsedWidget()
        else
          DurationIndicatorWidget(
            fallbackDurationMs: totalDurationMs,
            onSeekEnd: (value) {
              ref.read(playerProvider.notifier).seekToPosition(value);
            },
          ),
        const SizedBox(height: 24),
        PlayerButtonsWidget(
          isPlaying: isPlaying,
          isLoading: isLoading,
          onPlayPause: onPlayPause,
          onSkip10SecondsBackward: () =>
              ref.read(playerProvider.notifier).skip10SecondsBackward(),
          onSkip10SecondsForward: () =>
              ref.read(playerProvider.notifier).skip10SecondsForward(),
          isPortrait: true,
          showSkipButtons: !isStopwatch,
          onStop: onStop,
        ),
        if (extras != null) ...[const SizedBox(height: 16), extras!],
      ],
    );
    // The figure takes the height the rest leaves. Side by side, that is the
    // heading's own column; stacked, it is the whole of the title and
    // controls, which sit at the bottom.
    Widget mark() => LayoutBuilder(
      builder: (context, box) =>
          box.maxWidth <= 0 ? const SizedBox.shrink() : figure(box.maxWidth),
    );
    return expanded
        ? AdaptivePlayerLayout(
            expanded: true,
            heading: MarkAbove(
              minHeight: markMinHeight,
              mark: mark(),
              child: heading,
            ),
            controls: controls,
          )
        : MarkAbove(
            minHeight: markMinHeight,
            mark: mark(),
            alignBottom: true,
            gap: 8,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: AdaptivePlayerLayout(
                expanded: false,
                heading: heading,
                controls: controls,
              ),
            ),
          );
  }
}

class _LandscapePlayerLayout extends ConsumerWidget {
  const _LandscapePlayerLayout({
    required this.title,
    required this.artistName,
    required this.artistUrl,
    this.attribution,
    required this.totalDurationMs,
    required this.isPlaying,
    required this.isLoading,
    required this.onPlayPause,
    this.isStopwatch = false,
    this.onStop,
    this.extras,
  });

  final String title;
  final String? artistName;
  final String? artistUrl;
  final SourceAttribution? attribution;
  final int totalDurationMs;
  final bool isPlaying;
  final bool isLoading;
  final VoidCallback onPlayPause;
  final bool isStopwatch;
  final VoidCallback? onStop;

  /// Autoplay and the sleep timer, under the transport.
  final Widget? extras;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        ArtistTitleWidget(
          trackTitle: title,
          artistName: artistName ?? '',
          artistUrlPath: artistUrl,
          isPlayerScreen: true,
        ),
        if (attribution != null) _PlayerAttribution(attribution!),
        if (isStopwatch)
          const StopwatchElapsedWidget()
        else
          DurationIndicatorWidget(
            fallbackDurationMs: totalDurationMs,
            onSeekEnd: (value) {
              ref.read(playerProvider.notifier).seekToPosition(value);
            },
          ),
        PlayerButtonsWidget(
          isPlaying: isPlaying,
          isLoading: isLoading,
          onPlayPause: onPlayPause,
          onSkip10SecondsBackward: () =>
              ref.read(playerProvider.notifier).skip10SecondsBackward(),
          onSkip10SecondsForward: () =>
              ref.read(playerProvider.notifier).skip10SecondsForward(),
          isPortrait: false,
          showSkipButtons: !isStopwatch,
          onStop: onStop,
        ),
        if (extras != null) ...[const SizedBox(height: 8), extras!],
      ],
    );
  }
}

/// The credit and licence a track's source asks for, under the title: one
/// quiet, centred line whose parts open the talk's page and the licence.
class _PlayerAttribution extends StatelessWidget {
  const _PlayerAttribution(this.attribution);

  final SourceAttribution attribution;

  @override
  Widget build(BuildContext context) {
    return AttributionNotice(
      attribution: attribution,
      compact: true,
      alignment: CrossAxisAlignment.center,
      color: ColorConstants.white.withOpacityValue(0.8),
      padding: const EdgeInsets.only(bottom: 8),
    );
  }
}

/// A recording's figure above its title: its cover, sharp, or its live art
/// when it has no cover or the cover fails to load.
class _PlayerFigure extends StatefulWidget {
  const _PlayerFigure({
    required this.imageUrl,
    required this.art,
    required this.size,
  });

  final String imageUrl;
  final ArtSubject art;
  final double size;

  @override
  State<_PlayerFigure> createState() => _PlayerFigureState();
}

class _PlayerFigureState extends State<_PlayerFigure> {
  String? _failedUrl;

  @override
  Widget build(BuildContext context) {
    final showArt = widget.imageUrl.isEmpty || _failedUrl == widget.imageUrl;
    return ExcludeSemantics(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: SizedBox.square(
          dimension: widget.size,
          child: showArt
              ? ArtCover(subject: widget.art, live: true)
              : _FadingNetworkImage(
                  imageUrl: widget.imageUrl,
                  onError: () {
                    if (mounted) {
                      setState(() => _failedUrl = widget.imageUrl);
                    }
                  },
                ),
        ),
      ),
    );
  }
}

class _FadingNetworkImage extends StatefulWidget {
  final String imageUrl;
  final VoidCallback? onError;

  const _FadingNetworkImage({required this.imageUrl, this.onError});

  @override
  State<_FadingNetworkImage> createState() => _FadingNetworkImageState();
}

class _FadingNetworkImageState extends State<_FadingNetworkImage> {
  bool _imageLoaded = false;

  @override
  Widget build(BuildContext context) {
    const backgroundColor = ColorConstants.greyIsTheNewGrey;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Grey while loading
        const ColoredBox(color: backgroundColor),
        AnimatedOpacity(
          opacity: _imageLoaded ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 600),
          child: Image.network(
            widget.imageUrl,
            fit: BoxFit.cover,
            excludeFromSemantics: true,
            cacheWidth:
                (MediaQuery.of(context).size.width *
                        MediaQuery.devicePixelRatioOf(context))
                    .toInt(),
            errorBuilder: (context, error, stackTrace) {
              WidgetsBinding.instance.addPostFrameCallback(
                (_) => widget.onError?.call(),
              );
              return const ColoredBox(color: backgroundColor);
            },
            frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
              if (frame != null && !_imageLoaded) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) {
                    setState(() {
                      _imageLoaded = true;
                    });
                  }
                });
              }
              return child;
            },
          ),
        ),
      ],
    );
  }
}

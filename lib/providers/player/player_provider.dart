import 'package:medito/providers/audiobookshelf/abs_providers.dart';
import 'package:medito/models/cues/cue_settings.dart';
import 'package:medito/providers/cues/cue_settings_provider.dart';
import 'package:medito/services/audio/native_cue_controller.dart';
import 'package:medito/models/pauses/pause_hold.dart';
import 'package:medito/services/pauses/pause_map_service.dart';
import 'package:medito/services/library/playback_position_tracker.dart';
import 'package:medito/services/stats/session_label.dart';
import 'package:medito/providers/library/library_providers.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/models/models.dart';
import 'package:medito/models/timer/timer_session.dart';

import '../../models/player/repeat_mode.dart' as app_repeat;
import '../../src/audio_pigeon.g.dart' as pigeon;
import '../../utils/utils.dart';
import 'audio_state_provider.dart';
import 'playback_source.dart';
import 'playback_speed_provider.dart';
import 'download/audio_downloader_provider.dart';
import 'ios_audio_handler.dart';
import 'repeat_state_provider.dart';
import '../../utils/logger.dart';

final _api = pigeon.MeditoAudioServiceApi();
final _androidServiceApi = pigeon.MeditoAndroidAudioServiceManager();
late IosAudioHandler iosAudioHandler;

final playerProvider = NotifierProvider<PlayerProvider, PlaybackRequest?>(() {
  return PlayerProvider();
});

class PlayerProvider extends Notifier<PlaybackRequest?> {
  int _generation = 0;
  @override
  PlaybackRequest? build() => null;

  /// Starts (or restarts) playback for [request]. The provider's state holds
  /// the same [PlaybackRequest] for the lifetime of the session so the player
  /// UI never has to inspect a nested track graph to know what is playing.
  ///
  /// Throws on failure to start playback (e.g. native audio service didn't
  /// start, ExoPlayer threw, iOS audio session couldn't be configured).
  /// Callers MUST wrap in try/catch and surface the failure to the user —
  /// otherwise we end up navigating to a player screen with no audio (silent
  /// failure that looks like a broken app).
  Future<void> play(PlaybackRequest request) async {
    AppLogger.d(
      'PLAYER',
      'Loading track: ${request.title}, fileId: ${request.fileId}',
    );

    // The audio state outlives sessions; drop the previous track's (possibly
    // completed, full-position) values so nothing reads them as this one's.
    final generation = ++_generation;
    ref.read(audioStateProvider.notifier).resetState();
    await _playTrack(request, generation);
    if (generation != _generation) return;
    state = request;
  }

  /// Sets the current request WITHOUT starting playback, so the player screen
  /// can be pushed immediately and render its title/cover/duration from this
  /// request while the audio loads. [PlayerView] then calls [play] itself.
  /// Also used to warm-prepare next-up tracks.
  ///
  /// Compares the whole request (not just trackId) so switching voice or
  /// duration on the same track still updates the pending file.
  void prepare(PlaybackRequest request) {
    _closingRestart = null;
    if (state == request) return;
    state = request;
  }

  /// Until play is requested, even a callback for this exact file belongs
  /// to an earlier session. Customize can still be dismissed.
  void prepareRestart(PlaybackRequest request) {
    _generation++;
    prepare(request.copyWith(startPositionMs: 0, restart: true));
  }

  CueSettings? _cues;

  /// Where the current recording can be read for pauses: a path on the phone,
  /// or a URL (fetched only on an unmetered connection). Set by [_playTrack].
  String? _analysisSource;

  /// The recording whose pause map a configure is waiting for.
  String? _waitingForMap;

  Future<void> updateCueSettings(CueSettings settings) async {
    _cues = settings;
    final request = state;
    if (request == null) return;
    if (Platform.isAndroid || Platform.isIOS) {
      final generation = _generation;
      final holds = await _holdsFor(settings, request);
      // Edits that came while the holds were worked out are newer: theirs
      // win, and a session that began meanwhile is not configured by this one.
      if (!identical(_cues, settings) ||
          generation != _generation ||
          !identical(state, request)) {
        return;
      }
      await NativeCueController.configure(
        settings,
        request,
        update: true,
        holds: holds,
      );
      // iOS shows the session's length from Dart: it follows the edit too.
      if (Platform.isIOS) iosAudioHandler.updateExtension(settings, request);
    }
  }

  /// Where Extend goes in [request]: into the guide's pauses, once the
  /// recording has been read. Without a pause map it all goes after the
  /// recording, and the reading starts in the background; when it lands the
  /// native cues are configured again, and only what is still ahead of the
  /// playhead changes (the session's length does not).
  Future<List<PauseHold>> _holdsFor(
    CueSettings settings,
    PlaybackRequest request,
  ) async {
    final source = _analysisSource;
    if (!Platform.isAndroid ||
        settings.extendMinutes <= 0 ||
        request.isTimer ||
        source == null ||
        !PauseMapService.canAnalyse(request.trackId, source)) {
      return const [];
    }
    final service = ref.read(pauseMapServiceProvider);
    final key = PauseMapService.keyFor(request.trackId, request.fileId);
    final map = await service.cached(key, durationMs: request.duration);
    if (map != null) {
      return PauseMapService.holdsFor(map, settings.extendMinutes);
    }
    // One waiter per recording, however many settings edits ask meanwhile.
    if (_waitingForMap == key) return const [];
    _waitingForMap = key;
    unawaited(
      service.analyse(key, source).then((found) async {
        if (_waitingForMap == key) _waitingForMap = null;
        if (found == null) return;
        // The session may have moved on, or the setting been turned off. A
        // restart of the same recording is still the one waiting for it.
        final current = _cues;
        final live = state;
        if (current == null ||
            live == null ||
            live.trackId != request.trackId ||
            live.fileId != request.fileId ||
            current.extendMinutes <= 0) {
          return;
        }
        try {
          await NativeCueController.configure(
            current,
            live,
            update: true,
            holds: PauseMapService.holdsFor(found, current.extendMinutes),
          );
        } catch (e) {
          AppLogger.w('PLAYER', 'Could not apply the pause map: $e');
        }
      }),
    );
    return const [];
  }

  // A native service can outlive its Flutter engine. Start the id sequence
  // afresh for each provider and invalidate it on stop or replacement.
  final _positionEpoch = DateTime.now().microsecondsSinceEpoch;
  PlaybackPositionSession? _positionSession;
  // Stop retires live ticks immediately, but its reply may carry the first
  // matching native sample. A replacement retires this permission too.
  PlaybackPositionSession? _closingRestart;
  PlaybackPositionSession? get positionSession =>
      _positionSession?.id == _positionEpoch + _generation
      ? _positionSession
      : null;

  Future<void> _playTrack(PlaybackRequest request, int generation) async {
    final session = PlaybackPositionSession(
      id: _positionEpoch + generation,
      trackId: request.trackId,
      fileId: request.fileId,
      restart: request.restart,
      resume: request.startPositionMs > 0,
    );
    _closingRestart = null;
    // A tick from the opening seconds cannot replace Resume before its seek.
    _positionSession = request.startPositionMs > 0 ? null : session;
    try {
      await _loadTrack(request, generation, session.id);
      if (generation == _generation) _positionSession = session;
    } catch (_) {
      if (identical(_positionSession, session)) _positionSession = null;
      rethrow;
    }
  }

  Future<void> _loadTrack(
    PlaybackRequest request,
    int generation,
    int playbackId,
  ) async {
    final scope = await ref.read(cueScopeForRequestProvider(request).future);
    if (generation != _generation) return;
    // The stats page counts this session as the same kind, in the same
    // course, as the cues treat it.
    SessionLabelRegistry.remember(
      request.trackId,
      kind: scope.kind.name,
      courseId: scope.courseId,
    );
    _cues = ref.read(cueSettingsProvider(scope));
    // Each kind keeps its own speed: a talk starts at the talks speed, a sit
    // at the practice speed, a timer at 1×. Read just before it is applied,
    // after the last wait, so a speed chosen while the session loads wins.
    final isTimer = request.isTimer;
    double startSpeed() => sessionPlaybackSpeed(
      (kind) => ref.read(playbackSpeedProvider(kind)),
      kind: scope.kind,
      isTimer: isTimer,
    );
    AppLogger.d(
      'PLAYER',
      '_playTrack called for track: ${request.trackId}, file: ${request.fileId}',
    );

    // A timer's silent file is generated locally and is never a download.
    final downloadPath = request.isTimer
        ? null
        : await ref
              .read(audioDownloaderProvider.notifier)
              .getTrackPath(_constructFileName(request));

    final url = await playbackSource(
      request,
      downloadPath: downloadPath,
      resolve: (id) => needsFreshAddress(id)
          ? ref.read(absSourceProvider).track(id)
          : ref.read(youtubeSourceProvider).resolveTrack(id),
    );
    if (downloadPath == null) request = request.copyWith(remoteUrl: url);
    if (generation != _generation) return;
    AppLogger.d('PLAYER', 'Will use path: $url');
    _analysisSource = url;

    // Both engines outlive the player screen and keep their last repeat mode
    // and speed across tracks, while each player screen starts at repeat off
    // and at its kind's speed. Set both so a leftover "repeat forever" can't
    // loop a session (and block the end screen) and a talk's 1.5× doesn't
    // carry over into a sit. A timer has no repeat control; its length is the
    // session.
    final repeatMode = request.isTimer
        ? app_repeat.RepeatMode.none
        : ref.read(repeatStateProvider);

    final trackData = pigeon.Track(
      playbackId: playbackId,
      id: request.trackId,
      title: request.title,
      fileId: request.fileId,
      artist: request.guideName ?? '',
      artistUrl: request.artist?.path,
      description: request.description,
      imageUrl: request.coverUrl,
    );

    if (Platform.isAndroid) {
      AppLogger.d(
        'PLAYER',
        'On Android - starting service and checking readiness',
      );
      // NOTE: errors here intentionally propagate to play() and onwards to the
      // caller. Previously this was a swallow ('catch (e) { log; }') which
      // resolved play() successfully despite playback never starting, leading
      // to a silent-fail player screen. See P0-4 in the audit.
      await _androidServiceApi.startService();
      AppLogger.d(
        'PLAYER',
        'Service start requested, now waiting briefly before checking readiness',
      );
      await Future.delayed(const Duration(milliseconds: 500));

      final isReady = await _waitForServiceReadiness();

      if (isReady) {
        AppLogger.d('PLAYER', 'Service is ready, proceeding with playback');
      } else {
        AppLogger.w(
          'PLAYER',
          'Service failed to become ready, attempting playback anyway',
        );
        await Future.delayed(const Duration(seconds: 1));
      }
      if (generation != _generation) return;
      setRepeatMode(repeatMode);
      await _applySpeed(startSpeed());
      if (generation != _generation) return;
      final holds = await _holdsFor(_cues!, request);
      if (generation != _generation) return;
      await NativeCueController.configure(_cues!, request, holds: holds);
      if (generation != _generation) return;
      await _playAudioWithRetry(url, trackData, generation);
      if (generation != _generation) return;
      if (request.startPositionMs > 0) {
        try {
          await seekToPosition(request.startPositionMs);
        } catch (_) {
          if (generation == _generation) stop();
          rethrow;
        }
      }
    } else {
      AppLogger.d('PLAYER', 'On iOS - setting up audio');
      // NOTE: errors here intentionally propagate (see comment above for the
      // Android path). _playAudioWithRetry on Android already rethrows after
      // its retry budget — iOS has no such retry layer, so a single failure
      // here propagates immediately. That's intentional: callers need to know.
      setRepeatMode(repeatMode);
      await _applySpeed(startSpeed());
      if (generation != _generation) return;
      await iosAudioHandler.setUrl(downloadPath, request, trackData);
      if (generation != _generation) return;
      AppLogger.d('PLAYER', 'iOS setUrl succeeded');
      // Seek while paused, before either the countdown or the voice starts.
      if (request.startPositionMs > 0) {
        await seekToPosition(request.startPositionMs);
        if (generation != _generation) return;
      }
      await iosAudioHandler.configureCues(
        _cues!,
        request,
        onRestart: _recordRestart,
        onPausedSeek: (track, position) =>
            _recordRestart(track, position, verifiedPausedSeek: true),
      );
      if (generation != _generation) return;
      await iosAudioHandler.play();
      AppLogger.d('PLAYER', 'iOS play() called');
    }
  }

  // Android can send its first recording sample before Stop but Dart may
  // receive it afterwards. Accept that evidence once without reviving live
  // progress. Preparing or playing a replacement revokes this permission.
  Future<void> trackPosition(
    PlaybackPositionTracker tracker,
    pigeon.PlaybackState sample,
  ) {
    final active = positionSession;
    final session = active ?? _closingRestart;
    final track = sample.track;
    if (active == null) {
      if (session == null ||
          !session.restart ||
          session.id != track.playbackId ||
          session.trackId != track.id ||
          session.fileId != track.fileId ||
          !sample.isPlaying ||
          sample.isRecordingPlaying != true ||
          sample.isCompleted) {
        return Future.value();
      }
      _closingRestart = null;
    }
    return tracker.onState(
      session: session,
      playbackId: track.playbackId,
      isRecordingPlaying: sample.isRecordingPlaying == true,
      isPlayingSilence: sample.isPlayingSilence == true,
      trackId: track.id,
      fileId: track.fileId,
      positionMs: sample.position,
      durationMs: sample.duration,
      isPlaying: sample.isPlaying,
      isCompleted: sample.isCompleted,
      historicalStart: active == null,
    );
  }

  // Queue the native sample immediately. By delivery the current transport
  // can already be paused or buffering, or this attempt can have retired.
  void _recordRestart(
    pigeon.Track track,
    int positionMs, {
    bool verifiedPausedSeek = false,
  }) {
    final session = positionSession ?? _closingRestart;
    if (!ref.mounted ||
        session == null ||
        !session.restart ||
        session.id != track.playbackId) {
      return;
    }
    _closingRestart = null;
    final tracker = ref.read(playbackPositionTrackerProvider);
    unawaited(
      tracker.onState(
        session: session,
        playbackId: track.playbackId,
        trackId: track.id,
        fileId: track.fileId,
        positionMs: positionMs,
        durationMs:
            (iosAudioHandler.duration?.inMilliseconds ?? 0) +
            iosAudioHandler.extensionMs,
        isPlaying: !verifiedPausedSeek,
        isRecordingPlaying: !verifiedPausedSeek,
        historicalStart: !verifiedPausedSeek,
        verifiedPausedSeek: verifiedPausedSeek,
        isCompleted: false,
      ),
    );
  }

  Future<bool> _waitForServiceReadiness() async {
    const maxAttempts = 10;
    const initialDelayMs = 500;

    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        AppLogger.d(
          'PLAYER',
          'Checking if service is ready (attempt ${attempt + 1})',
        );
        final isReady = await _androidServiceApi.isServiceReady();
        AppLogger.d(
          'PLAYER',
          'Service readiness check returned: $isReady (attempt ${attempt + 1})',
        );

        if (isReady) {
          AppLogger.d('PLAYER', 'Service is ready');
          return true;
        } else {
          AppLogger.d('PLAYER', 'Service not ready yet, waiting...');
          final delayMs = initialDelayMs * (1 << attempt);
          await Future.delayed(Duration(milliseconds: delayMs));
        }
      } catch (e) {
        AppLogger.e(
          'PLAYER',
          'Error during service readiness check (attempt ${attempt + 1})',
          e,
        );
        final delayMs = initialDelayMs * (1 << attempt);
        await Future.delayed(Duration(milliseconds: delayMs));
      }
    }

    AppLogger.e('PLAYER', 'Service readiness check timed out');
    return false;
  }

  Future<void> _playAudioWithRetry(
    String url,
    pigeon.Track trackData,
    int generation,
  ) async {
    const maxAttempts = 3;
    const initialDelayMs = 300;

    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (generation != _generation) return;
      try {
        AppLogger.d(
          'PLAYER',
          'Calling playAudio with url: $url (attempt ${attempt + 1})',
        );

        await _api.playAudio(pigeon.AudioData(url: url, track: trackData));

        AppLogger.d('PLAYER', 'playAudio call succeeded');
        return;
      } catch (e) {
        AppLogger.e(
          'PLAYER',
          'Error playing audio (attempt ${attempt + 1}): $e',
        );

        if (attempt < maxAttempts - 1) {
          final delayMs = initialDelayMs * (1 << attempt);
          AppLogger.d('PLAYER', 'Retrying playAudio in ${delayMs}ms...');
          await Future.delayed(Duration(milliseconds: delayMs));
        } else {
          rethrow;
        }
      }
    }
  }

  String _constructFileName(PlaybackRequest request) =>
      audioFileName(request.trackId, request.fileId, request.remoteUrl);

  Future<void> seekToPosition(int position) async {
    if (Platform.isAndroid) {
      // A position on the session's timeline: the recording and its Extend.
      await _api.seekToPosition(position);
    } else {
      // iOS holds Extend after the recording, which a seek cannot enter: a
      // position in it goes to the voice's end, and the silence begins.
      final media = iosAudioHandler.duration?.inMilliseconds;
      final target = media != null && media > 0 && position > media
          ? media
          : position;
      await iosAudioHandler.seek(Duration(milliseconds: target));
    }
  }

  void stop() {
    _closingRestart ??= positionSession;
    _generation++;
    if (Platform.isAndroid) {
      NativeCueController.stop();
      _api.stopAudio();
    } else {
      iosAudioHandler.stop();
    }
  }

  void setSpeed(double speed) => unawaited(_applySpeed(speed));

  /// Sets the engine's speed. A failure is logged, not thrown: the session
  /// still plays, and the log says it kept another speed.
  Future<void> _applySpeed(double speed) async {
    try {
      if (Platform.isAndroid) {
        await _api.setSpeed(speed);
      } else {
        await iosAudioHandler.setSpeed(speed);
      }
    } catch (e, st) {
      AppLogger.e(
        'PLAYER',
        'Could not set the speed to $speed; the engine keeps its last speed',
        e,
        st,
      );
    }
  }

  void setRepeatMode(app_repeat.RepeatMode mode) {
    final pigeonMode = switch (mode) {
      app_repeat.RepeatMode.none => pigeon.RepeatMode.none,
      app_repeat.RepeatMode.once => pigeon.RepeatMode.once,
      app_repeat.RepeatMode.infinite => pigeon.RepeatMode.infinite,
    };
    if (Platform.isAndroid) {
      _api.setRepeatMode(pigeonMode);
    } else {
      iosAudioHandler.setCustomRepeatMode(pigeonMode);
    }
  }

  void skip10SecondsForward() {
    if (Platform.isAndroid) {
      _api.skip10SecondsForward();
    } else {
      iosAudioHandler.seek(
        iosAudioHandler.position + const Duration(seconds: 15),
      );
    }
  }

  void skip10SecondsBackward() {
    if (Platform.isAndroid) {
      _api.skip10SecondsBackward();
    } else {
      iosAudioHandler.seek(
        iosAudioHandler.position - const Duration(seconds: 15),
      );
    }
  }

  void playPause() {
    if (Platform.isAndroid) {
      _api.playPauseAudio();
    } else {
      if (iosAudioHandler.playing) {
        iosAudioHandler.pause();
      } else {
        iosAudioHandler.play();
      }
    }
  }
}

const audioPercentageListened = 0.9;
const androidNotificationIcon = 'logo';
const notificationId = 1595122;
const androidNotificationChannelId = 'medito_reminder_channel';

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
import '../../utils/resume_request.dart';
import '../../utils/utils.dart';
import 'android_playback_start.dart';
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
  // Equal requests can belong to different routes, even before play().
  Object _preparation = Object();
  Object get preparation => _preparation;
  ResumeBookmark? _resume;
  bool get resumeChanged =>
      _resume != null &&
      ref.read(playbackPositionTrackerProvider).resumeChanged(_resume);
  AndroidPlaybackStart? _androidStart;
  Future<void>? _iosStop;

  @override
  PlaybackRequest? build() {
    ref.onDispose(_cancelStart);
    return null;
  }

  void _cancelStart() {
    _generation++;
    final start = _androidStart;
    if (start == null) return;
    _androidStart = null;
    start.cancel();
    _abortAndroidStart();
  }

  // Dispatch before the replacement can request its own service. Never
  // send a second stop from a late reply belonging to the old generation.
  void _abortAndroidStart() {
    unawaited(
      NativeCueController.abortStart().catchError((Object error) {
        AppLogger.w('PLAYER', 'Could not cancel Android startup: $error');
      }),
    );
  }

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
    _cancelStart();
    final generation = _generation;
    ref.read(audioStateProvider.notifier).resetState();
    try {
      await _playTrack(request, generation);
    } catch (_) {
      // A failed source lookup can leave the previous autoplay interlude
      // running. A lost service reply may also have left a player preparing.
      if (Platform.isAndroid && generation == _generation) _abortAndroidStart();
      rethrow;
    }
    if (generation != _generation) return;
    if (!Platform.isAndroid && request.startPositionMs > 0) {
      await seekToPosition(request.startPositionMs);
      if (generation != _generation) return;
    }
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
    // Capture before the equality shortcut. The same file and position can
    // come from a later read, or an explicit start from the beginning.
    _resume = resumeBookmarkOf(request);
    _preparation = Object();
    _cancelStart();
    if (state == request) return;
    state = request;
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
      bool sameSession() =>
          generation == _generation && identical(state, request);

      final holds = await _holdsFor(settings, request);
      if (!sameSession() || !identical(_cues, settings)) return;
      await NativeCueController.configure(
        settings,
        request,
        update: true,
        holds: holds,
        onApplied: () {
          // A newer edit can still be waiting for its bell, or fail. Show
          // the duration Swift actually accepted for this session.
          if (Platform.isIOS && sameSession()) {
            iosAudioHandler.updateExtension(settings, request);
          }
        },
      );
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

  Future<void> _playTrack(PlaybackRequest request, int generation) async {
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

    if (generation != _generation) return;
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
      id: request.trackId,
      title: request.title,
      fileId: request.fileId,
      artist: request.guideName ?? '',
      artistUrl: request.artist?.path,
      description: request.description,
      imageUrl: request.coverUrl,
    );

    if (Platform.isAndroid) {
      final positions = ref.exists(playbackPositionTrackerProvider)
          ? ref.read(playbackPositionTrackerProvider)
          : null;
      final bookmark = _resume;
      final start = _androidStart = AndroidPlaybackStart();
      try {
        await start.run(
          startService: _androidServiceApi.startService,
          isServiceReady: _androidServiceApi.isServiceReady,
          configure: () async {
            await _api.setRepeatMode(_pigeonMode(repeatMode));
            if (!start.active) return;
            await _applySpeed(startSpeed());
            if (!start.active) return;
            final holds = await _holdsFor(_cues!, request);
            if (!start.active) return;
            await NativeCueController.configure(
              _cues!,
              request,
              holds: holds,
              cancelled: start.cancelled,
              canDispatch: () => start.active,
            );
          },
          beforePlay: () => positions?.validateResume(bookmark),
          onAccepted: () => positions?.beginPlayback(resume: bookmark),
          playAudio: () =>
              _api.playAudio(pigeon.AudioData(url: url, track: trackData)),
          resumeReady: () async =>
              (await NativeCueController.state())['resumeReady'] == true,
          resume: request.startPositionMs > 0
              ? () => _api.seekToPosition(request.startPositionMs)
              : null,
        );
      } finally {
        if (identical(_androidStart, start)) _androidStart = null;
      }
    } else {
      // A handoff stop is asynchronous on iOS. Let it finish before
      // reusing the shared player for a replacement.
      final stopping = _iosStop;
      if (stopping != null) {
        try {
          await stopping.timeout(const Duration(seconds: 10));
        } on TimeoutException {
          // Fail visibly. Retry can use a fresh stop acknowledgement even
          // when a platform reply to the first request was lost.
          if (generation == _generation && identical(stopping, _iosStop)) {
            _stopIosAudio();
          }
          rethrow;
        }
      }
      if (generation != _generation) return;
      AppLogger.d('PLAYER', 'On iOS - setting up audio');
      setRepeatMode(repeatMode);
      await _applySpeed(startSpeed());
      if (generation != _generation) return;
      await iosAudioHandler.setUrl(downloadPath, request, trackData);
      if (generation != _generation) return;
      AppLogger.d('PLAYER', 'iOS setUrl succeeded');
      await iosAudioHandler.configureCues(_cues!, request);
      if (generation != _generation) return;
      await iosAudioHandler.play();
      AppLogger.d('PLAYER', 'iOS play() called');
    }
  }

  String _constructFileName(PlaybackRequest request) =>
      audioFileName(request.trackId, request.fileId, request.remoteUrl);

  Future<void> seekToPosition(int position) async {
    if (Platform.isAndroid) {
      // A position on the session's timeline: the recording and its Extend.
      if (_androidStart != null) return;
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

  Future<void> _stopAndroidAudio() async {
    try {
      final request = state;
      final stopped = NativeCueController.stopPlayback(request);
      if (request == null || request.isTimer) {
        await stopped;
      } else {
        await ref
            .read(playbackPositionTrackerProvider)
            .onStop(request.trackId, request.fileId, stopped);
      }
    } catch (e) {
      AppLogger.w('PLAYER', 'Could not stop or save Android playback: $e');
    }
  }

  void stop() {
    final starting = _androidStart != null;
    _cancelStart();
    if (starting) return;
    if (Platform.isAndroid) {
      unawaited(_stopAndroidAudio());
    } else {
      _stopIosAudio();
    }
  }

  void _stopIosAudio() {
    _iosStop = iosAudioHandler.stop().catchError((Object error) {
      AppLogger.w('PLAYER', 'Could not stop iOS audio: $error');
    });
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

  pigeon.RepeatMode _pigeonMode(app_repeat.RepeatMode mode) => switch (mode) {
    app_repeat.RepeatMode.none => pigeon.RepeatMode.none,
    app_repeat.RepeatMode.once => pigeon.RepeatMode.once,
    app_repeat.RepeatMode.infinite => pigeon.RepeatMode.infinite,
  };

  void setRepeatMode(app_repeat.RepeatMode mode) {
    final pigeonMode = _pigeonMode(mode);
    if (Platform.isAndroid) {
      _api.setRepeatMode(pigeonMode);
    } else {
      iosAudioHandler.setCustomRepeatMode(pigeonMode);
    }
  }

  void skip10SecondsForward() {
    if (Platform.isAndroid) {
      if (_androidStart == null) _api.skip10SecondsForward();
    } else {
      iosAudioHandler.seek(
        iosAudioHandler.position + const Duration(seconds: 15),
      );
    }
  }

  void skip10SecondsBackward() {
    if (Platform.isAndroid) {
      if (_androidStart == null) _api.skip10SecondsBackward();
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
